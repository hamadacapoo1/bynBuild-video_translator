import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

/// ⚠️ غيّر هذا السطر إلى مستودعك على GitHub بالشكل: اسم-الحساب/اسم-المستودع
/// مثال: 'ahmed123/video_translator'
const kGithubRepo = 'hamadacapoo1/bynBuild-video_translator';

class UpdateInfo {
  UpdateInfo({required this.version, required this.notes, required this.url});
  final String version; // مثل 1.0.3
  final String notes;
  final String url; // رابط التحميل المباشر لملف الـ APK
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

    // رابط التحميل المباشر لملف الـ APK نفسه (وليس صفحة الإصدار)
    String? url;
    final assets = j['assets'];
    if (assets is List) {
      for (final a in assets) {
        if (a is Map && a['name'].toString().toLowerCase().endsWith('.apk')) {
          url = a['browser_download_url'].toString();
          break;
        }
      }
    }
    if (url == null || url.isEmpty) {
      throw 'الإصدار ${tag.replaceFirst(RegExp(r'^[vV]'), '')} منشور، لكن ملف التطبيق ما اتجهزش لسه '
          '(البناء شغال على GitHub). جرّب بعد دقايق.';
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
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: i.url));
              messenger.showSnackBar(const SnackBar(content: Text('تم نسخ رابط التحميل المباشر')));
            },
            child: const Text('نسخ الرابط'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('اخش حمّله')),
        ],
      ),
    );
    if (go == true && context.mounted) {
      await _downloadAndInstall(context, i);
    }
  }

  static const _ch = MethodChannel('audio_extractor');

  /// يحمّل الـ APK داخل التطبيق مع شريط تقدّم، ثم يفتح شاشة التثبيت.
  static Future<void> _downloadAndInstall(BuildContext context, UpdateInfo i) async {
    final messenger = ScaffoldMessenger.of(context);
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/update_${i.version}.apk');

    // إن كان الملف محمّلًا بالكامل من محاولة سابقة نستخدمه مباشرة
    final cached = await file.exists() && await file.length() > 1024 * 1024;
    if (!cached) {
      final progress = ValueNotifier<double?>(null);
      var cancelled = false;
      if (!context.mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: AlertDialog(
            title: const Text('جارٍ تحميل التحديث'),
            content: ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, p, __) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(value: p, minHeight: 6),
                  const SizedBox(height: 10),
                  Text(p == null ? '…' : '${(p * 100).round()}%'),
                ],
              ),
            ),
            actions: [TextButton(onPressed: () => cancelled = true, child: const Text('إلغاء'))],
          ),
        ),
      );

      final part = File('${file.path}.part');
      String? error;
      final client = http.Client();
      try {
        final req = http.Request('GET', Uri.parse(i.url))..headers['User-Agent'] = 'video_translator';
        final resp = await client.send(req).timeout(const Duration(seconds: 30));
        if (resp.statusCode != 200) {
          error = 'تعذّر تحميل التحديث (رمز ${resp.statusCode}).';
        } else {
          final total = resp.contentLength;
          final sink = part.openWrite();
          var got = 0;
          try {
            await for (final c in resp.stream.timeout(const Duration(seconds: 30))) {
              if (cancelled) break;
              sink.add(c);
              got += c.length;
              progress.value = (total != null && total > 0) ? got / total : null;
            }
          } finally {
            await sink.close();
          }
          if (cancelled) {
            error = '';
          } else if (total != null && total > 0 && got != total) {
            error = 'التحميل ما اكتملش. جرّب تاني.';
          } else {
            await part.rename(file.path);
          }
        }
      } on SocketException {
        error = 'لا يوجد اتصال بالإنترنت.';
      } on http.ClientException {
        error = 'لا يوجد اتصال بالإنترنت.';
      } on TimeoutException {
        error = 'توقّف التحميل. تأكد من الاتصال وجرّب تاني.';
      } catch (e) {
        error = 'تعذّر تحميل التحديث.';
      } finally {
        client.close();
      }
      if (error != null) {
        try {
          if (await part.exists()) await part.delete();
        } catch (_) {}
      }
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop(); // إغلاق نافذة التقدّم
      if (error != null) {
        if (error.isNotEmpty) messenger.showSnackBar(SnackBar(content: Text(error)));
        return;
      }
    }

    try {
      final r = await _ch.invokeMethod<String>('install_apk', {'path': file.path});
      if (r == 'need_permission') {
        messenger.showSnackBar(const SnackBar(
          duration: Duration(seconds: 8),
          content: Text('فعّل \"السماح من هذا المصدر\" لهذا التطبيق، ثم ارجع واضغط زرار التحديث تاني '
              '(التحميل محفوظ ومش هيتعاد).'),
        ));
      }
    } on PlatformException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('تعذّر فتح شاشة التثبيت: ${e.message ?? e.code}')));
    }
  }
}
