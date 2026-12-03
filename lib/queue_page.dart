import 'package:flutter/material.dart';

import 'player_page.dart';
import 'queue_manager.dart';
import 'translator.dart';

/// شاشة طابور الترجمة: إضافة عدة فيديوهات، وتتبّع تقدّم كل واحد.
class QueuePage extends StatefulWidget {
  const QueuePage({super.key, required this.lang});
  final Lang lang;

  @override
  State<QueuePage> createState() => _QueuePageState();
}

class _QueuePageState extends State<QueuePage> {
  bool _picking = false;

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> _add() async {
    setState(() => _picking = true);
    try {
      final n = await pickVideosToQueue(widget.lang);
      if (n > 0) _snack('أُضيف $n فيديو للطابور وبدأت الترجمة.');
    } catch (e) {
      _snack('تعذّر إضافة الملفات: $e');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Lang _langOf(String code) => kLangs.firstWhere((l) => l.code == code, orElse: () => kLangs.first);

  Widget _statusIcon(QItem it) {
    switch (it.status) {
      case QStatus.running:
        return const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5));
      case QStatus.done:
        return const Icon(Icons.check_circle_rounded, color: Color(0xFF4ADE80));
      case QStatus.error:
        return const Icon(Icons.error_outline_rounded, color: Color(0xFFFF8A80));
      case QStatus.waiting:
        return const Icon(Icons.hourglass_empty_rounded, color: Colors.white54);
    }
  }

  String _statusText(QItem it) {
    switch (it.status) {
      case QStatus.running:
        final pct = it.progress == null ? '…' : '${(it.progress! * 100).round()}%';
        return 'جارٍ الترجمة $pct';
      case QStatus.done:
        return it.cues > 0 ? 'اكتملت • ${it.cues} سطر' : 'اكتملت';
      case QStatus.error:
        return 'فشلت';
      case QStatus.waiting:
        return it.done > 0 ? 'بالانتظار (تمّ جزء منه)' : 'بالانتظار';
    }
  }

  Widget _item(QItem it) {
    final q = QueueManager.I;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            _statusIcon(it),
            const SizedBox(width: 12),
            Expanded(
              child: InkWell(
                onTap: it.status == QStatus.done
                    ? () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => PlayerPage(
                            path: it.path,
                            name: it.name,
                            lang: _langOf(it.langCode),
                            apiKey: kDefaultApiKey.trim(),
                          ),
                        ))
                    : null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text('${_statusText(it)} • ${_langOf(it.langCode).native}',
                        style: const TextStyle(fontSize: 12.5, color: Colors.white60)),
                  ],
                ),
              ),
            ),
            if (it.status == QStatus.error)
              IconButton(tooltip: 'إعادة المحاولة', icon: const Icon(Icons.refresh_rounded), onPressed: () => q.retry(it)),
            if (it.status == QStatus.done)
              IconButton(
                tooltip: 'فتح',
                icon: const Icon(Icons.play_circle_fill_rounded, color: Color(0xFFE53935)),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => PlayerPage(
                    path: it.path,
                    name: it.name,
                    lang: _langOf(it.langCode),
                    apiKey: kDefaultApiKey.trim(),
                  ),
                )),
              ),
            IconButton(
              tooltip: 'إزالة من الطابور',
              icon: const Icon(Icons.close_rounded),
              onPressed: () => q.remove(it),
            ),
          ]),
          if (it.status == QStatus.running) ...[
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(minHeight: 6, value: it.progress),
              ),
            ),
          ],
          if (it.error != null && it.status != QStatus.running)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 8, end: 8),
              child: Text(it.error!, style: const TextStyle(fontSize: 12.5, color: Color(0xFFFF8A80), height: 1.5)),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('طابور الترجمة'),
        actions: [
          ListenableBuilder(
            listenable: QueueManager.I,
            builder: (_, __) => IconButton(
              tooltip: 'مسح المنتهي',
              icon: const Icon(Icons.delete_sweep_rounded),
              onPressed: (QueueManager.I.doneCount + QueueManager.I.errorCount) == 0 ? null : QueueManager.I.clearFinished,
            ),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: QueueManager.I,
        builder: (context, _) {
          final q = QueueManager.I;
          final running = q.isRunning;
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      q.stopping
                          ? 'جارٍ الإيقاف بعد المقطع الحالي…'
                          : running
                              ? 'الطابور يعمل • ${q.waitingCount} بالانتظار'
                              : q.items.isEmpty
                                  ? 'الطابور فارغ'
                                  : 'الطابور متوقف • ${q.waitingCount} بالانتظار',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text('الترجمة إلى: ${widget.lang.native}',
                        style: const TextStyle(fontSize: 12.5, color: Colors.white60)),
                    if (q.pauseReason != null) ...[
                      const SizedBox(height: 10),
                      Text('توقف الطابور: ${q.pauseReason}',
                          style: const TextStyle(fontSize: 12.5, color: Colors.amber, height: 1.5)),
                    ],
                    const SizedBox(height: 12),
                    Row(children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _picking ? null : _add,
                          icon: _picking
                              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.playlist_add_rounded),
                          label: Text(_picking ? 'جارٍ تجهيز الملفات…' : 'إضافة فيديوهات'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (running && !q.stopping)
                        OutlinedButton.icon(
                          onPressed: q.stop,
                          icon: const Icon(Icons.pause_rounded),
                          label: const Text('إيقاف'),
                        )
                      else
                        OutlinedButton.icon(
                          onPressed: (q.waitingCount == 0 && !q.stopping) ? null : q.start,
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: const Text('تشغيل'),
                        ),
                    ]),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              for (final it in q.items) _item(it),
              const SizedBox(height: 8),
              Text(
                'اترك التطبيق مفتوحًا أثناء الترجمة (يُفضّل أن تبقى الشاشة شغّالة). إن انقطع الاتصال أو أُغلق التطبيق، يكمل من آخر مقطع محفوظ دون إعادة ما تُرجم.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white.withValues(alpha: 0.4), fontSize: 12, height: 1.6),
              ),
            ],
          );
        },
      ),
    );
  }
}
