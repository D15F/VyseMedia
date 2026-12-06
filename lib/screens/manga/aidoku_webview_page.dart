import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../core/layout.dart';
import '../../core/theme.dart';
import '../../data/manga/aidoku/aidoku_cookies.dart';
import '../../widgets/common.dart';

/// Opens an interactive in-app WebView (Edge WebView2 on Windows, WKWebView on
/// iOS/macOS, WebView on Android) so the user can complete a Cloudflare browser
/// check or site login, then captures the resulting cookies and marks the
/// domain as WebView-backed.
Future<bool> openAidokuWebView(BuildContext context, String url) async {
  final phone = Layout.isPhone(context);
  if (phone) {
    final res = await Navigator.of(context, rootNavigator: true).push<bool>(
      MaterialPageRoute<bool>(
        fullscreenDialog: true,
        builder: (_) => _AidokuWebViewScreen(url: url, asDialog: false),
      ),
    );
    return res == true;
  }
  final res = await showDialog<bool>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: false,
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      return Dialog(
        backgroundColor: VyseColors.surface,
        insetPadding: const EdgeInsets.all(24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: VyseColors.stroke),
        ),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: (size.width * 0.86).clamp(520.0, 1080.0),
          height: (size.height * 0.86).clamp(420.0, 820.0),
          child: _AidokuWebViewScreen(url: url, asDialog: true),
        ),
      );
    },
  );
  return res == true;
}

class _AidokuWebViewScreen extends StatefulWidget {
  const _AidokuWebViewScreen({required this.url, required this.asDialog});
  final String url;
  final bool asDialog;

  @override
  State<_AidokuWebViewScreen> createState() => _AidokuWebViewScreenState();
}

class _AidokuWebViewScreenState extends State<_AidokuWebViewScreen> {
  WebViewEnvironment? _env;
  bool _envReady = false;
  InAppWebViewController? _controller;
  String _currentUrl = '';
  bool _saving = false;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    _currentUrl = widget.url;
    _initEnv();
  }

  Future<void> _initEnv() async {
    final env = await AidokuCookies.webViewEnvironment();
    if (!mounted) return;
    setState(() {
      _env = env;
      _envReady = true;
    });
  }

  Future<void> _captureAndClose() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final ctrl = _controller;
      final current = (await ctrl?.getUrl())?.toString() ?? _currentUrl;
      final ua = (await ctrl?.evaluateJavascript(
        source: 'navigator.userAgent || ""',
      ))
          ?.toString();
      var cookieStr = '';
      try {
        final cm = CookieManager.instance(webViewEnvironment: _env);
        final list = await cm.getCookies(url: WebUri(current));
        cookieStr = [for (final c in list) '${c.name}=${c.value}'].join('; ');
      } catch (_) {}
      await AidokuCookies.saveForUrl(
        current,
        cookies: cookieStr,
        userAgent: ua,
        useWebView: true,
      );
      await AidokuCookies.saveForUrl(
        widget.url,
        cookies: cookieStr,
        userAgent: ua,
        useWebView: true,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) Navigator.of(context).pop(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(_currentUrl)?.host ??
        Uri.tryParse(widget.url)?.host ??
        'Verify';

    final body = Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: VyseColors.surface,
            border: Border(bottom: BorderSide(color: VyseColors.stroke)),
          ),
          child: Row(
            children: [
              PillButton(
                label: 'Cancel',
                icon: Icons.close_rounded,
                onTap: _saving ? null : () => Navigator.of(context).pop(false),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: VyseColors.text,
                      ),
                    ),
                    Text(
                      'Complete verification, then tap Done',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: VyseColors.textDim,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PillButton(
                label: 'Reload',
                icon: Icons.refresh_rounded,
                onTap: _saving ? null : () => _controller?.reload(),
              ),
              const SizedBox(width: 8),
              PillButton(
                label: _saving ? 'Saving…' : 'Done',
                icon: Icons.check_rounded,
                primary: true,
                onTap: _saving ? null : _captureAndClose,
              ),
            ],
          ),
        ),
        if (_progress > 0 && _progress < 1.0)
          LinearProgressIndicator(
            value: _progress,
            minHeight: 2,
            color: VyseColors.accent,
            backgroundColor: VyseColors.surface,
          ),
        Expanded(
          child: !_envReady
              ? Center(
                  child: CircularProgressIndicator(color: VyseColors.accent),
                )
              : InAppWebView(
                  webViewEnvironment: _env,
                  initialUrlRequest: URLRequest(url: WebUri(widget.url)),
                  initialSettings: InAppWebViewSettings(
                    javaScriptEnabled: true,
                    domStorageEnabled: true,
                    isInspectable: kDebugMode,
                  ),
                  onWebViewCreated: (ctrl) => _controller = ctrl,
                  onLoadStart: (_, url) {
                    if (url != null && mounted) {
                      setState(() => _currentUrl = url.toString());
                    }
                  },
                  onLoadStop: (_, url) {
                    if (url != null && mounted) {
                      setState(() {
                        _currentUrl = url.toString();
                        _progress = 1.0;
                      });
                    }
                  },
                  onProgressChanged: (_, p) {
                    if (mounted) setState(() => _progress = p / 100.0);
                  },
                ),
        ),
      ],
    );

    if (widget.asDialog) {
      return Material(color: VyseColors.bg, child: body);
    }
    return Scaffold(
      backgroundColor: VyseColors.bg,
      body: SafeArea(child: body),
    );
  }
}
