import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_page.dart';
import 'translator.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'مترجم الفيديو',
      debugShowCheckedModeBanner: false,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFE53935), brightness: Brightness.dark),
        scaffoldBackgroundColor: const Color(0xFF0D0E1A),
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  SharedPreferences? _prefs;
  final String _apiKey = kDefaultApiKey;
  Lang _lang = kLangs.first;
  List<Map<String, String>> _recents = [];
  bool _picking = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final code = p.getString('lang');
    final rec = <Map<String, String>>[];
    for (final s in p.getStringList('recents') ?? const <String>[]) {
      try {
        rec.add((jsonDecode(s) as Map).map((k, v) => MapEntry(k.toString(), v.toString())));
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _prefs = p;
      _lang = kLangs.firstWhere((l) => l.code == code, orElse: () => kLangs.first);
      _recents = rec;
    });
  }

  Future<void> _pick() async {
    setState(() => _picking = true);
    try {
      final r = await FilePicker.platform.pickFiles(type: FileType.any, allowMultiple: false);
      final f = r?.files.single;
      if (f?.path != null) await _open(f!.path!, f.name);
    } catch (e) {
      _snack('تعذّر فتح الملف: $e');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _open(String path, String name) async {
    if (!await File(path).exists()) {
      _snack('الملف لم يعد موجودًا، اختره من جديد.');
      return;
    }
    _recents.removeWhere((m) => m['path'] == path);
    _recents.insert(0, {'path': path, 'name': name});
    if (_recents.length > 8) _recents = _recents.sublist(0, 8);
    await _prefs?.setStringList('recents', _recents.map(jsonEncode).toList());
    if (!mounted) return;
    setState(() {});
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PlayerPage(path: path, name: name, lang: _lang, apiKey: _apiKey.trim()),
    ));
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<bool> _confirm(String msg) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(msg),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('مسح')),
        ],
      ),
    );
    return ok == true;
  }

  /// يحذف النسخة المؤقتة التي أنشأها منتقي الملفات (لا يمسّ الملف الأصلي).
  Future<void> _deleteCopy(String? path) async {
    if (path == null || !path.contains('/cache/')) return;
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<void> _removeRecent(Map<String, String> m) async {
    if (!await _confirm('مسح "${m['name'] ?? ''}" من القائمة؟')) return;
    await _deleteCopy(m['path']);
    _recents.remove(m);
    await _prefs?.setStringList('recents', _recents.map(jsonEncode).toList());
    if (mounted) setState(() {});
  }

  Future<void> _clearRecents() async {
    if (!await _confirm('مسح كل الفيديوهات من القائمة؟')) return;
    for (final m in _recents) {
      await _deleteCopy(m['path']);
    }
    _recents = [];
    await _prefs?.setStringList('recents', <String>[]);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF2E0C12), Color(0xFF0D0E1A)],
          ),
        ),
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Row(children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    gradient: const LinearGradient(colors: [Color(0xFFE53935), Color(0xFFFF8A80)]),
                  ),
                  child: const Icon(Icons.translate_rounded, color: Colors.white),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('مترجم الفيديو', style: t.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
                      Text('ترجمة بالذكاء الاصطناعي (Groq / Gemini)',
                          style: t.bodySmall?.copyWith(color: Colors.white60)),
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 28),
              Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(28),
                  onTap: _picking ? null : _pick,
                  child: Ink(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(28),
                      gradient: const LinearGradient(
                        begin: Alignment.topRight,
                        end: Alignment.bottomLeft,
                        colors: [Color(0xFFE53935), Color(0xFFB71C1C)],
                      ),
                      boxShadow: const [BoxShadow(color: Color(0x55E53935), blurRadius: 30, offset: Offset(0, 12))],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.18), shape: BoxShape.circle),
                          child: _picking
                              ? const SizedBox(
                                  width: 28,
                                  height: 28,
                                  child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white))
                              : const Icon(Icons.video_library_rounded, size: 28, color: Colors.white),
                        ),
                        const SizedBox(height: 18),
                        Text(_picking ? 'جارٍ تجهيز الملف…' : 'اختر فيديو من جهازك',
                            style: t.titleLarge?.copyWith(fontWeight: FontWeight.bold, color: Colors.white)),
                        const SizedBox(height: 6),
                        Text('MP4 • MKV • AVI • MOV • WebM • FLV • TS • 3GP وغيرها',
                            style: t.bodySmall?.copyWith(color: Colors.white70)),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(children: [
                  const Icon(Icons.language_rounded, color: Color(0xFFFF8A80)),
                  const SizedBox(width: 12),
                  const Text('الترجمة إلى'),
                  const Spacer(),
                  DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _lang.code,
                      dropdownColor: const Color(0xFF1B1B2F),
                      borderRadius: BorderRadius.circular(16),
                      items: [
                        for (final l in kLangs) DropdownMenuItem(value: l.code, child: Text(l.native)),
                      ],
                      onChanged: (v) {
                        if (v == null) return;
                        setState(() => _lang = kLangs.firstWhere((l) => l.code == v));
                        _prefs?.setString('lang', v);
                      },
                    ),
                  ),
                ]),
              ),
              if (_recents.isNotEmpty) ...[
                const SizedBox(height: 28),
                Row(children: [
                  Expanded(
                    child: Text('آخر ما شاهدته', style: t.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  TextButton.icon(
                    onPressed: _clearRecents,
                    icon: const Icon(Icons.delete_sweep_rounded, size: 20),
                    label: const Text('مسح الكل'),
                  ),
                ]),
                const SizedBox(height: 10),
                for (final m in _recents)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: ListTile(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      leading: const Icon(Icons.play_circle_fill_rounded, color: Color(0xFFE53935)),
                      title: Text(m['name'] ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: IconButton(
                        tooltip: 'مسح',
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: () => _removeRecent(m),
                      ),
                      onTap: () => _open(m['path'] ?? '', m['name'] ?? ''),
                    ),
                  ),
              ],
              const SizedBox(height: 24),
              Text(
                'تتم الترجمة عبر الإنترنت، ويُحفظ ما تُرجم لكل فيديو فلا يُعاد دفع كلفته عند فتحه ثانيةً.',
                textAlign: TextAlign.center,
                style: t.bodySmall?.copyWith(color: Colors.white38, height: 1.6),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
