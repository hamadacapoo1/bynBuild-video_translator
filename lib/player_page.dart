import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:media_kit_video/media_kit_video.dart';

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

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.path));
    _loadStyle();
    _bc.setMethodCallHandler((call) async {
      if (call.method == 'progress' && mounted) {
        setState(() => _exportPct = (call.arguments as num).toInt());
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    if (_exporting) _bc.invokeMethod('cancel');
    _bc.setMethodCallHandler(null);
    _tr.close();
    _player.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _started = true;
      _error = null;
    });
    try {
      await _tr.run(
        path: widget.path,
        lang: widget.lang,
        cancelled: () => _disposed,
        onProgress: (cues, done, total) {
          if (_disposed) return;
          setState(() {
            _cues = cues;
            _done = done;
            _total = total;
          });
          _applySubs();
        },
      );
      if (!_disposed) {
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
    }
  }

  Future<void> _applySubs() async {
    if (_disposed || _cues.isEmpty) return;
    if (!_showSubs) {
      await _player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    await _player.setSubtitleTrack(SubtitleTrack.data(
      buildSrt(_cues, widget.lang.rtl),
      title: widget.lang.native,
      language: widget.lang.code,
    ));
  }

  Future<void> _saveSrt() async {
    var base = widget.name;
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (base.isEmpty) base = 'subtitles';
    final bytes = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode(buildSrt(_cues, false))]);
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'حفظ ملف الترجمة',
        fileName: '$base.srt',
        type: FileType.custom,
        allowedExtensions: ['srt'],
        bytes: bytes,
      );
      if (path != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ ملف الترجمة ✓')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذّر حفظ الملف: $e')));
      }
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
    try {
      final where = await _bc.invokeMethod<String>('burn', {
        'path': widget.path,
        'name': '${base}_مترجم',
        'textColor': _textColor.toARGB32(),
        'bgColor': _bgColor.toARGB32(),
        'bgOpacity': _bgOpacity,
        'cues': _cues.map((c) => {'s': c.s, 'e': c.e, 't': c.t}).toList(),
      });
      msg = 'تم حفظ الفيديو في: $where';
    } on PlatformException catch (e) {
      if (e.code != 'CANCELLED') msg = 'تعذّر حفظ الفيديو: ${e.message}';
    }
    if (!mounted) return;
    setState(() => _exporting = false);
    if (msg != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 6)));
    }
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

  Widget _status() {
    if (!_started && _error == null) {
      return _card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('ترجمة هذا الفيديو إلى ${widget.lang.native}',
                style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _start,
                icon: const Icon(Icons.translate_rounded),
                label: const Text('ترجم الفيديو'),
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
            empty ? 'لم أجد كلامًا مسموعًا في هذا الفيديو.' : 'اكتملت الترجمة (100%) إلى ${widget.lang.native}.',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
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
                _styleCard(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
