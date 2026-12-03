import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// متصفح داخل التطبيق: تفتح أي موقع، وعند وصولك للصفحة التي فيها الفيديو
/// تضغط "استخدم هذا الرابط" فيرجع رابط الصفحة الحالية إلى الشاشة الرئيسية.
class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, this.initial});
  final String? initial;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  late final WebViewController _c;
  final _urlCtrl = TextEditingController();
  final _focus = FocusNode();
  int _progress = 0;
  bool _canBack = false, _canFwd = false;
  String _cur = '';

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent('Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36')
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (r) {
          final s = Uri.tryParse(r.url)?.scheme ?? '';
          const ok = ['http', 'https', 'about', 'data', 'blob'];
          return ok.contains(s) ? NavigationDecision.navigate : NavigationDecision.prevent;
        },
        onPageStarted: _sync,
        onPageFinished: _sync,
        onUrlChange: (c) => _sync(c.url),
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      ))
      ..loadRequest(_toUri(widget.initial ?? ''));
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Uri _toUri(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return Uri.parse('https://www.google.com');
    try {
      if (t.contains(' ') || (!t.contains('.') && !t.contains('://'))) {
        return Uri.https('www.google.com', '/search', {'q': t});
      }
      return Uri.parse(t.contains('://') ? t : 'https://$t');
    } catch (_) {
      return Uri.https('www.google.com', '/search', {'q': t});
    }
  }

  Future<void> _sync(String? u) async {
    if (!mounted) return;
    if (u != null && u.isNotEmpty) {
      _cur = u;
      if (!_focus.hasFocus) _urlCtrl.text = u;
    }
    final b = await _c.canGoBack();
    final f = await _c.canGoForward();
    if (mounted) setState(() {
      _canBack = b;
      _canFwd = f;
    });
  }

  void _go(String v) {
    _focus.unfocus();
    _c.loadRequest(_toUri(v));
  }

  Future<void> _use() async {
    final u = (await _c.currentUrl()) ?? _cur;
    if (!mounted) return;
    if (!u.startsWith('http')) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('افتح صفحة فيها الفيديو أولًا.')));
      return;
    }
    Navigator.of(context).pop(u);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (await _c.canGoBack()) {
          await _c.goBack();
        } else if (mounted) {
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          leading: IconButton(
            tooltip: 'إغلاق',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: TextField(
            controller: _urlCtrl,
            focusNode: _focus,
            keyboardType: TextInputType.url,
            textDirection: TextDirection.ltr,
            textInputAction: TextInputAction.go,
            onSubmitted: _go,
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              hintText: 'اكتب رابطًا أو كلمة للبحث',
              isDense: true,
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.08),
              contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
            ),
          ),
          actions: [
            IconButton(
              tooltip: 'تحديث',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: () => _c.reload(),
            ),
          ],
          bottom: _progress < 100
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(3),
                  child: LinearProgressIndicator(minHeight: 3, value: _progress / 100),
                )
              : null,
        ),
        body: WebViewWidget(controller: _c),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 12, 8),
            child: Row(children: [
              IconButton(
                tooltip: 'رجوع',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: _canBack ? () => _c.goBack() : null,
              ),
              IconButton(
                tooltip: 'للأمام',
                icon: const Icon(Icons.arrow_forward_rounded),
                onPressed: _canFwd ? () => _c.goForward() : null,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _use,
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('استخدم هذا الرابط للتحميل'),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
