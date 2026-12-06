import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Saved session cookies, User-Agent, and WebView routing flag for a domain
/// (e.g. after completing a Cloudflare browser check in the in-app WebView).
@immutable
class AidokuDomainSession {
  final String cookies;
  final String? userAgent;
  final bool useWebView;

  const AidokuDomainSession({
    required this.cookies,
    this.userAgent,
    this.useWebView = false,
  });

  Map<String, dynamic> toJson() => {
        'cookies': cookies,
        if (userAgent != null && userAgent!.isNotEmpty) 'ua': userAgent,
        if (useWebView) 'wv': true,
      };

  factory AidokuDomainSession.fromJson(Map<String, dynamic> j) =>
      AidokuDomainSession(
        cookies: (j['cookies'] ?? '').toString(),
        userAgent: j['ua']?.toString(),
        useWebView: j['wv'] == true,
      );
}

/// Result of fetching a URL through the background [HeadlessInAppWebView].
class AidokuWebViewResponse {
  final int statusCode;
  final String finalUrl;
  final Uint8List bodyBytes;
  final bool isCloudflare;

  const AidokuWebViewResponse({
    required this.statusCode,
    required this.finalUrl,
    required this.bodyBytes,
    required this.isCloudflare,
  });
}

/// Manages per-domain cookies, User-Agents, the shared Windows WebView2
/// [WebViewEnvironment], and background [HeadlessInAppWebView] fetching so
/// Cloudflare-protected Aidoku extensions use a real browser TLS stack on
/// Windows, iOS, macOS, and Android.
abstract final class AidokuCookies {
  static const _prefsKey = 'aidoku.cookies.v1';

  static final Map<String, AidokuDomainSession> _sessions = {};
  static bool _loaded = false;
  static WebViewEnvironment? _windowsEnv;
  static Future<WebViewEnvironment?>? _windowsEnvFuture;
  static Future<void> _fetchMutex = Future<void>.value();

  /// True on platforms where `flutter_inappwebview` is available.
  static bool get supportsWebView =>
      !kIsWeb &&
      (Platform.isWindows ||
          Platform.isIOS ||
          Platform.isAndroid ||
          Platform.isMacOS);

  /// Returns the shared [WebViewEnvironment] on Windows (so interactive and
  /// headless WebView2 instances share the exact same profile and cookies), or
  /// `null` on iOS/Android/macOS where the default shared store is used.
  static Future<WebViewEnvironment?> webViewEnvironment() {
    if (kIsWeb || !Platform.isWindows) return Future<WebViewEnvironment?>.value(null);
    if (_windowsEnv != null) return Future<WebViewEnvironment?>.value(_windowsEnv);
    return _windowsEnvFuture ??= _createWindowsEnv();
  }

  static Future<WebViewEnvironment?> _createWindowsEnv() async {
    try {
      final avail = await WebViewEnvironment.getAvailableVersion();
      if (avail == null) return null;
      final support = await getApplicationSupportDirectory();
      final dataDir = Directory(
        '${support.path}${Platform.pathSeparator}aidoku_webview2',
      );
      await dataDir.create(recursive: true);
      _windowsEnv = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(userDataFolder: dataDir.path),
      );
      return _windowsEnv;
    } catch (_) {
      return null;
    } finally {
      _windowsEnvFuture = null;
    }
  }

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final e in decoded.entries) {
          if (e.value is Map) {
            _sessions[e.key.toString().toLowerCase()] =
                AidokuDomainSession.fromJson(
              Map<String, dynamic>.from(e.value as Map),
            );
          }
        }
      }
    } catch (_) {}
  }

  static Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({for (final e in _sessions.entries) e.key: e.value.toJson()}),
      );
    } catch (_) {}
  }

  static String _hostKey(Uri uri) {
    final h = uri.host.toLowerCase();
    return h.startsWith('www.') ? h.substring(4) : h;
  }

  /// Looks up a saved session for [uri] (exact host or parent domain match).
  static AidokuDomainSession? forUri(Uri uri) {
    final host = _hostKey(uri);
    if (host.isEmpty) return null;
    final exact = _sessions[host];
    if (exact != null && (exact.cookies.isNotEmpty || exact.useWebView)) {
      return exact;
    }
    for (final e in _sessions.entries) {
      if (host.endsWith('.${e.key}') &&
          (e.value.cookies.isNotEmpty || e.value.useWebView)) {
        return e.value;
      }
    }
    return null;
  }

  /// Saves cookies, optional User-Agent, and whether requests to [url]'s domain
  /// should route through the real WebView engine.
  static Future<void> saveForUrl(
    String url, {
    required String cookies,
    String? userAgent,
    bool? useWebView,
  }) async {
    await load();
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return;
    final key = _hostKey(uri);
    final trimmed = cookies.trim();
    final prev = _sessions[key];
    final nextUseWv = useWebView ?? prev?.useWebView ?? false;
    if (trimmed.isEmpty && !nextUseWv) {
      _sessions.remove(key);
    } else {
      _sessions[key] = AidokuDomainSession(
        cookies: _mergeCookieStrings(prev?.cookies ?? '', trimmed),
        userAgent: (userAgent != null && userAgent.trim().isNotEmpty)
            ? userAgent.trim()
            : prev?.userAgent,
        useWebView: nextUseWv,
      );
    }
    await _save();
  }

  /// Clears saved cookies and WebView routing for the domain of [url].
  static Future<void> clearForUrl(String url) async {
    await load();
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return;
    _sessions.remove(_hostKey(uri));
    await _save();
  }

  /// Merges `Set-Cookie` header values from an HTTP response into the jar.
  static Future<void> captureResponseCookies(
    Uri uri,
    String? setCookieHeader,
  ) async {
    if (setCookieHeader == null || setCookieHeader.isEmpty) return;
    await load();
    final pairs = <String>[];
    final parts = setCookieHeader.split(RegExp(r',(?=\s*[^;,=\s]+=)'));
    for (final part in parts) {
      final first = part.split(';').first.trim();
      if (first.contains('=')) pairs.add(first);
    }
    if (pairs.isEmpty) return;
    await saveForUrl(uri.toString(), cookies: pairs.join('; '));
  }

  static String _mergeCookieStrings(String existing, String incoming) {
    final map = <String, String>{};
    void parseInto(String raw) {
      for (final seg in raw.split(';')) {
        final s = seg.trim();
        final eq = s.indexOf('=');
        if (eq > 0) {
          map[s.substring(0, eq).trim()] = s.substring(eq + 1).trim();
        }
      }
    }

    parseInto(existing);
    parseInto(incoming);
    return [for (final e in map.entries) '${e.key}=${e.value}'].join('; ');
  }

  /// Fetches [url] through a background [HeadlessInAppWebView] sharing the
  /// platform's real browser TLS stack and cookie store.
  static Future<AidokuWebViewResponse?> fetchViaWebView(
    String url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 22),
  }) {
    if (!supportsWebView) return Future<AidokuWebViewResponse?>.value(null);
    final prev = _fetchMutex;
    final gate = Completer<void>();
    _fetchMutex = gate.future;
    return prev
        .then((_) => _doFetchViaWebView(url, headers: headers, timeout: timeout))
        .whenComplete(() {
      if (!gate.isCompleted) gate.complete();
    });
  }

  static Future<AidokuWebViewResponse?> _doFetchViaWebView(
    String url, {
    Map<String, String>? headers,
    required Duration timeout,
  }) async {
    final env = await webViewEnvironment();
    final completer = Completer<AidokuWebViewResponse?>();
    HeadlessInAppWebView? headless;
    Timer? cfWaitTimer;

    void finish(AidokuWebViewResponse? res) {
      cfWaitTimer?.cancel();
      if (!completer.isCompleted) completer.complete(res);
    }

    try {
      headless = HeadlessInAppWebView(
        webViewEnvironment: env,
        initialUrlRequest: URLRequest(
          url: WebUri(url),
          headers: headers,
        ),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          isInspectable: kDebugMode,
        ),
        onLoadStop: (controller, loadedUrl) async {
          if (completer.isCompleted) return;
          try {
            final finalUrl = loadedUrl?.toString() ?? url;
            final ct = (await controller.evaluateJavascript(
              source: 'document.contentType || ""',
            ))
                ?.toString()
                .toLowerCase();
            final title = (await controller.evaluateJavascript(
              source: 'document.title || ""',
            ))
                ?.toString();
            final isJson = ct != null &&
                (ct.contains('application/json') || ct.contains('text/plain'));
            final rawBody = (await controller.evaluateJavascript(
              source: isJson
                  ? '(document.body && document.body.innerText) || ""'
                  : '(document.documentElement && document.documentElement.outerHTML) || ""',
            ))
                ?.toString();
            final body = rawBody ?? '';
            final isCf = _looksLikeCloudflareHtml(title ?? '', body);
            if (isCf) {
              // Give JS-only Cloudflare checks a few seconds to auto-redirect.
              cfWaitTimer?.cancel();
              cfWaitTimer = Timer(const Duration(seconds: 4), () {
                finish(AidokuWebViewResponse(
                  statusCode: 403,
                  finalUrl: finalUrl,
                  bodyBytes: Uint8List.fromList(utf8.encode(body)),
                  isCloudflare: true,
                ));
              });
              return;
            }

            // Refresh cookies & UA in our jar for cover/page images.
            try {
              final ua = (await controller.evaluateJavascript(
                source: 'navigator.userAgent || ""',
              ))
                  ?.toString();
              final cm = CookieManager.instance(webViewEnvironment: env);
              final list = await cm.getCookies(url: WebUri(finalUrl));
              final cookieStr = [
                for (final c in list) '${c.name}=${c.value}',
              ].join('; ');
              if (cookieStr.isNotEmpty || (ua != null && ua.isNotEmpty)) {
                await saveForUrl(
                  finalUrl,
                  cookies: cookieStr,
                  userAgent: ua,
                  useWebView: true,
                );
              }
            } catch (_) {}

            finish(AidokuWebViewResponse(
              statusCode: 200,
              finalUrl: finalUrl,
              bodyBytes: Uint8List.fromList(utf8.encode(body)),
              isCloudflare: false,
            ));
          } catch (_) {
            finish(null);
          }
        },
        onReceivedError: (controller, request, error) {
          if (request.isForMainFrame == true) {
            finish(null);
          }
        },
      );

      await headless.run();
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      cfWaitTimer?.cancel();
      try {
        await headless?.dispose();
      } catch (_) {}
    }
  }

  static bool _looksLikeCloudflareHtml(String title, String body) {
    final t = title.toLowerCase();
    if (t.contains('just a moment') ||
        t.contains('attention required') ||
        t.contains('checking your browser')) {
      return true;
    }
    final head = body.length > 4096 ? body.substring(0, 4096) : body;
    return head.contains('challenges.cloudflare.com') ||
        head.contains('_cf_chl_opt') ||
        head.contains('cf-browser-verification');
  }
}
