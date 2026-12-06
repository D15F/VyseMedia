import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../net.dart';
import '../../../models/manga/manga.dart';
import '../../../models/manga/manga_chapter.dart';
import 'aidoku_cookies.dart';
import 'aidoku_models.dart';
import 'aidoku_runtime.dart';

/// Parsed Aidoku repository index (`index.min.json`).
@immutable
class AidokuRepoIndex {
  final String url;
  final String name;
  final List<AidokuRepoEntry> entries;

  const AidokuRepoIndex({
    required this.url,
    required this.name,
    required this.entries,
  });
}

/// Manages Aidoku repositories, installed `.aix` extensions, WASM runtime
/// instances, and VyseTV `Manga` / `MangaChapter` conversions.
abstract final class AidokuSources {
  static const String defaultCommunityRepo =
      'https://aidoku-community.github.io/sources/index.min.json';

  static const String _reposKey = 'aidoku.repos.v1';
  static const String _installedKey = 'aidoku.installed.v1';
  static const String _defaultsPrefix = 'aidoku.defaults.v1.';

  /// Saved repository URLs.
  static final ValueNotifier<List<String>> repos = ValueNotifier(const []);

  /// Installed Aidoku extensions (device-wide).
  static final ValueNotifier<List<AidokuSourceManifest>> installed =
      ValueNotifier(const []);

  static bool _loaded = false;
  static Future<void>? _loading;
  static final Map<String, Future<AidokuRuntime>> _runtimes = {};
  static final Map<String, Future<({Manga manga, List<MangaChapter> chapters})>>
      _seriesCache = {};
  static final Map<String, Map<String, String>> _imageHeaders = {};

  /// Whether [id] belongs to an Aidoku extension series or chapter.
  static bool isAidoku(String id) => id.startsWith('aidoku:');

  /// Extracts the Aidoku source id from a series or chapter id.
  static String? sourceIdOf(String id) {
    if (!id.startsWith('aidoku:')) return null;
    final rest = id.substring(7);
    final sep = rest.indexOf(':');
    if (sep <= 0) return null;
    return rest.substring(0, sep);
  }

  /// Human-readable source name for an Aidoku series/chapter id.
  static String sourceNameOf(String id) {
    final sid = sourceIdOf(id);
    if (sid == null) return 'Aidoku';
    for (final m in installed.value) {
      if (m.id == sid) return m.name;
    }
    return sid;
  }

  /// Image headers cached for [url] (from Aidoku's `get_image_request` or baseUrl).
  static Map<String, String>? headersFor(String url) => _imageHeaders[url];

  static String _sanitizeDirName(String sourceId) =>
      sourceId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  static Future<Directory> _sourceDir(String sourceId) async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}${Platform.pathSeparator}aidoku${Platform.pathSeparator}${_sanitizeDirName(sourceId)}');
  }

  /// Loads saved repo URLs and installed extensions from disk.
  static Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _doLoad();
  }

  static Future<void> _doLoad() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedRepos = prefs.getStringList(_reposKey) ?? const <String>[];
      repos.value = List<String>.unmodifiable(savedRepos);

      final rawInstalled = prefs.getString(_installedKey);
      if (rawInstalled != null && rawInstalled.isNotEmpty) {
        final decoded = jsonDecode(rawInstalled);
        if (decoded is List) {
          final list = <AidokuSourceManifest>[];
          for (final item in decoded) {
            if (item is Map) {
              final m = AidokuSourceManifest.fromStoredJson(
                Map<String, dynamic>.from(item),
              );
              if (m.id.isNotEmpty) list.add(m);
            }
          }
          installed.value = List<AidokuSourceManifest>.unmodifiable(list);
        }
      }
      _loaded = true;
    } catch (_) {
      _loaded = true;
    } finally {
      _loading = null;
    }
  }

  static Future<void> _saveRepos(List<String> list) async {
    repos.value = List<String>.unmodifiable(list);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_reposKey, list);
  }

  static Future<void> _saveInstalled(List<AidokuSourceManifest> list) async {
    installed.value = List<AidokuSourceManifest>.unmodifiable(list);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _installedKey,
      jsonEncode(list.map((m) => m.toJson()).toList()),
    );
  }

  /// Normalizes a repo URL so users can paste either the base site URL or the
  /// direct `index.min.json` URL.
  static String normalizeRepoUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.endsWith('.json')) return trimmed;
    final slash = trimmed.endsWith('/') ? trimmed : '$trimmed/';
    return '${slash}index.min.json';
  }

  static Future<void> addRepo(String rawUrl) async {
    await load();
    final url = normalizeRepoUrl(rawUrl);
    if (url.isEmpty) return;
    if (repos.value.contains(url)) return;
    await _saveRepos([...repos.value, url]);
  }

  static Future<void> removeRepo(String url) async {
    await load();
    await _saveRepos([for (final r in repos.value) if (r != url) r]);
  }

  /// Fetches and parses an Aidoku repository index (`index.min.json`).
  static Future<AidokuRepoIndex> fetchRepoIndex(String repoUrl) async {
    final url = normalizeRepoUrl(repoUrl);
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) {
      throw const FormatException('Invalid repository URL');
    }
    final res = await netClient.get(uri).timeout(const Duration(seconds: 20));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException('HTTP ${res.statusCode} fetching $url');
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes, allowMalformed: true));
    if (decoded is! Map) {
      throw const FormatException('Unexpected repository index format');
    }
    final name = (decoded['name'] ?? uri.host).toString().trim();
    final rawSources = decoded['sources'];
    final entries = <AidokuRepoEntry>[];
    if (rawSources is List) {
      for (final item in rawSources) {
        if (item is Map) {
          final e = AidokuRepoEntry.fromJson(
            Map<String, dynamic>.from(item),
            repoUrl: url,
          );
          if (e.id.isNotEmpty && e.downloadUrl.isNotEmpty) {
            entries.add(e);
          }
        }
      }
    }
    return AidokuRepoIndex(url: url, name: name, entries: entries);
  }

  /// Downloads and installs an extension from a repository entry.
  static Future<AidokuSourceManifest> installEntry(AidokuRepoEntry entry) async {
    final uri = Uri.tryParse(entry.downloadUrl);
    if (uri == null || !uri.hasScheme) {
      throw const FormatException('Invalid .aix download URL');
    }
    final res = await netClient.get(uri).timeout(const Duration(seconds: 30));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException('HTTP ${res.statusCode} downloading ${entry.name}');
    }
    return installAixBytes(
      res.bodyBytes,
      iconUrl: entry.iconUrl,
      repoUrl: entry.repoUrl,
    );
  }

  /// Extracts and installs a raw `.aix` package on disk.
  static Future<AidokuSourceManifest> installAixBytes(
    Uint8List aixBytes, {
    String? iconUrl,
    String? repoUrl,
  }) async {
    await load();
    final files = extractAixArchive(aixBytes);
    final sourceJsonBytes = _findEntry(files, 'source.json');
    final wasmBytes = _findEntry(files, 'main.wasm');
    if (sourceJsonBytes == null || wasmBytes == null) {
      throw const FormatException('Invalid .aix package (missing source.json or main.wasm)');
    }
    final sourceMap = jsonDecode(
      utf8.decode(sourceJsonBytes, allowMalformed: true),
    );
    if (sourceMap is! Map) {
      throw const FormatException('Invalid source.json in .aix package');
    }
    final manifest = AidokuSourceManifest.fromSourceJson(
      Map<String, dynamic>.from(sourceMap),
      iconUrl: iconUrl,
      repoUrl: repoUrl,
    );
    if (manifest.id.isEmpty) {
      throw const FormatException('Extension source.json is missing id');
    }

    final dir = await _sourceDir(manifest.id);
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}main.wasm')
        .writeAsBytes(wasmBytes, flush: true);
    await File('${dir.path}${Platform.pathSeparator}source.json')
        .writeAsBytes(sourceJsonBytes, flush: true);
    final settingsBytes = _findEntry(files, 'settings.json');
    if (settingsBytes != null) {
      await File('${dir.path}${Platform.pathSeparator}settings.json')
          .writeAsBytes(settingsBytes, flush: true);
    }
    final iconBytes = _findEntry(files, 'icon.png');
    if (iconBytes != null) {
      await File('${dir.path}${Platform.pathSeparator}icon.png')
          .writeAsBytes(iconBytes, flush: true);
    }

    // Evict any cached runtime & series data for this source id.
    _runtimes.remove(manifest.id);
    _seriesCache.removeWhere((k, _) => k.startsWith('aidoku:${manifest.id}:'));

    final updated = [
      for (final m in installed.value) if (m.id != manifest.id) m,
      manifest,
    ];
    await _saveInstalled(updated);
    return manifest;
  }

  /// Uninstalls an Aidoku extension and removes its files from disk.
  static Future<void> uninstall(String sourceId) async {
    await load();
    _runtimes.remove(sourceId);
    _seriesCache.removeWhere((k, _) => k.startsWith('aidoku:$sourceId:'));
    final updated = [for (final m in installed.value) if (m.id != sourceId) m];
    await _saveInstalled(updated);
    try {
      final dir = await _sourceDir(sourceId);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  static Uint8List? _findEntry(Map<String, Uint8List> files, String fileName) {
    for (final e in files.entries) {
      if (e.key == fileName || e.key.endsWith('/$fileName')) {
        return e.value;
      }
    }
    return null;
  }

  /// Returns (and caches) a live [AidokuRuntime] for an installed source.
  static Future<AidokuRuntime> runtimeFor(String sourceId) {
    final existing = _runtimes[sourceId];
    if (existing != null) return existing;
    final job = _loadRuntime(sourceId);
    _runtimes[sourceId] = job;
    job.then((_) {}, onError: (Object _) {
      if (_runtimes[sourceId] == job) _runtimes.remove(sourceId);
    });
    return job;
  }

  static Future<AidokuRuntime> _loadRuntime(String sourceId) async {
    await load();
    final manifest = installed.value.where((m) => m.id == sourceId).firstOrNull;
    if (manifest == null) {
      throw StateError('Aidoku extension "$sourceId" is not installed');
    }
    final dir = await _sourceDir(sourceId);
    final wasmFile = File('${dir.path}${Platform.pathSeparator}main.wasm');
    if (!await wasmFile.exists()) {
      throw StateError('Missing WASM binary for Aidoku extension "$sourceId"');
    }
    final wasmBytes = await wasmFile.readAsBytes();

    final settingsFile = File('${dir.path}${Platform.pathSeparator}settings.json');
    final initialDefaults = await settingsFile.exists()
        ? parseAidokuDefaultSettings(await settingsFile.readAsBytes())
        : <String, Object?>{};

    // Merge saved user defaults for this source.
    final prefs = await SharedPreferences.getInstance();
    final savedJson = prefs.getString('$_defaultsPrefix$sourceId');
    if (savedJson != null && savedJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(savedJson);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            initialDefaults[e.key.toString()] = e.value;
          }
        }
      } catch (_) {}
    }

    return AidokuRuntime.load(
      manifest: manifest,
      wasmBytes: wasmBytes,
      initialDefaults: initialDefaults,
      onDefaultSet: (key, value) {
        _persistDefault(sourceId, key, value);
      },
    );
  }

  static Future<void> _persistDefault(
    String sourceId,
    String key,
    Object? value,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final k = '$_defaultsPrefix$sourceId';
      final existing = <String, dynamic>{};
      final raw = prefs.getString(k);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          existing.addAll(Map<String, dynamic>.from(decoded));
        }
      }
      if (value == null) {
        existing.remove(key);
      } else if (value is bool ||
          value is int ||
          value is double ||
          value is String ||
          value is List) {
        existing[key] = value;
      }
      await prefs.setString(k, jsonEncode(existing));
    } catch (_) {}
  }

  // --- VyseTV Manga API Adapters ---

  static String _seriesId(String sourceId, String mangaKey) =>
      'aidoku:$sourceId:$mangaKey';

  static String _chapterId(
    String sourceId,
    String mangaKey,
    String chapterKey,
  ) =>
      'aidoku:$sourceId:ch:$mangaKey\x1f$chapterKey';

  static ({String sourceId, String mangaKey})? _parseSeriesId(String id) {
    if (!id.startsWith('aidoku:')) return null;
    final rest = id.substring(7);
    final sep = rest.indexOf(':');
    if (sep <= 0) return null;
    final sourceId = rest.substring(0, sep);
    final mangaKey = rest.substring(sep + 1);
    if (mangaKey.startsWith('ch:')) return null;
    return (sourceId: sourceId, mangaKey: mangaKey);
  }

  static ({String sourceId, String mangaKey, String chapterKey})?
      _parseChapterId(String id) {
    if (!id.startsWith('aidoku:')) return null;
    final rest = id.substring(7);
    final sep = rest.indexOf(':ch:');
    if (sep <= 0) return null;
    final sourceId = rest.substring(0, sep);
    final keys = rest.substring(sep + 4);
    final split = keys.indexOf('\x1f');
    if (split <= 0) return null;
    return (
      sourceId: sourceId,
      mangaKey: keys.substring(0, split),
      chapterKey: keys.substring(split + 1),
    );
  }

  static void _cacheCoverHeaders(AidokuSourceManifest manifest, String? cover) {
    if (cover == null || cover.isEmpty) return;
    final h = <String, String>{};
    final base = manifest.baseUrl;
    if (base != null && base.isNotEmpty) {
      h['Referer'] = base.endsWith('/') ? base : '$base/';
    }
    final uri = Uri.tryParse(cover);
    final session = uri != null ? AidokuCookies.forUri(uri) : null;
    if (session != null) {
      if (session.cookies.isNotEmpty) h['Cookie'] = session.cookies;
      if (session.userAgent != null && session.userAgent!.isNotEmpty) {
        h['User-Agent'] = session.userAgent!;
      }
    }
    if (h.isNotEmpty) {
      _imageHeaders[cover] = h;
    }
  }

  static Manga _toVyseManga(AidokuSourceManifest manifest, AidokuManga am) {
    final cover = (am.cover != null && am.cover!.startsWith('http'))
        ? am.cover
        : null;
    _cacheCoverHeaders(manifest, cover);
    final authors = [
      ...?am.authors,
      ...?am.artists,
    ].where((s) => s.trim().isNotEmpty).toSet().join(', ');
    return Manga(
      id: _seriesId(manifest.id, am.key),
      title: am.title.trim().isEmpty ? am.key : am.title.trim(),
      url: am.url ?? am.key,
      coverNormal: cover,
      coverSmall: cover,
      type: manifest.name,
      status: am.statusLabel().isEmpty ? null : am.statusLabel(),
      author: authors.isEmpty ? null : authors,
      tags: am.tags ?? const [],
      synopsis: am.description,
    );
  }

  /// Browses the default or given listing of an installed Aidoku source.
  static Future<List<Manga>> browse(
    AidokuSourceManifest manifest, {
    AidokuListing? listing,
    int page = 1,
  }) async {
    final rt = await runtimeFor(manifest.id);
    AidokuMangaPageResult res;
    if (listing != null) {
      res = await rt.getMangaList(listing, page: page);
    } else {
      final listings = await rt.getListings();
      if (listings.isNotEmpty) {
        res = await rt.getMangaList(listings.first, page: page);
      } else {
        res = await rt.search(null, page: page);
      }
    }
    return [for (final m in res.entries) _toVyseManga(manifest, m)];
  }

  /// Searches an installed Aidoku source.
  static Future<List<Manga>> search(
    AidokuSourceManifest manifest,
    String query, {
    int page = 1,
  }) async {
    final rt = await runtimeFor(manifest.id);
    final res = await rt.search(query, page: page);
    return [for (final m in res.entries) _toVyseManga(manifest, m)];
  }

  /// Fetches details and chapters for an Aidoku series (cached per run).
  static Future<({Manga manga, List<MangaChapter> chapters})> series(Manga m) {
    final f = _seriesCache[m.id] ??= _loadSeries(m);
    f.then((_) {}, onError: (Object _) {
      if (_seriesCache[m.id] == f) _seriesCache.remove(m.id);
    });
    return f;
  }

  static Future<({Manga manga, List<MangaChapter> chapters})> _loadSeries(
    Manga m,
  ) async {
    final parsed = _parseSeriesId(m.id);
    if (parsed == null) {
      throw StateError('Invalid Aidoku series id: ${m.id}');
    }
    final rt = await runtimeFor(parsed.sourceId);
    final input = AidokuManga(
      key: parsed.mangaKey,
      title: m.title,
      cover: m.coverNormal ?? m.coverSmall,
      url: m.url,
    );
    final updated = await rt.getMangaUpdate(
      input,
      needsDetails: true,
      needsChapters: true,
    );
    final fullManga = _toVyseManga(rt.manifest, updated);
    final rawChapters = updated.chapters ?? const <AidokuChapter>[];
    final chapters = <MangaChapter>[];
    for (final c in rawChapters) {
      if (c.locked) continue;
      chapters.add(
        MangaChapter(
          id: _chapterId(parsed.sourceId, parsed.mangaKey, c.key),
          rawName: c.displayName(),
          name: c.title,
          url: c.url ?? c.key,
          number: c.chapterNumber,
        ),
      );
    }
    return (manga: fullManga, chapters: chapters);
  }

  /// Fetches page image URLs for an Aidoku chapter and caches any required headers.
  static Future<List<String>> pages(MangaChapter c) async {
    final parsed = _parseChapterId(c.id);
    if (parsed == null) {
      throw StateError('Invalid Aidoku chapter id: ${c.id}');
    }
    final rt = await runtimeFor(parsed.sourceId);
    final rawPages = await rt.getPageList(
      AidokuManga(key: parsed.mangaKey, title: ''),
      AidokuChapter(key: parsed.chapterKey, url: c.url),
    );
    final urls = <String>[];
    for (final p in rawPages) {
      final url = p.url;
      if (url == null || url.isEmpty) continue;
      if (p.context != null || rt.manifest.baseUrl != null) {
        final headers = await rt.getImageHeaders(url, context: p.context);
        if (headers.isNotEmpty) {
          _imageHeaders[url] = headers;
        }
      }
      urls.add(url);
    }
    return urls;
  }

  @visibleForTesting
  static void debugReset() {
    _loaded = false;
    _loading = null;
    _runtimes.clear();
    _seriesCache.clear();
    _imageHeaders.clear();
    repos.value = const [];
    installed.value = const [];
  }
}
