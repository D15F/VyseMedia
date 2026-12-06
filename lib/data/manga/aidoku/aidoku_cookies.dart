import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Saved session cookies and User-Agent for a domain (e.g. after completing a
/// Cloudflare browser check in the native WebView).
@immutable
class AidokuDomainSession {
  final String cookies;
  final String? userAgent;

  const AidokuDomainSession({
    required this.cookies,
    this.userAgent,
  });

  Map<String, dynamic> toJson() => {
        'cookies': cookies,
        if (userAgent != null && userAgent!.isNotEmpty) 'ua': userAgent,
      };

  factory AidokuDomainSession.fromJson(Map<String, dynamic> j) =>
      AidokuDomainSession(
        cookies: (j['cookies'] ?? '').toString(),
        userAgent: j['ua']?.toString(),
      );
}

/// Manages per-domain cookies and User-Agents for Aidoku extensions and
/// bridges to the native iOS (`WKWebView`) / Android (`WebView`) verification
/// sheet via the `vyse/webview` MethodChannel.
abstract final class AidokuCookies {
  static const _channel = MethodChannel('vyse/webview');
  static const _prefsKey = 'aidoku.cookies.v1';

  static final Map<String, AidokuDomainSession> _sessions = {};
  static bool _loaded = false;

  /// True on platforms that ship a built-in native WebView handler (iOS & Android).
  static bool get supportsNativeWebView =>
      !kIsWeb && (Platform.isIOS || Platform.isAndroid);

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
    if (exact != null && exact.cookies.isNotEmpty) return exact;
    for (final e in _sessions.entries) {
      if (host.endsWith('.${e.key}') && e.value.cookies.isNotEmpty) {
        return e.value;
      }
    }
    return null;
  }

  /// Saves cookies (and optional User-Agent) for the domain of [url].
  static Future<void> saveForUrl(
    String url, {
    required String cookies,
    String? userAgent,
  }) async {
    await load();
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return;
    final key = _hostKey(uri);
    final trimmed = cookies.trim();
    if (trimmed.isEmpty) {
      _sessions.remove(key);
    } else {
      final prev = _sessions[key];
      _sessions[key] = AidokuDomainSession(
        cookies: _mergeCookieStrings(prev?.cookies ?? '', trimmed),
        userAgent: (userAgent != null && userAgent.trim().isNotEmpty)
            ? userAgent.trim()
            : prev?.userAgent,
      );
    }
    await _save();
  }

  /// Clears saved cookies for the domain of [url].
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
    // Split on comma only when followed by `name=value` (avoiding Expires dates).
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

  /// Opens the native in-app WebView on iOS/Android so the user can complete a
  /// Cloudflare check or site login, then saves and returns the captured session.
  ///
  /// Returns `null` if cancelled or unsupported on the current platform.
  static Future<AidokuDomainSession?> openNativeWebView(String url) async {
    if (!supportsNativeWebView) return null;
    await load();
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'openAndCapture',
        {'url': url},
      );
      if (res == null) return null;
      final cookies = (res['cookies'] ?? '').toString().trim();
      final ua = res['userAgent']?.toString().trim();
      if (cookies.isEmpty && (ua == null || ua.isEmpty)) return null;
      final finalUrl = (res['url'] ?? url).toString();
      await saveForUrl(finalUrl, cookies: cookies, userAgent: ua);
      // Also store under the original URL's host if redirected.
      await saveForUrl(url, cookies: cookies, userAgent: ua);
      return AidokuDomainSession(cookies: cookies, userAgent: ua);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
