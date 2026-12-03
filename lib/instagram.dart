import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'translator.dart';

/// يُرمى عندما يحتاج رابط إنستجرام إلى تسجيل دخول (أو انتهت الجلسة).
class LoginRequiredException extends TranslateException {
  LoginRequiredException([String? msg]) : super(msg ?? 'هذا المنشور يحتاج تسجيل الدخول في إنستجرام.');
}

/// الكوكيز تُحفظ داخل WebView الخاص بالتطبيق فقط، ونقرأها من الكود الأصلي عند الحاجة.
class InstagramAuth {
  static const _ch = MethodChannel('audio_extractor');

  static Future<String> cookies() async {
    try {
      return await _ch.invokeMethod<String>('ig_cookies') ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<bool> isLoggedIn() async => (await cookies()).contains('sessionid=');

  static Future<void> logout() async {
    try {
      await _ch.invokeMethod('ig_logout');
    } catch (_) {}
  }

  static String? cookie(String all, String name) {
    for (final part in all.split(';')) {
      final i = part.indexOf('=');
      if (i > 0 && part.substring(0, i).trim() == name) return part.substring(i + 1).trim();
    }
    return null;
  }
}

class InstagramLoginPage extends StatefulWidget {
  const InstagramLoginPage({super.key});
  @override
  State<InstagramLoginPage> createState() => _InstagramLoginPageState();
}

class _InstagramLoginPageState extends State<InstagramLoginPage> {
  late final WebViewController _c;
  Timer? _timer;
  bool _loading = true, _done = false;

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent('Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36')
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          if (mounted) setState(() => _loading = true);
        },
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
          _check();
        },
      ))
      ..loadRequest(Uri.parse('https://www.instagram.com/accounts/login/'));
    // صفحات إنستجرام تتنقل دون إعادة تحميل، فنفحص الجلسة دوريًا أيضًا
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _check());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<bool> _check({bool manual = false}) async {
    if (_done) return true;
    final ok = await InstagramAuth.isLoggedIn();
    if (ok && !_done && mounted) {
      _done = true;
      Navigator.of(context).pop(true);
      return true;
    }
    if (manual && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('لم يكتمل تسجيل الدخول بعد.')));
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('تسجيل الدخول إلى إنستجرام', style: TextStyle(fontSize: 16)),
        actions: [TextButton(onPressed: () => _check(manual: true), child: const Text('تم'))],
        bottom: _loading
            ? const PreferredSize(preferredSize: Size.fromHeight(3), child: LinearProgressIndicator(minHeight: 3))
            : null,
      ),
      body: SafeArea(child: WebViewWidget(controller: _c)),
    );
  }
}
