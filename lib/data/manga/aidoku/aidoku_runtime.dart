import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import '../../net.dart';
import 'aidoku_cookies.dart';
import 'aidoku_models.dart';
import 'postcard.dart';
import 'wasm_vm.dart';

/// Error thrown by an Aidoku WASM extension.
class AidokuRuntimeError implements Exception {
  final String message;
  const AidokuRuntimeError(this.message);
  @override
  String toString() => 'AidokuRuntimeError: $message';
}

/// Error thrown when an Aidoku extension hits a Cloudflare browser challenge.
class AidokuCloudflareError implements Exception {
  final String url;
  const AidokuCloudflareError(this.url);
  @override
  String toString() => 'Blocked by Cloudflare verification ($url)';
}

class _NetRequestObj {
  String method;
  String? url;
  final Map<String, String> headers = {};
  Uint8List? body;
  Duration timeout = const Duration(seconds: 25);

  int? statusCode;
  String? finalUrl;
  Map<String, String> responseHeaders = const {};
  Uint8List? responseData;

  _NetRequestObj(this.method);
}

class _HtmlObj {
  final dom.Document? doc;
  final dom.Element? element;
  final List<dom.Element>? elements;
  final String baseUri;

  _HtmlObj.document(this.doc, {this.baseUri = ''})
      : element = null,
        elements = null;

  _HtmlObj.element(this.element, {this.baseUri = ''})
      : doc = null,
        elements = null;

  _HtmlObj.list(this.elements, {this.baseUri = ''})
      : doc = null,
        element = null;

  bool get isList => elements != null;
}

/// Executes an Aidoku v0.7+ (`aidoku-rs`) WebAssembly extension natively in Dart.
class AidokuRuntime {
  static const List<String> _httpMethods = [
    'GET',
    'POST',
    'PUT',
    'HEAD',
    'DELETE',
    'PATCH',
    'OPTIONS',
    'CONNECT',
    'TRACE',
  ];

  final AidokuSourceManifest manifest;
  final http.Client _client;
  final Map<String, Object?> _defaults;
  final void Function(String key, Object? value)? _onDefaultSet;

  late final WasmInstance _wasm;
  final Map<int, Object> _handles = {};
  int _nextRid = 1;
  Future<void> _mutex = Future<void>.value();
  String? _lastCloudflareUrl;

  AidokuRuntime._({
    required this.manifest,
    required http.Client client,
    required Map<String, Object?> defaults,
    void Function(String key, Object? value)? onDefaultSet,
  })  : _client = client,
        _defaults = defaults,
        _onDefaultSet = onDefaultSet;

  /// Loads and initializes an Aidoku WASM module.
  static Future<AidokuRuntime> load({
    required AidokuSourceManifest manifest,
    required Uint8List wasmBytes,
    Map<String, Object?> initialDefaults = const {},
    http.Client? client,
    void Function(String key, Object? value)? onDefaultSet,
  }) async {
    final rt = AidokuRuntime._(
      manifest: manifest,
      client: client ?? netClient,
      defaults: Map<String, Object?>.from(initialDefaults),
      onDefaultSet: onDefaultSet,
    );
    final module = WasmModule.parse(wasmBytes);
    rt._wasm = await module.instantiate(rt._buildImports());
    if (rt._wasm.hasExport('start')) {
      await rt._wasm.call('start');
    }
    return rt;
  }

  /// Serializes calls to the single-threaded WASM linear memory.
  Future<T> _synchronized<T>(Future<T> Function() fn) {
    final prev = _mutex;
    final completer = Completer<void>();
    _mutex = completer.future;
    return prev.then((_) => fn()).whenComplete(() {
      if (!completer.isCompleted) completer.complete();
    });
  }

  int _allocHandle(Object obj) {
    final rid = _nextRid++;
    _handles[rid] = obj;
    return rid;
  }

  int _allocBytes(Uint8List data) => _allocHandle(data);

  int _allocString(String s) => _allocHandle(Uint8List.fromList(utf8.encode(s)));

  void _destroyHandle(int rid) {
    _handles.remove(rid);
  }

  /// Reads a postcard result buffer returned by an Aidoku export and calls `free_result`.
  Future<Uint8List> _consumeResult(int ptr) async {
    if (ptr < 0) {
      throw AidokuRuntimeError(_errorCodeName(ptr));
    }
    if (ptr == 0) {
      throw const AidokuRuntimeError('Null result pointer');
    }
    try {
      final len = _wasm.memView.getInt32(ptr, Endian.little);
      if (len == -1) {
        final msgEnd = _wasm.memView.getInt32(ptr + 8, Endian.little);
        final msg = msgEnd > 12 ? _wasm.readString(ptr + 12, msgEnd - 12) : 'Source error';
        throw AidokuRuntimeError(msg);
      }
      if (len < 8) {
        throw AidokuRuntimeError('Malformed result length: $len');
      }
      return _wasm.readBytes(ptr + 8, len - 8);
    } finally {
      if (_wasm.hasExport('free_result')) {
        await _wasm.call('free_result', [ptr]);
      }
    }
  }

  static String _errorCodeName(int code) => switch (code) {
        -2 => 'Unimplemented',
        -3 => 'Request error',
        -4 => 'HTML parse error',
        -5 => 'JS error',
        -6 => 'Canvas error',
        -7 => 'UTF-8 error',
        -8 => 'JSON parse error',
        -9 => 'Deserialize error',
        _ => 'Source error ($code)',
      };

  // --- Public Aidoku API ---

  Future<List<AidokuListing>> getListings() => _synchronized(() async {
        final staticListings = manifest.listings;
        if (!_wasm.hasExport('get_listings')) {
          return staticListings;
        }
        try {
          final res = await _wasm.call('get_listings');
          final bytes = await _consumeResult((res.first as int).toSigned(32));
          final r = PostcardReader(bytes);
          final dynamicListings = r.readList(() => AidokuListing.decode(r));
          return [...staticListings, ...dynamicListings];
        } catch (_) {
          return staticListings;
        }
      });

  Future<AidokuMangaPageResult> getMangaList(
    AidokuListing listing, {
    int page = 1,
  }) =>
      _synchronized(() async {
        _lastCloudflareUrl = null;
        if (!_wasm.hasExport('get_manga_list')) {
          return _searchUnsafe(null, page: page);
        }
        final w = PostcardWriter();
        listing.encode(w);
        final rid = _allocBytes(w.toBytes());
        try {
          final res = await _wasm.call('get_manga_list', [rid, page]);
          final bytes = await _consumeResult((res.first as int).toSigned(32));
          final parsed = AidokuMangaPageResult.decode(PostcardReader(bytes));
          if (parsed.entries.isEmpty && _lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          return parsed;
        } catch (e) {
          if (e is AidokuCloudflareError) rethrow;
          if (_lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          rethrow;
        } finally {
          _destroyHandle(rid);
        }
      });

  Future<AidokuMangaPageResult> search(String? query, {int page = 1}) =>
      _synchronized(() => _searchUnsafe(query, page: page));

  Future<AidokuMangaPageResult> _searchUnsafe(String? query, {int page = 1}) async {
    _lastCloudflareUrl = null;
    final qRid = (query == null || query.trim().isEmpty)
        ? -1
        : _allocString(query.trim());
    // Empty Vec<FilterValue> in postcard is a single 0x00 length byte.
    final fRid = _allocBytes(Uint8List.fromList(const [0]));
    try {
      final res = await _wasm.call('get_search_manga_list', [qRid, page, fRid]);
      final bytes = await _consumeResult((res.first as int).toSigned(32));
      final parsed = AidokuMangaPageResult.decode(PostcardReader(bytes));
      if (parsed.entries.isEmpty && _lastCloudflareUrl != null) {
        throw AidokuCloudflareError(_lastCloudflareUrl!);
      }
      return parsed;
    } catch (e) {
      if (e is AidokuCloudflareError) rethrow;
      if (_lastCloudflareUrl != null) {
        throw AidokuCloudflareError(_lastCloudflareUrl!);
      }
      rethrow;
    } finally {
      if (qRid >= 0) _destroyHandle(qRid);
      _destroyHandle(fRid);
    }
  }

  Future<AidokuManga> getMangaUpdate(
    AidokuManga manga, {
    bool needsDetails = true,
    bool needsChapters = true,
  }) =>
      _synchronized(() async {
        _lastCloudflareUrl = null;
        final w = PostcardWriter();
        manga.encode(w);
        final rid = _allocBytes(w.toBytes());
        try {
          final res = await _wasm.call('get_manga_update', [
            rid,
            needsDetails ? 1 : 0,
            needsChapters ? 1 : 0,
          ]);
          final bytes = await _consumeResult((res.first as int).toSigned(32));
          final updated = AidokuManga.decode(PostcardReader(bytes));
          if (needsChapters &&
              (updated.chapters == null || updated.chapters!.isEmpty) &&
              _lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          return updated;
        } catch (e) {
          if (e is AidokuCloudflareError) rethrow;
          if (_lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          rethrow;
        } finally {
          _destroyHandle(rid);
        }
      });

  Future<List<AidokuPage>> getPageList(
    AidokuManga manga,
    AidokuChapter chapter,
  ) =>
      _synchronized(() async {
        _lastCloudflareUrl = null;
        final mw = PostcardWriter();
        manga.encode(mw);
        final cw = PostcardWriter();
        chapter.encode(cw);
        final mRid = _allocBytes(mw.toBytes());
        final cRid = _allocBytes(cw.toBytes());
        try {
          final res = await _wasm.call('get_page_list', [mRid, cRid]);
          final bytes = await _consumeResult((res.first as int).toSigned(32));
          final r = PostcardReader(bytes);
          final pages = r.readList(() => AidokuPage.decode(r));
          if (pages.isEmpty && _lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          return pages;
        } catch (e) {
          if (e is AidokuCloudflareError) rethrow;
          if (_lastCloudflareUrl != null) {
            throw AidokuCloudflareError(_lastCloudflareUrl!);
          }
          rethrow;
        } finally {
          _destroyHandle(mRid);
          _destroyHandle(cRid);
        }
      });

  Future<Map<String, String>> getImageHeaders(
    String url, {
    Map<String, String>? context,
  }) =>
      _synchronized(() async {
        await AidokuCookies.load();
        final out = <String, String>{};
        final uri = Uri.tryParse(url);
        final session = uri != null ? AidokuCookies.forUri(uri) : null;
        if (session != null) {
          if (session.cookies.isNotEmpty) out['Cookie'] = session.cookies;
          if (session.userAgent != null && session.userAgent!.isNotEmpty) {
            out['User-Agent'] = session.userAgent!;
          }
        }
        if (!_wasm.hasExport('get_image_request')) {
          final base = manifest.baseUrl;
          if (base != null && base.isNotEmpty) {
            out['Referer'] = base.endsWith('/') ? base : '$base/';
          }
          return out;
        }
        final uw = PostcardWriter()..writeString(url);
        final uRid = _allocBytes(uw.toBytes());
        int cRid = -1;
        if (context != null && context.isNotEmpty) {
          final cw = PostcardWriter()..writeStringMap(context);
          cRid = _allocBytes(cw.toBytes());
        }
        try {
          final res = await _wasm.call('get_image_request', [uRid, cRid]);
          final bytes = await _consumeResult((res.first as int).toSigned(32));
          final reqRid = PostcardReader(bytes).readVarInt32();
          final obj = _handles.remove(reqRid);
          if (obj is _NetRequestObj) {
            out.addAll(obj.headers);
          }
          return out;
        } catch (_) {
          final base = manifest.baseUrl;
          if (base != null && base.isNotEmpty) {
            out.putIfAbsent('Referer', () => base.endsWith('/') ? base : '$base/');
          }
          return out;
        } finally {
          _destroyHandle(uRid);
          if (cRid >= 0) _destroyHandle(cRid);
        }
      });

  // --- Host Import Table ---

  Map<String, Map<String, WasmHostFunc>> _buildImports() => {
        'env': {
          'print': (inst, args) {
            return const [];
          },
          'sleep': (inst, args) async {
            final secs = (args[0] as int).toSigned(32).clamp(0, 10);
            if (secs > 0) {
              await Future<void>.delayed(Duration(seconds: secs));
            }
            return const [];
          },
          'send_partial_result': (inst, args) {
            return const [];
          },
          'abort': (inst, args) {
            throw const WasmTrap('Source called env.abort');
          },
        },
        'std': {
          'destroy': (inst, args) {
            _destroyHandle((args[0] as int).toSigned(32));
            return const [];
          },
          'buffer_len': (inst, args) {
            final rid = (args[0] as int).toSigned(32);
            final obj = _handles[rid];
            if (obj is Uint8List) return [obj.length];
            return [-1];
          },
          'read_buffer': (inst, args) {
            final rid = (args[0] as int).toSigned(32);
            final ptr = (args[1] as int) & 0xFFFFFFFF;
            final len = (args[2] as int) & 0xFFFFFFFF;
            final obj = _handles[rid];
            if (obj is! Uint8List) return [-1];
            if (len > obj.length) return [-2];
            inst.writeBytes(ptr, obj.sublist(0, len));
            return [0];
          },
          'current_date': (inst, args) =>
              [DateTime.now().millisecondsSinceEpoch / 1000.0],
          'utc_offset': (inst, args) => [DateTime.now().timeZoneOffset.inSeconds],
          'parse_date': (inst, args) {
            final s = inst.readString(args[0] as int, args[1] as int);
            final fmt = inst.readString(args[2] as int, args[3] as int);
            final ts = _parseAidokuDate(s, fmt);
            return [ts];
          },
        },
        'defaults': {
          'get': (inst, args) {
            final key = inst.readString(args[0] as int, args[1] as int);
            if (!_defaults.containsKey(key)) return [-1];
            final val = _defaults[key];
            if (val == null) return [-1];
            final w = PostcardWriter();
            if (val is bool) {
              w.writeBool(val);
            } else if (val is int) {
              w.writeVarInt32(val);
            } else if (val is double) {
              w.writeF32(val);
            } else if (val is String) {
              w.writeString(val);
            } else if (val is List) {
              w.writeList(val.map((e) => e.toString()).toList(), w.writeString);
            } else if (val is Uint8List) {
              return [_allocBytes(val)];
            } else {
              return [-1];
            }
            return [_allocBytes(w.toBytes())];
          },
          'set': (inst, args) {
            final key = inst.readString(args[0] as int, args[1] as int);
            final kind = (args[2] as int) & 0xFF;
            final ptr = (args[3] as int).toSigned(32);
            if (kind == 6 || ptr <= 0) {
              _defaults.remove(key);
              _onDefaultSet?.call(key, null);
              return [0];
            }
            final len = inst.memView.getInt32(ptr, Endian.little);
            if (len < 8) return [-1];
            final payload = inst.readBytes(ptr + 8, len - 8);
            final r = PostcardReader(payload);
            Object? decoded;
            switch (kind) {
              case 0:
                decoded = payload;
              case 1:
                decoded = r.readBool();
              case 2:
                decoded = r.readVarInt32();
              case 3:
                decoded = r.readF32();
              case 4:
                decoded = r.readString();
              case 5:
                decoded = r.readList(r.readString);
              default:
                decoded = payload;
            }
            _defaults[key] = decoded;
            _onDefaultSet?.call(key, decoded);
            return [0];
          },
        },
        'net': _buildNetImports(),
        'html': _buildHtmlImports(),
        'js': _buildJsStubs(),
        'canvas': _buildCanvasStubs(),
      };

  Map<String, WasmHostFunc> _buildNetImports() => {
        'init': (inst, args) {
          final mIdx = (args[0] as int).toSigned(32);
          if (mIdx < 0 || mIdx >= _httpMethods.length) return [-3];
          return [_allocHandle(_NetRequestObj(_httpMethods[mIdx]))];
        },
        'set_url': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          req.url = inst.readString(args[1] as int, args[2] as int);
          return [0];
        },
        'set_header': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final k = inst.readString(args[1] as int, args[2] as int);
          final v = inst.readString(args[3] as int, args[4] as int);
          req.headers[k] = v;
          return [0];
        },
        'set_body': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          req.body = inst.readBytes(args[1] as int, args[2] as int);
          return [0];
        },
        'set_timeout': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final secs = (args[1] as double).clamp(1.0, 60.0);
          req.timeout = Duration(milliseconds: (secs * 1000).round());
          return [0];
        },
        'set_rate_limit': (inst, args) => const [],
        'send': (inst, args) async {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final code = await _executeRequest(req);
          return [code];
        },
        'send_all': (inst, args) async {
          final ptr = (args[0] as int) & 0xFFFFFFFF;
          final count = (args[1] as int) & 0xFFFFFFFF;
          final rids = <int>[];
          for (var i = 0; i < count; i++) {
            rids.add(inst.memView.getInt32(ptr + i * 4, Endian.little));
          }
          await Future.wait(rids.map((rid) async {
            final req = _handles[rid];
            if (req is _NetRequestObj) {
              await _executeRequest(req);
            }
          }));
          return [0];
        },
        'data_len': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final d = req.responseData;
          if (d == null) return [-7];
          return [d.length];
        },
        'read_data': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final d = req.responseData;
          if (d == null) return [-7];
          final ptr = (args[1] as int) & 0xFFFFFFFF;
          final size = (args[2] as int) & 0xFFFFFFFF;
          if (size > d.length) return [-6];
          inst.writeBytes(ptr, d.sublist(0, size));
          return [0];
        },
        'get_status_code': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          return [req.statusCode ?? -8];
        },
        'get_header': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final key = inst.readString(args[1] as int, args[2] as int).toLowerCase();
          for (final e in req.responseHeaders.entries) {
            if (e.key.toLowerCase() == key) {
              return [_allocString(e.value)];
            }
          }
          return [-8];
        },
        'get_url': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final u = req.finalUrl ?? req.url;
          if (u == null) return [-9];
          return [_allocString(u)];
        },
        'html': (inst, args) {
          final req = _handles[(args[0] as int).toSigned(32)];
          if (req is! _NetRequestObj) return [-1];
          final d = req.responseData;
          if (d == null) return [-7];
          final doc = html_parser.parse(utf8.decode(d, allowMalformed: true));
          return [_allocHandle(_HtmlObj.document(doc, baseUri: req.finalUrl ?? req.url ?? ''))];
        },
        'get_image': (inst, args) => [-12],
      };

  Future<int> _executeRequest(_NetRequestObj req) async {
    final rawUrl = req.url;
    if (rawUrl == null || rawUrl.isEmpty) return -9;
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || !uri.hasScheme) return -4;

    try {
      await AidokuCookies.load();
      final session = AidokuCookies.forUri(uri);

      // If this domain is already marked as WebView-backed (e.g. Cloudflare-verified),
      // fetch directly through the real browser WebView so TLS & cookies match 100%.
      if (req.method == 'GET' &&
          AidokuCookies.supportsWebView &&
          session?.useWebView == true) {
        final wv = await AidokuCookies.fetchViaWebView(
          rawUrl,
          headers: req.headers.isEmpty ? null : req.headers,
          timeout: req.timeout,
        );
        if (wv != null) {
          req.statusCode = wv.statusCode;
          req.responseHeaders = const {};
          req.responseData = wv.bodyBytes;
          req.finalUrl = wv.finalUrl;
          if (wv.isCloudflare) {
            _lastCloudflareUrl = wv.finalUrl;
          }
          return 0;
        }
      }

      final r = http.Request(req.method, uri);
      r.headers.addAll({
        'User-Agent': session?.userAgent ??
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
        ...req.headers,
      });
      if (session != null && session.cookies.isNotEmpty) {
        final existing = r.headers['Cookie'] ?? r.headers['cookie'];
        r.headers['Cookie'] = (existing != null && existing.isNotEmpty)
            ? '$existing; ${session.cookies}'
            : session.cookies;
        if (session.userAgent != null && session.userAgent!.isNotEmpty) {
          r.headers['User-Agent'] = session.userAgent!;
        }
      }
      if (req.body != null) {
        r.bodyBytes = req.body!;
      }
      final streamed = await _client.send(r).timeout(req.timeout);
      final response = await http.Response.fromStream(streamed);
      req.statusCode = response.statusCode;
      req.responseHeaders = response.headers;
      req.responseData = response.bodyBytes;
      req.finalUrl = response.request?.url.toString() ?? rawUrl;

      await AidokuCookies.captureResponseCookies(
        response.request?.url ?? uri,
        response.headers['set-cookie'],
      );

      if (_isCloudflareChallenge(response)) {
        // Try a headless WebView fetch once: JS-only Cloudflare checks pass automatically
        // in the real browser engine without interrupting the user.
        if (req.method == 'GET' && AidokuCookies.supportsWebView) {
          final wv = await AidokuCookies.fetchViaWebView(
            rawUrl,
            headers: req.headers.isEmpty ? null : req.headers,
            timeout: req.timeout,
          );
          if (wv != null) {
            req.statusCode = wv.statusCode;
            req.responseData = wv.bodyBytes;
            req.finalUrl = wv.finalUrl;
            if (!wv.isCloudflare) {
              return 0;
            }
          }
        }
        _lastCloudflareUrl = req.finalUrl ?? rawUrl;
      }
      return 0;
    } catch (_) {
      return -10;
    }
  }

  static bool _isCloudflareChallenge(http.Response res) {
    if (res.statusCode != 403 && res.statusCode != 503) return false;
    final mitigated = (res.headers['cf-mitigated'] ?? '').toLowerCase();
    if (mitigated.contains('challenge')) return true;
    final server = (res.headers['server'] ?? '').toLowerCase();
    if (!server.contains('cloudflare')) return false;
    final snippet = utf8.decode(
      res.bodyBytes.length > 4096 ? res.bodyBytes.sublist(0, 4096) : res.bodyBytes,
      allowMalformed: true,
    );
    return snippet.contains('challenges.cloudflare.com') ||
        snippet.contains('Just a moment') ||
        snippet.contains('_cf_chl_opt');
  }

  Map<String, WasmHostFunc> _buildHtmlImports() {
    _HtmlObj? getHtml(Object rawRid) {
      final obj = _handles[(rawRid as int).toSigned(32)];
      return obj is _HtmlObj ? obj : null;
    }

    dom.Element? firstElement(_HtmlObj obj) {
      if (obj.element != null) return obj.element;
      if (obj.doc != null) return obj.doc!.documentElement;
      if (obj.elements != null && obj.elements!.isNotEmpty) {
        return obj.elements!.first;
      }
      return null;
    }

    List<dom.Element> queryAll(_HtmlObj obj, String selector) {
      final clean = selector.trim();
      if (clean.isEmpty) return const [];
      try {
        if (obj.doc != null) {
          return obj.doc!.querySelectorAll(clean);
        }
        if (obj.element != null) {
          return obj.element!.querySelectorAll(clean);
        }
        if (obj.elements != null) {
          final out = <dom.Element>[];
          for (final el in obj.elements!) {
            out.addAll(el.querySelectorAll(clean));
          }
          return out;
        }
      } catch (_) {
        // Fallback for simple :contains(...) selectors used by some SwiftSoup sources
        final m = RegExp(r'^(.*):contains\((.+)\)$').firstMatch(clean);
        if (m != null) {
          final baseSel = m.group(1)!.trim();
          final needle = m.group(2)!.trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
          final candidates = queryAll(obj, baseSel.isEmpty ? '*' : baseSel);
          return candidates.where((e) => e.text.contains(needle)).toList();
        }
      }
      return const [];
    }

    return {
      'parse': (inst, args) {
        final htmlStr = inst.readString(args[0] as int, args[1] as int);
        final baseUri = inst.readString(args[2] as int, args[3] as int);
        final doc = html_parser.parse(htmlStr);
        return [_allocHandle(_HtmlObj.document(doc, baseUri: baseUri))];
      },
      'parse_fragment': (inst, args) {
        final htmlStr = inst.readString(args[0] as int, args[1] as int);
        final baseUri = inst.readString(args[2] as int, args[3] as int);
        final doc = html_parser.parse(htmlStr);
        return [_allocHandle(_HtmlObj.document(doc, baseUri: baseUri))];
      },
      'escape': (inst, args) {
        final s = inst.readString(args[0] as int, args[1] as int);
        final escaped = const HtmlEscape().convert(s);
        return [_allocString(escaped)];
      },
      'unescape': (inst, args) {
        final s = inst.readString(args[0] as int, args[1] as int);
        final doc = html_parser.parseFragment(s);
        return [_allocString(doc.text ?? s)];
      },
      'kind': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.doc != null) return [0]; // Document
        if (obj.element != null) return [1]; // Element
        return [2]; // ElementList
      },
      'select': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final sel = inst.readString(args[1] as int, args[2] as int);
        final matched = queryAll(obj, sel);
        return [_allocHandle(_HtmlObj.list(matched, baseUri: obj.baseUri))];
      },
      'select_first': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final sel = inst.readString(args[1] as int, args[2] as int);
        final matched = queryAll(obj, sel);
        if (matched.isEmpty) return [-5];
        return [_allocHandle(_HtmlObj.element(matched.first, baseUri: obj.baseUri))];
      },
      'size': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.elements != null) return [obj.elements!.length];
        return [1];
      },
      'get': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final idx = (args[1] as int) & 0xFFFFFFFF;
        if (obj.elements != null) {
          if (idx >= obj.elements!.length) return [-5];
          return [_allocHandle(_HtmlObj.element(obj.elements![idx], baseUri: obj.baseUri))];
        }
        return idx == 0 ? [args[0]] : [-5];
      },
      'first': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocHandle(_HtmlObj.element(el, baseUri: obj.baseUri))];
      },
      'last': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.elements != null) {
          if (obj.elements!.isEmpty) return [-5];
          return [_allocHandle(_HtmlObj.element(obj.elements!.last, baseUri: obj.baseUri))];
        }
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocHandle(_HtmlObj.element(el, baseUri: obj.baseUri))];
      },
      'text': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.elements != null) {
          final joined = obj.elements!.map((e) => e.text.trim()).where((s) => s.isNotEmpty).join(' ');
          return [_allocString(joined)];
        }
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocString(el.text.replaceAll(RegExp(r'\s+'), ' ').trim())];
      },
      'untrimmed_text': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocString(el.text)];
      },
      'own_text': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final el = firstElement(obj);
        if (el == null) return [-5];
        final own = el.nodes
            .whereType<dom.Text>()
            .map((t) => t.data)
            .join('')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        return [_allocString(own)];
      },
      'data': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocString(el.text)];
      },
      'html': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.doc != null) return [_allocString(obj.doc!.outerHtml)];
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocString(el.innerHtml)];
      },
      'outer_html': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        if (obj.doc != null) return [_allocString(obj.doc!.outerHtml)];
        final el = firstElement(obj);
        if (el == null) return [-5];
        return [_allocString(el.outerHtml)];
      },
      'attr': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        final key = inst.readString(args[1] as int, args[2] as int);
        final el = firstElement(obj);
        if (el == null) return [-5];
        // Handle SwiftSoup's `abs:href` / `abs:src` convention
        if (key.startsWith('abs:')) {
          final realKey = key.substring(4);
          final raw = el.attributes[realKey];
          if (raw == null) return [-5];
          if (obj.baseUri.isNotEmpty) {
            final base = Uri.tryParse(obj.baseUri);
            if (base != null) {
              return [_allocString(base.resolve(raw).toString())];
            }
          }
          return [_allocString(raw)];
        }
        final val = el.attributes[key];
        if (val == null) return [-5];
        return [_allocString(val)];
      },
      'has_attr': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [0];
        final key = inst.readString(args[1] as int, args[2] as int);
        return [el.attributes.containsKey(key) ? 1 : 0];
      },
      'set_attr': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        final k = inst.readString(args[1] as int, args[2] as int);
        final v = inst.readString(args[3] as int, args[4] as int);
        el.attributes[k] = v;
        return [0];
      },
      'remove_attr': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        final k = inst.readString(args[1] as int, args[2] as int);
        el.attributes.remove(k);
        return [0];
      },
      'tag_name': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-5];
        return [_allocString(el.localName ?? '')];
      },
      'id': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-5];
        return [_allocString(el.id)];
      },
      'class_name': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-5];
        return [_allocString(el.className)];
      },
      'has_class': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [0];
        final cls = inst.readString(args[1] as int, args[2] as int);
        return [el.classes.contains(cls) ? 1 : 0];
      },
      'add_class': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        el.classes.add(inst.readString(args[1] as int, args[2] as int));
        return [0];
      },
      'remove_class': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        el.classes.remove(inst.readString(args[1] as int, args[2] as int));
        return [0];
      },
      'parent': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        final p = el?.parent;
        if (p == null) return [-5];
        return [_allocHandle(_HtmlObj.element(p, baseUri: obj!.baseUri))];
      },
      'children': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-5];
        return [_allocHandle(_HtmlObj.list(el.children, baseUri: obj!.baseUri))];
      },
      'child_nodes': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-5];
        return [_allocHandle(_HtmlObj.list(el.children, baseUri: obj!.baseUri))];
      },
      'siblings': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        final p = el?.parent;
        if (p == null) return [-5];
        final sibs = p.children.where((c) => !identical(c, el)).toList();
        return [_allocHandle(_HtmlObj.list(sibs, baseUri: obj!.baseUri))];
      },
      'next': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        final n = el?.nextElementSibling;
        if (n == null) return [-5];
        return [_allocHandle(_HtmlObj.element(n, baseUri: obj!.baseUri))];
      },
      'previous': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        final p = el?.previousElementSibling;
        if (p == null) return [-5];
        return [_allocHandle(_HtmlObj.element(p, baseUri: obj!.baseUri))];
      },
      'base_uri': (inst, args) {
        final obj = getHtml(args[0]);
        if (obj == null) return [-1];
        return [_allocString(obj.baseUri)];
      },
      'set_text': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        el.text = inst.readString(args[1] as int, args[2] as int);
        return [0];
      },
      'set_html': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        el.innerHtml = inst.readString(args[1] as int, args[2] as int);
        return [0];
      },
      'prepend': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        final frag = html_parser.parseFragment(
          inst.readString(args[1] as int, args[2] as int),
        );
        el.nodes.insertAll(0, frag.nodes.toList());
        return [0];
      },
      'append': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        final frag = html_parser.parseFragment(
          inst.readString(args[1] as int, args[2] as int),
        );
        el.nodes.addAll(frag.nodes.toList());
        return [0];
      },
      'remove': (inst, args) {
        final obj = getHtml(args[0]);
        final el = obj != null ? firstElement(obj) : null;
        if (el == null) return [-1];
        el.remove();
        return [0];
      },
    };
  }

  Map<String, WasmHostFunc> _buildJsStubs() => {
        'context_create': (inst, args) => [-1],
        'context_eval': (inst, args) => [-1],
        'context_get': (inst, args) => [-1],
        'webview_load': (inst, args) => [-1],
        'webview_eval': (inst, args) => [-1],
      };

  Map<String, WasmHostFunc> _buildCanvasStubs() => {
        'new_context': (inst, args) => [-1],
        'set_transform': (inst, args) => [-1],
        'draw_image': (inst, args) => [-1],
        'copy_image': (inst, args) => [-1],
        'draw_path': (inst, args) => [-1],
        'stroke_path': (inst, args) => [-1],
        'draw_text': (inst, args) => [-1],
        'get_image': (inst, args) => [-1],
        'new_font': (inst, args) => [-1],
        'system_font': (inst, args) => [-1],
        'load_font': (inst, args) => [-1],
        'new_image': (inst, args) => [-1],
        'get_image_data': (inst, args) => [-1],
        'get_image_width': (inst, args) => [0.0],
        'get_image_height': (inst, args) => [0.0],
      };

  /// Best-effort parser for Aidoku `std.parse_date` strings.
  static double _parseAidokuDate(String input, String format) {
    final s = input.trim();
    if (s.isEmpty) return -1.0;

    // 1. ISO-8601 / RFC3339 directly
    final iso = DateTime.tryParse(s);
    if (iso != null) {
      return iso.toUtc().millisecondsSinceEpoch / 1000.0;
    }

    // 2. Relative English dates ("2 hours ago", "3 days ago", "yesterday", "just now")
    final lower = s.toLowerCase();
    final now = DateTime.now().toUtc();
    if (lower == 'just now' || lower == 'now' || lower == 'today') {
      return now.millisecondsSinceEpoch / 1000.0;
    }
    if (lower == 'yesterday') {
      return now.subtract(const Duration(days: 1)).millisecondsSinceEpoch / 1000.0;
    }
    final rel = RegExp(
      r'(\d+)\s*(sec|second|min|minute|hour|hr|day|week|wk|month|mo|year|yr)s?\s*ago',
    ).firstMatch(lower);
    if (rel != null) {
      final n = int.tryParse(rel.group(1)!) ?? 0;
      final unit = rel.group(2)!;
      final d = switch (unit) {
        'sec' || 'second' => Duration(seconds: n),
        'min' || 'minute' => Duration(minutes: n),
        'hour' || 'hr' => Duration(hours: n),
        'day' => Duration(days: n),
        'week' || 'wk' => Duration(days: n * 7),
        'month' || 'mo' => Duration(days: n * 30),
        'year' || 'yr' => Duration(days: n * 365),
        _ => Duration.zero,
      };
      return now.subtract(d).millisecondsSinceEpoch / 1000.0;
    }

    // 3. Month-name formats ("January 5, 2025", "Jan 5 2025", "5 Jan 2025")
    const months = {
      'jan': 1, 'january': 1,
      'feb': 2, 'february': 2,
      'mar': 3, 'march': 3,
      'apr': 4, 'april': 4,
      'may': 5,
      'jun': 6, 'june': 6,
      'jul': 7, 'july': 7,
      'aug': 8, 'august': 8,
      'sep': 9, 'sept': 9, 'september': 9,
      'oct': 10, 'october': 10,
      'nov': 11, 'november': 11,
      'dec': 12, 'december': 12,
    };
    final mdy = RegExp(
      r'([a-zA-Z]+)\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})',
    ).firstMatch(s);
    if (mdy != null) {
      final mo = months[mdy.group(1)!.toLowerCase()];
      final day = int.tryParse(mdy.group(2)!);
      final yr = int.tryParse(mdy.group(3)!);
      if (mo != null && day != null && yr != null) {
        return DateTime.utc(yr, mo, day).millisecondsSinceEpoch / 1000.0;
      }
    }
    final dmy = RegExp(
      r'(\d{1,2})(?:st|nd|rd|th)?\s+([a-zA-Z]+),?\s+(\d{4})',
    ).firstMatch(s);
    if (dmy != null) {
      final day = int.tryParse(dmy.group(1)!);
      final mo = months[dmy.group(2)!.toLowerCase()];
      final yr = int.tryParse(dmy.group(3)!);
      if (mo != null && day != null && yr != null) {
        return DateTime.utc(yr, mo, day).millisecondsSinceEpoch / 1000.0;
      }
    }

    // 4. Numeric formats (MM-dd-yyyy, yyyy/MM/dd, dd/MM/yyyy + optional HH:mm)
    final numMatch = RegExp(
      r'(\d{1,4})[-/.](\d{1,2})[-/.](\d{1,4})(?:[T\s]+(\d{1,2}):(\d{2})(?::(\d{2}))?)?',
    ).firstMatch(s);
    if (numMatch != null) {
      final a = int.parse(numMatch.group(1)!);
      final b = int.parse(numMatch.group(2)!);
      final c = int.parse(numMatch.group(3)!);
      final hh = int.tryParse(numMatch.group(4) ?? '0') ?? 0;
      final mm = int.tryParse(numMatch.group(5) ?? '0') ?? 0;
      final ss = int.tryParse(numMatch.group(6) ?? '0') ?? 0;
      int yr, mo, day;
      if (a > 31) {
        yr = a; mo = b; day = c;
      } else if (format.startsWith('dd') || a > 12) {
        day = a; mo = b; yr = c < 100 ? 2000 + c : c;
      } else {
        mo = a; day = b; yr = c < 100 ? 2000 + c : c;
      }
      if (mo >= 1 && mo <= 12 && day >= 1 && day <= 31) {
        return DateTime.utc(yr, mo, day, hh, mm, ss).millisecondsSinceEpoch / 1000.0;
      }
    }

    return -1.0;
  }
}
