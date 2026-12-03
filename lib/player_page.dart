import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'background.dart';
import 'queue_manager.dart';
import 'subtitles.dart';
import 'translator.dart';

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.path,
    required this.name,
    required this.lang,
    required this.apiKey,
  });
  final String path, name, apiKey;
  final Lang lang;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player = Player();
  late final VideoController _video = VideoController(_player);
  late final Translator _tr = Translator(widget.apiKey);

  List<Cue> _cues = [];
  int _done = 0, _total = 0;
  static const _bc = MethodChannel('video_burner');
  bool _exporting = false;
  Color _textColor = Colors.white;
  Color _bgColor = Colors.black;
  double _bgOpacity = 0.6;
  static const _textColors = [
    Colors.white, Color(0xFFFFEB3B), Color(0xFF4DD0E1), Color(0xFF69F0AE),
    Color(0xFFFFA726), Color(0xFFFF5252), Colors.black,
  ];
  static const _bgColors = [
    Colors.black, Color(0xFF263238), Color(0xFF0D47A1), Color(0xFFB71C1C),
    Color(0xFF1B5E20), Colors.white,
  ];
  int _exportPct = 0;
  bool _busy = false, _started = false, _finished = false, _showSubs = true, _disposed = false;
  String? _error;
  double _fontSize = 24;

  // مزامنة الترجمة (ثوانٍ): موجب = تأخير الترجمة، سالب = تقديمها. تُحفظ لكل فيديو.
  double _offset = 0;
  String? _videoId;
  Timer? _applyTimer;
  bool _imported = false, _importing = false;
  late bool _rtl = widget.lang.rtl;
  int _qSeen = -1;

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.path));
    _loadStyle();
    _autoLoad();
    QueueManager.I.addListener(_onQueue);
    _bc.setMethodCallHandler((call) async {
      if (call.method == 'progress' && mounted) {
        setState(() => _exportPct = (call.arguments as num).toInt());
        Bg.update('burn', 'جارٍ حفظ الفيديو بالترجمة', widget.name, pct: _exportPct, cancelable: true);
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _applyTimer?.cancel();
    QueueManager.I.removeListener(_onQueue);
    if (_exporting) {
      // الحفظ بالترجمة المحروقة يكمل في الخلفية؛ نُبقي استقبال التقدم لتحديث الإشعار فقط
      final n = widget.name;
      _bc.setMethodCallHandler((call) async {
        if (call.method == 'progress') {
          Bg.update('burn', 'جارٍ حفظ الفيديو بالترجمة', n, pct: (call.arguments as num).toInt(), cancelable: true);
        }
      });
    } else {
      _bc.setMethodCallHandler(null);
    }
    // لو الترجمة شغّالة نترك الاتصال مفتوحًا لحين تسليمها للطابور (يُغلق في نهاية _start)
    if (!_busy) _tr.close();
    _player.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (QueueManager.I.isActivePath(widget.path)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('هذا الفيديو في طابور الترجمة؛ ستظهر ترجمته هنا تباعًا أثناء عمل الطابور.')));
      return;
    }
    setState(() {
      _busy = true;
      _started = true;
      _error = null;
    });
    Bg.update('player', 'جارٍ ترجمة الفيديو', widget.name);
    try {
      await _tr.run(
        path: widget.path,
        lang: widget.lang,
        name: widget.name,
        cancelled: () => _disposed,
        onProgress: (cues, done, total) {
          Bg.update('player', 'جارٍ ترجمة الفيديو', '${widget.name} • $done/$total',
              pct: total > 0 ? (done * 100 / total).round() : null);
          if (_disposed) return;
          setState(() {
            _cues = cues;
            _done = done;
            _total = total;
          });
          _applySubs();
        },
      );
      if (_disposed) {
        // خرج المستخدم من الشاشة أثناء الترجمة: نكمل في الخلفية عبر الطابور (يستأنف من آخر مقطع محفوظ)
        await QueueManager.I.add([(path: widget.path, name: widget.name)], widget.lang);
      } else {
        Bg.done('اكتملت الترجمة', widget.name);
        setState(() {
          _busy = false;
          _finished = true;
        });
      }
    } on TranslateException catch (e) {
      if (!_disposed) {
        setState(() {
          _busy = false;
          _error = e.message;
        });
      }
    } catch (e) {
      if (!_disposed) {
        setState(() {
          _busy = false;
          _error = 'حدث خطأ غير متوقع: $e';
        });
      }
    } finally {
      if (_disposed) _tr.close();
      Bg.end('player');
    }
  }

  Future<void> _applySubs() async {
    if (_disposed || _cues.isEmpty) return;
    final shifted = shiftCues(_cues, _offset);
    if (!_showSubs || shifted.isEmpty) {
      await _player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    await _player.setSubtitleTrack(SubtitleTrack.data(
      buildSrt(shifted, _rtl),
      title: widget.lang.native,
      language: widget.lang.code,
    ));
  }

  /// يحمّل الترجمة المحفوظة (مستوردة أو مترجمة) وإزاحة التوقيت المحفوظة لهذا الفيديو.
  Future<void> _autoLoad() async {
    try {
      final id = await TrCache.idOf(widget.path);
      final prefs = await SharedPreferences.getInstance();
      _videoId = id;
      final off = prefs.getDouble('off_$id') ?? 0;
      var d = await TrCache.read(await TrCache.file(widget.path, '', imported: true));
      var imported = d != null && d.cues.isNotEmpty;
      if (!imported) d = await TrCache.read(await TrCache.file(widget.path, widget.lang.code));
      if (_disposed || !mounted) return;
      if (d == null || d.cues.isEmpty) {
        if (off != 0) setState(() => _offset = off);
        return;
      }
      final data = d;
      setState(() {
        _offset = off;
        _cues = data.cues;
        _imported = imported;
        _rtl = imported ? looksRtl(data.cues) : widget.lang.rtl;
        if (imported || data.complete) {
          _started = true;
          _finished = true;
          _done = 1;
          _total = 1;
        }
      });
      _applySubs();
    } catch (_) {}
  }

  /// يتابع الطابور: إن كان هذا الفيديو يُترجم فيه نحدّث الترجمة المعروضة من الملف المحفوظ.
  Future<void> _onQueue() async {
    if (_disposed || !mounted || _busy || _imported) return;
    final it = QueueManager.I.byPath(widget.path);
    if (it == null || it.langCode != widget.lang.code) return;
    setState(() {});
    final key = it.status == QStatus.done ? 100000 + it.done : it.done;
    if (key == _qSeen) return;
    _qSeen = key;
    final d = await TrCache.read(await TrCache.file(widget.path, widget.lang.code));
    if (d == null || _disposed || !mounted) return;
    setState(() {
      _cues = d.cues;
      if (d.complete) {
        _started = true;
        _finished = true;
        _done = 1;
        _total = 1;
      }
    });
    _applySubs();
  }

  void _bump(double delta) {
    final v = (_offset + delta).clamp(-120.0, 120.0);
    setState(() => _offset = double.parse(v.toStringAsFixed(1)));
    _saveOffset();
    _applyTimer?.cancel();
    _applyTimer = Timer(const Duration(milliseconds: 250), _applySubs);
  }

  void _resetOffset() {
    setState(() => _offset = 0);
    _saveOffset();
    _applySubs();
  }

  Future<void> _saveOffset() async {
    final id = _videoId;
    if (id == null) return;
    final p = await SharedPreferences.getInstance();
    if (_offset == 0) {
      await p.remove('off_$id');
    } else {
      await p.setDouble('off_$id', _offset);
    }
  }

  Future<void> _importSrt() async {
    if (_busy || _importing) return;
    setState(() => _importing = true);
    try {
      final r = await FilePicker.platform.pickFiles(type: FileType.any, allowMultiple: false);
      final f = r?.files.single;
      if (f == null) return;
      final bytes = f.bytes ?? (f.path != null ? await File(f.path!).readAsBytes() : null);
      if (bytes == null) {
        _snack('تعذّر قراءة الملف.');
        return;
      }
      final cues = parseSubtitles(decodeSubtitleBytes(bytes));
      if (cues.isEmpty) {
        _snack('لم أجد ترجمة صالحة في هذا الملف. اختر ملف SRT أو VTT.');
        return;
      }
      await TrCache.write(
        await TrCache.file(widget.path, '', imported: true),
        cues: cues,
        done: 1,
        total: 1,
        name: widget.name,
        path: widget.path,
        lang: '',
        kind: 'imported',
      );
      if (_disposed || !mounted) return;
      setState(() {
        _cues = cues;
        _imported = true;
        _started = true;
        _finished = true;
        _done = 1;
        _total = 1;
        _error = null;
        _showSubs = true;
        _rtl = looksRtl(cues);
        _offset = 0;
      });
      _saveOffset();
      _applySubs();
      _snack('تم استيراد ${cues.length} سطر ✓ — اضبط التوقيت من بطاقة "مزامنة الترجمة" إن لزم.');
    } catch (e) {
      _snack('تعذّر استيراد الملف: $e');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _removeImported() async {
    try {
      final f = await TrCache.file(widget.path, '', imported: true);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    await _player.setSubtitleTrack(SubtitleTrack.no());
    if (!mounted) return;
    setState(() {
      _cues = [];
      _imported = false;
      _started = false;
      _finished = false;
      _done = 0;
      _total = 0;
      _rtl = widget.lang.rtl;
    });
    _autoLoad();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 5)));
  }

  Future<void> _saveSrt() async {
    try {
      final path = await saveSrtFile(widget.name, shiftCues(_cues, _offset));
      if (path != null) _snack('تم حفظ ملف الترجمة ✓');
    } catch (e) {
      _snack('تعذّر حفظ الملف: $e');
    }
  }

  Future<void> _loadStyle() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _textColor = Color(p.getInt('sub_text') ?? Colors.white.toARGB32());
      _bgColor = Color(p.getInt('sub_bg') ?? Colors.black.toARGB32());
      _bgOpacity = p.getDouble('sub_op') ?? 0.6;
    });
  }

  Future<void> _saveStyle() async {
    final p = await SharedPreferences.getInstance();
    await p.setInt('sub_text', _textColor.toARGB32());
    await p.setInt('sub_bg', _bgColor.toARGB32());
    await p.setDouble('sub_op', _bgOpacity);
  }

  Widget _dots(List<Color> colors, Color selected, void Function(Color) onPick) {
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        for (final c in colors)
          GestureDetector(
            onTap: () {
              onPick(c);
              _saveStyle();
            },
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: c,
                shape: BoxShape.circle,
                border: Border.all(
                  color: c.toARGB32() == selected.toARGB32() ? const Color(0xFFE53935) : Colors.white38,
                  width: c.toARGB32() == selected.toARGB32() ? 3 : 1,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _styleCard() {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('مظهر الترجمة', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 14),
          const Text('لون الترجمة', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 8),
          _dots(_textColors, _textColor, (c) => setState(() => _textColor = c)),
          const SizedBox(height: 16),
          const Text('لون الخلفية', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 8),
          _dots(_bgColors, _bgColor, (c) => setState(() => _bgColor = c)),
          const SizedBox(height: 12),
          Text('كثافة الخلفية: ${(_bgOpacity * 100).round()}%  (0% = شفافة تمامًا)',
              style: const TextStyle(fontSize: 13)),
          Slider(
            value: _bgOpacity,
            onChanged: (v) => setState(() => _bgOpacity = v),
            onChangeEnd: (_) => _saveStyle(),
          ),
        ],
      ),
    );
  }

  Future<void> _exportVideo() async {
    var base = widget.name;
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (base.isEmpty) base = 'video';
    await _player.pause();
    setState(() {
      _exporting = true;
      _exportPct = 0;
    });
    String? msg;
    Bg.update('burn', 'جارٍ حفظ الفيديو بالترجمة', widget.name, cancelable: true);
    try {
      final where = await _bc.invokeMethod<String>('burn', {
        'path': widget.path,
        'name': '${base}_مترجم',
        'textColor': _textColor.toARGB32(),
        'bgColor': _bgColor.toARGB32(),
        'bgOpacity': _bgOpacity,
        'cues': shiftCues(_cues, _offset).map((c) => {'s': c.s, 'e': c.e, 't': c.t}).toList(),
      });
      msg = 'تم حفظ الفيديو في: $where';
    } on PlatformException catch (e) {
      if (e.code != 'CANCELLED') msg = 'تعذّر حفظ الفيديو: ${e.message}';
    }
    Bg.end('burn');
    if (msg != null) {
      Bg.done(msg.startsWith('تعذّر') ? 'تعذّر حفظ الفيديو' : 'تم حفظ الفيديو', msg, force: !mounted);
    }
    if (!mounted) return;
    setState(() => _exporting = false);
    if (msg != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 6)));
    }
  }

  Widget _syncCard() {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('مزامنة الترجمة', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _cues.isEmpty ? null : () => _bump(-0.5),
                icon: const Icon(Icons.fast_rewind_rounded, size: 20),
                label: const Text('تقديم 0.5ث'),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                '${fmtOffset(_offset)} ث',
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                  color: _offset == 0 ? Colors.white : const Color(0xFFFFCA28),
                ),
              ),
            ),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _cues.isEmpty ? null : () => _bump(0.5),
                icon: const Icon(Icons.fast_forward_rounded, size: 20),
                label: const Text('تأخير 0.5ث'),
              ),
            ),
          ]),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: Text(
                'لو الترجمة تظهر قبل الكلام اضغط «تأخير»، ولو تظهر بعده اضغط «تقديم». يُحفظ الضبط لهذا الفيديو.',
                style: TextStyle(color: Colors.white.withValues(alpha: 0.55), fontSize: 12, height: 1.5),
              ),
            ),
            TextButton(onPressed: _offset == 0 ? null : _resetOffset, child: const Text('إعادة ضبط')),
          ]),
        ],
      ),
    );
  }

  Widget _exportCard() {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('جارٍ تجهيز الفيديو مع الترجمة… $_exportPct%', style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(minHeight: 6, value: _exportPct / 100),
          ),
          const SizedBox(height: 8),
          Text('أبقِ التطبيق مفتوحًا حتى ينتهي الحفظ.',
              style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 12.5)),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: () => _bc.invokeMethod('cancel'),
            icon: const Icon(Icons.close_rounded),
            label: const Text('إلغاء'),
          ),
        ],
      ),
    );
  }

  Widget _card({required Widget child, Color? color}) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: color ?? Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(20),
        ),
        child: child,
      );

  Widget _queueStatus(QItem qi) {
    final pct = qi.progress == null ? null : (qi.progress! * 100).round();
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Icon(Icons.queue_play_next_rounded, color: Color(0xFFFF8A80)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                qi.status == QStatus.running
                    ? 'يُترجم الآن ضمن طابور الترجمة${pct == null ? '…' : ' ($pct%)'}'
                    : 'هذا الفيديو بانتظار دوره في طابور الترجمة',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ]),
          if (qi.status == QStatus.running) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(minHeight: 6, value: qi.progress),
            ),
          ],
          const SizedBox(height: 8),
          Text('يمكنك المشاهدة الآن، وتظهر الترجمة هنا تباعًا كلما اكتمل جزء.',
              style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 12.5)),
        ],
      ),
    );
  }

  Widget _status() {
    final qi = QueueManager.I.byPath(widget.path);
    if (!_busy &&
        !_imported &&
        qi != null &&
        qi.langCode == widget.lang.code &&
        (qi.status == QStatus.running || qi.status == QStatus.waiting)) {
      return _queueStatus(qi);
    }
    if (!_started && _error == null) {
      return _card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('ترجمة هذا الفيديو إلى ${widget.lang.native}',
                style: const TextStyle(fontWeight: FontWeight.w600)),
            if (_cues.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('تمّت ترجمة جزء منه سابقًا (${_cues.length} سطر) — يمكنك الاستكمال دون إعادة ما تُرجم.',
                  style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 12.5, height: 1.5)),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _start,
                icon: const Icon(Icons.translate_rounded),
                label: Text(_cues.isNotEmpty ? 'استكمال الترجمة' : 'ترجم الفيديو'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _importing ? null : _importSrt,
                icon: const Icon(Icons.subtitles_rounded),
                label: const Text('أو استورد ملف ترجمة جاهز (SRT)'),
              ),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return _card(
        color: const Color(0x33FF5252),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.error_outline_rounded, color: Color(0xFFFF8A80)),
              const SizedBox(width: 10),
              Expanded(child: Text(_error!, style: const TextStyle(height: 1.5))),
            ]),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _start,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      );
    }
    if (_busy) {
      final mins = _done * kChunkSec ~/ 60;
      final pct = _total > 0 ? (_done * 100 / _total).clamp(0, 100).round() : 0;
      return _card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const SizedBox(
                  width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.5)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _done == 0 ? 'جارٍ تجهيز الصوت وترجمته…' : 'جارٍ الترجمة… (تمت ترجمة أول $mins دقيقة)',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ]),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                minHeight: 6,
                value: _total > 0 ? _done / _total : null,
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Text('$pct%', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            ),
            const SizedBox(height: 4),
            Text('يمكنك المشاهدة الآن، وتظهر الترجمة تباعًا كلما اكتمل جزء.',
                style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 12.5)),
          ],
        ),
      );
    }
    final empty = _cues.isEmpty;
    return _card(
      child: Row(children: [
        Icon(empty ? Icons.info_outline_rounded : Icons.check_circle_rounded,
            color: empty ? Colors.amber : const Color(0xFF4ADE80)),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            empty
                ? 'لم أجد كلامًا مسموعًا في هذا الفيديو.'
                : _imported
                    ? 'ترجمة مستوردة من ملف (${_cues.length} سطر).'
                    : 'اكتملت الترجمة (100%) إلى ${widget.lang.native}.',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        if (_imported) TextButton(onPressed: _removeImported, child: const Text('إزالة')),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    // إيماءات الشاشة الكاملة: دبل تاب يمين/شمال = تقديم/تأخير، سحب على اليمين = الصوت، سحب على الشمال = السطوع
    const gestures = MaterialVideoControlsThemeData(
      seekOnDoubleTap: true,
      seekOnDoubleTapBackwardDuration: Duration(seconds: 10),
      seekOnDoubleTapForwardDuration: Duration(seconds: 10),
      volumeGesture: true,
      brightnessGesture: true,
      gesturesEnabledWhileControlsVisible: true,
    );
    final video = Directionality(
      textDirection: TextDirection.ltr,
      child: MaterialVideoControlsTheme(
        normal: landscape ? gestures : const MaterialVideoControlsThemeData(),
        fullscreen: gestures,
        child: Video(
        controller: _video,
        subtitleViewConfiguration: SubtitleViewConfiguration(
          style: TextStyle(
            fontSize: _fontSize,
            height: 1.35,
            color: _textColor,
            fontWeight: FontWeight.w600,
            backgroundColor: _bgColor.withValues(alpha: _bgOpacity),
            shadows: _bgOpacity < 0.5
                ? const [Shadow(blurRadius: 4, color: Colors.black), Shadow(blurRadius: 8, color: Colors.black)]
                : null,
          ),
          textAlign: TextAlign.center,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 56),
        ),
        ),
      ),
    );

    if (landscape) {
      return Scaffold(backgroundColor: Colors.black, body: SizedBox.expand(child: video));
    }

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16)),
      ),
      body: Column(
        children: [
          AspectRatio(aspectRatio: 16 / 9, child: ColoredBox(color: Colors.black, child: video)),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _status(),
                if (_exporting) _exportCard(),
                _card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text('إظهار الترجمة (${widget.lang.native})'),
                        value: _showSubs,
                        onChanged: (v) {
                          setState(() => _showSubs = v);
                          _applySubs();
                        },
                      ),
                      Row(children: [
                        const Icon(Icons.format_size_rounded, size: 20),
                        Expanded(
                          child: Slider(
                            min: 16,
                            max: 40,
                            divisions: 12,
                            value: _fontSize,
                            onChanged: (v) => setState(() => _fontSize = v),
                          ),
                        ),
                      ]),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: (_busy || _importing) ? null : _importSrt,
                          icon: const Icon(Icons.upload_file_rounded),
                          label: const Text('استيراد ملف ترجمة (SRT / VTT)'),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: _cues.isEmpty ? null : _saveSrt,
                          icon: const Icon(Icons.save_alt_rounded),
                          label: Text(_busy ? 'حفظ ما تُرجم حتى الآن (SRT)' : 'حفظ ملف الترجمة (SRT)'),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.tonalIcon(
                          onPressed: (_busy || _cues.isEmpty || _exporting) ? null : _exportVideo,
                          icon: const Icon(Icons.movie_creation_rounded),
                          label: const Text('حفظ الفيديو مع الترجمة (MP4)'),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _busy
                            ? 'يُفعَّل حفظ الفيديو بعد اكتمال الترجمة. يُحفظ في مجلد Movies/VideoTranslator.'
                            : 'تُحرق الترجمة على الصورة، ويستغرق ذلك وقتًا قريبًا من مدة الفيديو.',
                        style: TextStyle(color: Colors.white.withValues(alpha: 0.5), fontSize: 12),
                      ),
                    ],
                  ),
                ),
                if (_cues.isNotEmpty) _syncCard(),
                _styleCard(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
