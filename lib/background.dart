import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

/// يدير إشعار التقدم والخدمة الأمامية (تبقي التطبيق شغّالًا في الخلفية).
/// عدة مهام قد تعمل معًا؛ الإشعار يعرض آخر مهمة تحدّثت، وتتوقف الخدمة عند انتهاء الكل.
class Bg {
  static const _ch = MethodChannel('audio_extractor');
  static final Map<String, ({String title, String text, int pct, bool cancel})> _tasks = {};
  static String? _last;
  static String _sent = '';
  static DateTime _sentAt = DateTime(2000);

  static Future<void> update(String id, String title, String text, {int? pct, bool cancelable = false}) async {
    _tasks[id] = (title: title, text: text, pct: pct ?? -1, cancel: cancelable);
    _last = id;
    await _push();
  }

  static Future<void> end(String id) async {
    if (_tasks.remove(id) == null) return;
    if (_tasks.isEmpty) {
      _last = null;
      _sent = '';
      try {
        await _ch.invokeMethod('bg_stop');
      } catch (_) {}
    } else {
      _last = _tasks.keys.last;
      await _push(force: true);
    }
  }

  /// إشعار اكتمال (يظهر فقط إن كان التطبيق في الخلفية، أو دائمًا مع force).
  static Future<void> done(String title, String text, {bool force = false}) async {
    final s = WidgetsBinding.instance.lifecycleState;
    if (!force && (s == null || s == AppLifecycleState.resumed)) return;
    try {
      await _ch.invokeMethod('bg_done', {'title': title, 'text': text});
    } catch (_) {}
  }

  static Future<void> _push({bool force = false}) async {
    final t = _tasks[_last];
    if (t == null) return;
    final key = '${t.title}|${t.text}|${t.pct}|${t.cancel}';
    if (!force) {
      if (key == _sent) return;
      final now = DateTime.now();
      if (now.difference(_sentAt).inMilliseconds < 700) return;
    }
    _sent = key;
    _sentAt = DateTime.now();
    try {
      await _ch.invokeMethod('bg_update', {'title': t.title, 'text': t.text, 'pct': t.pct, 'cancel': t.cancel});
    } catch (_) {}
  }
}
