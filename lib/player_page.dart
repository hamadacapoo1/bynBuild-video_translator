import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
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
  bool _busy = false, _started = false, _finished = false, _showSubs = true, _disposed = false;
  String? _error;
  double _fontSize = 24;

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.path));
  }

  @override
  void dispose() {
    _disposed = true;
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
    final video = Directionality(
      textDirection: TextDirection.ltr,
      child: Video(
        controller: _video,
        subtitleViewConfiguration: SubtitleViewConfiguration(
          style: TextStyle(
            fontSize: _fontSize,
            height: 1.35,
            color: Colors.white,
            fontWeight: FontWeight.w600,
            backgroundColor: const Color(0x99000000),
          ),
          textAlign: TextAlign.center,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 56),
        ),
      ),
    );

    if (MediaQuery.orientationOf(context) == Orientation.landscape) {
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
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
