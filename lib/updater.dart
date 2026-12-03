import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

/// ⚠️ غيّر هذا السطر إلى مستودعك على GitHub بالشكل: اسم-الحساب/اسم-المستودع
/// مثال: 'ahmed123/video_translator'
const kGithubRepo = 'hamadacapoo1/bynBuild-video_translator';

class UpdateInfo {
  UpdateInfo({required this.version, required this.notes, required this.url});
  final String version; // مثل 1.0.3
  final String notes;
  final String url; // رابط ملف الـ APK (أو صفحة الإصدار إن لم يوجد APK)
}

class UpdateChecker {
  static List<int> _parts(String v) {
    final clean = v.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;
    return clean.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  }

  static bool _isNewer(String latest, String current) {
    final a = _parts(latest), b = _parts(current);
    for (var i = 0; i < 3; i++) {
      final x = i < a.length ? a[i] : 0;
      final y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }

  static Future<String> currentVersion() async => (await PackageInfo.fromPlatform()).version;

  /// يرجع null إذا كان التطبيق على آخر إصدار، ويرمي رسالة نصية عند الفشل.
  static Future<UpdateInfo?> check() async {
    if (kGithubRepo.startsWith('OWNER')) {
      throw 'لم يتم تحديد مستودع GitHub في الكود (ملف updater.dart).';
    }
    final current = await currentVersion();
    http.Response r;
    try {
      r = await http.get(
        Uri.parse('https://api.github.com/repos/$kGithubRepo/releases/latest'),
        headers: {'Accept': 'application/vnd.github+json', 'User-Agent': 'video_translator'},
      ).timeout(const Duration(seconds: 15));
    } on SocketException {
      throw 'لا يوجد اتصال بالإنترنت.';
    } on http.ClientException {
      throw 'لا يوجد اتصال بالإنترنت.';
    } on TimeoutException {
      throw 'انتهت مهلة الاتصال بـ GitHub.';
    }
    if (r.statusCode == 404) throw 'لا يوجد أي إصدار منشور على GitHub بعد.';
    if (r.statusCode == 403) throw 'GitHub رفض الطلب مؤقتًا (كثرة المحاولات). جرّب بعد قليل.';
    if (r.statusCode != 200) throw 'تعذّر التحقق (رمز ${r.statusCode}).';

    final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    final tag = (j['tag_name'] ?? '').toString();
    if (tag.isEmpty || !_isNewer(tag, current)) return null;

    var url = (j['html_url'] ?? '').toString();
    final assets = j['assets'];
    if (assets is List) {
      for (final a in assets) {
        if (a is Map && a['name'].toString().toLowerCase().endsWith('.apk')) {
          url = a['browser_download_url'].toString();
          break;
        }
      }
    }
    return UpdateInfo(
      version: tag.replaceFirst(RegExp(r'^[vV]'), ''),
      notes: (j['body'] ?? '').toString().trim(),
      url: url,
    );
  }

  /// الزر: يتحقق ثم يعرض النتيجة.
  static Future<void> checkAndShow(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    UpdateInfo? info;
    String? error;
    String current = '';
    try {
      current = await currentVersion();
      info = await check();
    } catch (e) {
      error = e.toString();
    }
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // إغلاق دائرة الانتظار

    if (error != null) {
      messenger.showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    if (info == null) {
      messenger.showSnackBar(SnackBar(content: Text('أنت على آخر إصدار ($current) ✓')));
      return;
    }
    final i = info;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('يوجد تحديث جديد'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('الإصدار الجديد: ${i.version}', style: const TextStyle(fontWeight: FontWeight.bold)),
              Text('إصدارك الحالي: $current'),
              if (i.notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text('ما الجديد:', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(i.notes, style: const TextStyle(fontSize: 13)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('لاحقًا')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('اخش حمّله')),
        ],
      ),
    );
    if (go == true) {
      final ok = await launchUrl(Uri.parse(i.url), mode: LaunchMode.externalApplication);
      if (!ok) messenger.showSnackBar(const SnackBar(content: Text('تعذّر فتح رابط التحميل.')));
    }
  }
}
