import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background.dart';
import 'translator.dart';

enum QStatus { waiting, running, done, error }

class QItem {
  QItem({
    required this.id,
    required this.path,
    required this.name,
    required this.langCode,
    this.status = QStatus.waiting,
    this.done = 0,
    this.total = 0,
    this.cues = 0,
    this.error,
  });

  final String id, path, name, langCode;
  QStatus status;
  int done, total, cues;
  String? error;

  double? get progress => total > 0 ? (done / total).clamp(0.0, 1.0) : null;

  Map<String, dynamic> toJson() => {
        'id': id,
        'path': path,
        'name': name,
        'lang': langCode,
        'status': status.name,
        'done': done,
        'total': total,
        'cues': cues,
        'error': error,
      };

  factory QItem.fromJson(Map<String, dynamic> j) => QItem(
        id: j['id'] as String,
        path: j['path'] as String,
        name: j['name'] as String,
        langCode: j['lang'] as String,
        status: QStatus.values.firstWhere((s) => s.name == j['status'], orElse: () => QStatus.waiting),
        done: (j['done'] as num?)?.toInt() ?? 0,
        total: (j['total'] as num?)?.toInt() ?? 0,
        cues: (j['cues'] as num?)?.toInt() ?? 0,
        error: j['error'] as String?,
      );
}

/// طابور ترجمة: يترجم الفيديوهات واحدًا بعد الآخر ما دام التطبيق مفتوحًا.
/// التقدم يُحفظ مقطعًا مقطعًا، فإن توقف الطابور يكمل من حيث وقف.
class QueueManager extends ChangeNotifier {
  QueueManager._();
  static final QueueManager I = QueueManager._();

  final List<QItem> items = [];
  bool _running = false, _stop = false, _loaded = false;
  String? pauseReason;
  SharedPreferences? _p;
  int _seq = 0;

  bool get isRunning => _running;
  bool get stopping => _running && _stop;
  int get waitingCount => items.where((i) => i.status == QStatus.waiting).length;
  int get doneCount => items.where((i) => i.status == QStatus.done).length;
  int get errorCount => items.where((i) => i.status == QStatus.error).length;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    _p = await SharedPreferences.getInstance();
    for (final s in _p!.getStringList('queue') ?? const <String>[]) {
      try {
        final it = QItem.fromJson(jsonDecode(s) as Map<String, dynamic>);
        // ما كان "جارٍ" عند إغلاق التطبيق يعود للانتظار (ويكمل من آخر مقطع محفوظ)
        if (it.status == QStatus.running) it.status = QStatus.waiting;
        items.add(it);
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> _save() async {
    _p ??= await SharedPreferences.getInstance();
    await _p!.setStringList('queue', items.map((i) => jsonEncode(i.toJson())).toList());
  }

  QItem? byPath(String path) {
    for (final i in items) {
      if (i.path == path) return i;
    }
    return null;
  }

  /// هل هذا الفيديو منتظر أو قيد الترجمة في الطابور؟
  bool isActivePath(String path) =>
      items.any((i) => i.path == path && (i.status == QStatus.waiting || i.status == QStatus.running));

  /// مسارات الفيديوهات التي ما زال الطابور يحتاجها (لا يجوز حذفها لتفريغ المساحة).
  Set<String> get protectedPaths => {
        for (final i in items)
          if (i.status == QStatus.waiting || i.status == QStatus.running) i.path,
      };

  /// يضيف فيديوهات للطابور ويشغّله. يرجع عدد ما أُضيف فعلًا (يتجاهل المكرر).
  Future<int> add(List<({String path, String name})> files, Lang lang) async {
    await load();
    var added = 0;
    for (final f in files) {
      if (items.any((i) => i.path == f.path && i.langCode == lang.code && (i.status == QStatus.waiting || i.status == QStatus.running))) {
        continue;
      }
      items.removeWhere((i) => i.path == f.path && i.langCode == lang.code);
      items.add(QItem(
        id: '${DateTime.now().microsecondsSinceEpoch}_${_seq++}',
        path: f.path,
        name: f.name,
        langCode: lang.code,
      ));
      added++;
    }
    await _save();
    notifyListeners();
    if (added > 0) start();
    return added;
  }

  void start() {
    if (_running) {
      // إن كان في طور الإيقاف نلغي الإيقاف ليكمل
      if (_stop) {
        _stop = false;
        pauseReason = null;
        notifyListeners();
      }
      return;
    }
    _loop();
  }

  void stop() {
    if (!_running) return;
    _stop = true;
    notifyListeners();
  }

  void remove(QItem it) {
    items.remove(it);
    _save();
    notifyListeners();
  }

  void retry(QItem it) {
    if (it.status == QStatus.running) return;
    it.status = QStatus.waiting;
    it.error = null;
    _save();
    notifyListeners();
    start();
  }

  void clearFinished() {
    items.removeWhere((i) => i.status == QStatus.done || i.status == QStatus.error);
    _save();
    notifyListeners();
  }

  bool _fatal(String m) => m.contains('مفتاح') || m.contains('حدّ الاستخدام') || m.contains('لا يوجد اتصال');

  Future<void> _loop() async {
    _running = true;
    _stop = false;
    pauseReason = null;
    Bg.update('queue', 'ترجمة الطابور', 'جارٍ التحضير…'); // يبقي الخدمة الأمامية شغّالة دون انقطاع
    notifyListeners();
    try {
      while (!_stop) {
        QItem? next;
        for (final x in items) {
          if (x.status == QStatus.waiting) {
            next = x;
            break;
          }
        }
        if (next == null) break;
        final cur = next;
        cur.status = QStatus.running;
        cur.error = null;
        await _save();
        notifyListeners();

        final tr = Translator(kDefaultApiKey.trim());
        Bg.update('queue', 'ترجمة الطابور', '${cur.name} • المتبقي بعده: $waitingCount');
        try {
          if (!await File(cur.path).exists()) {
            throw TranslateException('ملف الفيديو لم يعد موجودًا (ربما حُذفت نسخته المؤقتة).');
          }
          final lang = kLangs.firstWhere((l) => l.code == cur.langCode, orElse: () => kLangs.first);
          await tr.run(
            path: cur.path,
            lang: lang,
            name: cur.name,
            cancelled: () => _stop || !items.contains(cur),
            onProgress: (cues, done, total) {
              cur.done = done;
              cur.total = total;
              cur.cues = cues.length;
              Bg.update('queue', 'ترجمة الطابور • المتبقي بعده: $waitingCount', '${cur.name} • $done/$total',
                  pct: total > 0 ? (done * 100 / total).round() : null);
              notifyListeners();
            },
          );
          if (!items.contains(cur)) {
            // حُذف من الطابور أثناء الترجمة
          } else if (_stop) {
            cur.status = QStatus.waiting;
          } else {
            cur.status = QStatus.done;
            if (cur.total > 0) cur.done = cur.total;
          }
        } on TranslateException catch (e) {
          if (_fatal(e.message)) {
            // مشكلة عامة (حدّ الاستخدام/المفتاح/الشبكة): نوقف الطابور ويبقى الفيديو منتظرًا
            cur.status = QStatus.waiting;
            cur.error = e.message;
            pauseReason = e.message;
            _stop = true;
          } else {
            cur.status = QStatus.error;
            cur.error = e.message;
          }
        } catch (e) {
          cur.status = QStatus.error;
          cur.error = 'خطأ غير متوقع: $e';
        } finally {
          tr.close();
        }
        await _save();
        notifyListeners();
      }
    } finally {
      _running = false;
      _stop = false;
      await Bg.end('queue');
      if (doneCount > 0 && waitingCount == 0) {
        Bg.done('اكتملت الترجمة', 'تمت ترجمة $doneCount فيديو${errorCount > 0 ? ' • فشل $errorCount' : ''}');
      }
      notifyListeners();
    }
  }
}

/// يفتح منتقي الملفات لاختيار عدة فيديوهات ويضيفها للطابور. يرجع عدد ما أُضيف.
Future<int> pickVideosToQueue(Lang lang) async {
  final r = await FilePicker.platform.pickFiles(type: FileType.any, allowMultiple: true);
  if (r == null) return 0;
  final list = <({String path, String name})>[
    for (final f in r.files)
      if (f.path != null) (path: f.path!, name: f.name),
  ];
  if (list.isEmpty) return 0;
  return QueueManager.I.add(list, lang);
}
