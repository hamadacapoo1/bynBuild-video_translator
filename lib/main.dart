import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background.dart';
import 'browser_page.dart';
import 'history.dart';
import 'instagram.dart';
import 'link_download.dart';
import 'player_page.dart';
import 'queue_manager.dart';
import 'queue_page.dart';
import 'translator.dart';
import 'updater.dart';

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
  final TextEditingController _linkCtrl = TextEditingController();
  final LinkDownloader _dl = LinkDownloader();
  bool _downloading = false, _cancelDl = false;
  double? _dlProgress;
  final LinkExtractor _ex = LinkExtractor();
  bool _extracting = false;
  List<Quality> _options = [];
  final TextEditingController _directCtrl = TextEditingController();
  final Map<String, String> _titles = {};
  final Map<String, Quality> _optByUrl = {};
  bool _igLogged = false;
  bool _igPrompted = false; // سؤال تسجيل الدخول يظهر مرة واحدة لكل رابط إنستجرام
  final Map<String, String> _referers = {};
  static const _shareCh = MethodChannel('share_intent');

  @override
  void initState() {
    super.initState();
    _load();
    QueueManager.I.load();
    // رابط يصل أثناء فتح التطبيق (مشاركة من تطبيق آخر)
    _shareCh.setMethodCallHandler((call) async {
      if (call.method == 'shared') _onShared(call.arguments as String?);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _askFirstRunPermissions();
      if (!mounted) return;
      UpdateChecker.checkOnStartup(context);
      // رابط فتح التطبيق من الأساس (تشغيل بارد)
      try {
        final t = await _shareCh.invokeMethod<String>('initial');
        if (t != null) _onShared(t);
      } catch (_) {}
    });
  }

  /// أول تشغيل: يشرح الصلاحيات (الإشعارات، تجاوز تحسين البطارية، تثبيت التطبيقات) ويطلبها بالترتيب.
  /// الإنترنت وحفظ الفيديوهات في المعرض لا يحتاجان موافقة يدوية.
  Future<void> _askFirstRunPermissions() async {
    try {
      final p = await SharedPreferences.getInstance();
      if (p.getBool('perms_asked_v2') == true) return;
      const ch = MethodChannel('audio_extractor');
      final st = Map<String, dynamic>.from(await ch.invokeMethod('perm_state') as Map);
      final needNotif = st['notif'] != true;
      final needBat = st['battery'] != true;
      final needInst = st['install'] != true;
      if (!needNotif && !needBat && !needInst) {
        await p.setBool('perms_asked_v2', true);
        return;
      }
      if (!mounted) return;
      Widget row(IconData i, String t) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(i, size: 20, color: Colors.white70),
              const SizedBox(width: 10),
              Expanded(child: Text(t, style: const TextStyle(height: 1.5))),
            ]),
          );
      final go = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('صلاحيات التطبيق'),
          content: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('لكي يعمل التطبيق بشكل كامل يحتاج الصلاحيات التالية:', style: TextStyle(height: 1.5)),
              const SizedBox(height: 14),
              if (needNotif) row(Icons.notifications_active_outlined, 'الإشعارات: لعرض تقدم الترجمة والتحميل.'),
              if (needBat)
                row(Icons.battery_charging_full_rounded,
                    'تجاوز تحسين البطارية: ليكمل الترجمة والتحميل في الخلفية دون أن يوقفه النظام.'),
              if (needInst) row(Icons.system_update_alt_rounded, 'تثبيت التطبيقات: لتثبيت التحديثات الجديدة.'),
              const SizedBox(height: 4),
              const Text('ستظهر لك نوافذ النظام تباعًا؛ اضغط "سماح" في كل واحدة.',
                  style: TextStyle(color: Colors.white60, fontSize: 12.5, height: 1.5)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('لاحقًا')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('متابعة')),
          ],
        ),
      );
      await p.setBool('perms_asked_v2', true);
      if (go != true) return;
      if (needNotif) await ch.invokeMethod('request_notif');
      if (needBat) await ch.invokeMethod('request_battery');
      if (needInst) await ch.invokeMethod('open_install_settings');
    } catch (_) {}
  }

  /// يلتقط أول رابط من النص المشارَك ويضعه في خانة "ترجمة فيديو من رابط".
  Future<void> _onShared(String? raw) async {
    if (!mounted) return;
    final m = RegExp(r'https?://[^\s]+', caseSensitive: false).firstMatch(raw ?? '');
    if (m == null) {
      _snack('لم أجد رابطًا في المحتوى المشارَك.');
      return;
    }
    final url = m.group(0)!.replaceAll(RegExp(r'[)\]}>.,;!؟،"\x27]+$'), '');
    if (_downloading) {
      _snack('انتظر انتهاء التحميل الحالي ثم شارك الرابط مرة أخرى.');
      return;
    }
    Navigator.of(context).popUntil((r) => r.isFirst); // العودة للشاشة الرئيسية
    setState(() {
      _linkCtrl.text = url;
      _directCtrl.clear();
      _options = [];
      _igPrompted = false;
    });
    _snack('تم استلام الرابط ✓ اختر الإجراء المناسب.');
    await _onLinkChanged(url);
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

  @override
  void dispose() {
    _cancelDl = true;
    _shareCh.setMethodCallHandler(null);
    _linkCtrl.dispose();
    _directCtrl.dispose();
    super.dispose();
  }

  Future<void> _pasteLink() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text?.trim();
    if (t != null && t.isNotEmpty) {
      setState(() => _linkCtrl.text = t);
      _onLinkChanged(t);
    }
  }

  bool _looksIg(String v) => v.contains('instagram.com') || v.contains('instagr.am');

  // رابط إنستجرام كامل (فيه مسار بعد الدومين) وليس مجرد كلمة instagram.com
  bool _fullIgLink(String v) => RegExp(r'(instagram\.com|instagr\.am)/\S+', caseSensitive: false).hasMatch(v);

  Future<void> _onLinkChanged(String v) async {
    if (_looksIg(v)) {
      final ok = await InstagramAuth.isLoggedIn();
      if (!mounted) return;
      setState(() => _igLogged = ok);
      // أول ما يوضع رابط إنستجرام وهو غير مسجّل الدخول: نفتح تسجيل الدخول مباشرة
      if (!ok && !_igPrompted && _fullIgLink(v)) {
        _igPrompted = true;
        if (await _askLogin('لتحميل الفيديو من إنستجرام يُفضّل تسجيل الدخول.')) {
          await _loginInstagram();
        }
      }
    } else {
      _igPrompted = false;
      if (mounted) setState(() {});
    }
  }

  Future<bool> _loginInstagram() async {
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const InstagramLoginPage()),
    );
    if (ok == true && mounted) {
      setState(() => _igLogged = true);
      _snack('تم تسجيل الدخول إلى إنستجرام ✓');
    }
    return ok == true;
  }

  Future<void> _logoutInstagram() async {
    if (!await _confirm('تسجيل الخروج من إنستجرام؟')) return;
    await InstagramAuth.logout();
    if (mounted) setState(() => _igLogged = false);
  }

  Future<bool> _askLogin(String msg) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('تسجيل الدخول مطلوب'),
        content: Text('$msg\nسجّل الدخول بحسابك مرة واحدة وسيتذكّره التطبيق.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('تسجيل الدخول')),
        ],
      ),
    );
    return ok == true;
  }

  Widget _igRow() {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsetsDirectional.only(start: 14, end: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(children: [
        Icon(_igLogged ? Icons.check_circle_rounded : Icons.account_circle_outlined,
            size: 20, color: _igLogged ? const Color(0xFF4ADE80) : Colors.white60),
        const SizedBox(width: 10),
        Expanded(
          child: Text(_igLogged ? 'مسجّل الدخول في إنستجرام' : 'غير مسجّل الدخول في إنستجرام',
              style: const TextStyle(fontSize: 13)),
        ),
        TextButton(
          onPressed: _igLogged ? _logoutInstagram : _loginInstagram,
          child: Text(_igLogged ? 'تسجيل خروج' : 'تسجيل الدخول'),
        ),
      ]),
    );
  }

  Future<void> _fromLink({bool saveOnly = false, bool toQueue = false}) async {
    var direct = _directCtrl.text.trim();
    if (direct.isEmpty && _looksIg(_linkCtrl.text)) {
      // رابط إنستجرام: نستخرج الرابط المباشر أولًا (وقد يطلب تسجيل الدخول)
      await _extract();
      if (!mounted) return;
      direct = _directCtrl.text.trim();
      if (direct.isEmpty) return; // أكثر من جودة: يختار المستخدم تبويبًا
    }
    final text = direct.isNotEmpty ? direct : _linkCtrl.text.trim();
    if (text.isEmpty) {
      _snack('الصق رابط الفيديو أولًا.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _downloading = true;
      _cancelDl = false;
      _dlProgress = null;
    });
    Downloaded? r;
    try {
      void prog(double? p) {
        Bg.update('dl', 'جارٍ تحميل الفيديو', _titles[text] ?? text, pct: p == null ? null : (p * 100).round());
        if (mounted) setState(() => _dlProgress = p);
      }

      final opt = _optByUrl[text];
      if (opt?.video != null) {
        try {
          r = await _dl.downloadStreams(
            opt!,
            _titles[text] ?? 'video',
            onProgress: prog,
            cancelled: () => _cancelDl || !mounted,
          );
        } on TranslateException catch (e) {
          // فشلت هذه الجودة (يوتيوب يرفض/يوقف الإرسال): نجرّب النسخة الجاهزة (صوت وصورة معًا)
          final page = _referers[text] ?? _linkCtrl.text.trim();
          if (_cancelDl || !mounted || page.isEmpty) rethrow;
          _snack('${e.message}\nجارٍ المحاولة بجودة أقل…');
          setState(() => _dlProgress = null);
          r = await _dl.download(
            page,
            onProgress: prog,
            cancelled: () => _cancelDl || !mounted,
          );
        }
      } else {
        r = await _dl.download(
          text,
          onProgress: prog,
          cancelled: () => _cancelDl || !mounted,
          referer: _referers[text],
          nameHint: _titles[text],
        );
      }
    } on TranslateException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('تعذّر تحميل الفيديو: $e');
    }
    await Bg.end('dl');
    if (r != null) Bg.done('اكتمل تحميل الفيديو', r.name);
    if (mounted) setState(() => _downloading = false);
    if (r != null && mounted) {
      if (saveOnly) {
        try {
          final where = await LinkDownloader.saveToGallery(r.path, r.name);
          try {
            await File(r.path).delete(); // النسخة المؤقتة لم تعد لازمة
          } catch (_) {}
          _snack('تم حفظ الفيديو في: $where');
        } on TranslateException catch (e) {
          _snack(e.message);
        } catch (e) {
          _snack('تعذّر حفظ الفيديو: $e');
        }
      } else if (toQueue) {
        _linkCtrl.clear();
        _igPrompted = false;
        _directCtrl.clear();
        setState(() => _options = []);
        final n = await QueueManager.I.add([(path: r.path, name: r.name)], _lang);
        _snack(n > 0 ? 'أُضيف الفيديو لطابور الترجمة ✓' : 'هذا الفيديو موجود في الطابور بالفعل.');
      } else {
        _linkCtrl.clear();
        _igPrompted = false;
        _directCtrl.clear();
        setState(() => _options = []);
        await _open(r.path, r.name);
      }
    }
  }

  Future<void> _extract() async {
    final text = _linkCtrl.text.trim();
    if (text.isEmpty) {
      _snack('الصق رابط الصفحة أولًا.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _extracting = true;
      _options = [];
      _directCtrl.clear();
    });
    try {
      final r = await _ex.extract(text);
      if (!mounted) return;
      for (final o in r.options) {
        _optByUrl[o.url] = o;
        _referers[o.url] = r.page;
        if (r.title != null) _titles[o.url] = r.title!;
      }
      setState(() {
        _options = r.options;
        if (r.options.length == 1) _directCtrl.text = r.options.first.url;
      });
      _snack(r.options.length == 1
          ? 'تم استخراج الرابط المباشر ✓'
          : 'وجدت ${r.options.length} جودات، اختر واحدة من التبويبات.');
    } on LoginRequiredException catch (e) {
      if (mounted) setState(() => _extracting = false);
      if (mounted && await _askLogin(e.message) && await _loginInstagram()) {
        await _extract();
      }
      return;
    } on TranslateException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('تعذّر قراءة الصفحة: $e');
    }
    if (mounted) setState(() => _extracting = false);
  }

  Widget _qualityTabs() {
    final cur = _directCtrl.text.trim();
    Quality? sel;
    for (final o in _options) {
      if (o.url == cur) sel = o;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('الجودات المتاحة (${_options.length}):',
            style: const TextStyle(fontSize: 13, color: Colors.white70)),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final o in _options)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: ChoiceChip(
                    label: Text(o.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                    selected: o.url == cur,
                    showCheckmark: false,
                    onSelected: (_) => setState(() => _directCtrl.text = o.url),
                  ),
                ),
            ],
          ),
        ),
        if (sel != null && sel.info.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(sel.info, style: const TextStyle(fontSize: 12.5, color: Colors.white60, height: 1.5)),
          ),
      ],
    );
  }

  Widget _linkCard(TextTheme t) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        color: Colors.white.withValues(alpha: 0.06),
        border: Border.all(color: const Color(0x33FF8A80)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                  color: const Color(0xFFE53935).withValues(alpha: 0.25), shape: BoxShape.circle),
              child: const Icon(Icons.link_rounded, color: Color(0xFFFF8A80)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('ترجمة فيديو من رابط', style: t.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  Text('يوتيوب • رابط مباشر • أو صفحة فيها فيديو لاستخراج رابطه',
                      style: t.bodySmall?.copyWith(color: Colors.white60)),
                ],
              ),
            ),
          ]),
          const SizedBox(height: 14),
          TextField(
            controller: _linkCtrl,
            enabled: !_downloading,
            keyboardType: TextInputType.url,
            textDirection: TextDirection.ltr,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => _fromLink(),
            onChanged: _onLinkChanged,
            decoration: InputDecoration(
              hintText: 'https://...',
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.06),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
              suffixIcon: IconButton(
                tooltip: 'لصق',
                icon: const Icon(Icons.content_paste_rounded),
                onPressed: _downloading ? null : _pasteLink,
              ),
            ),
          ),
          if (_looksIg(_linkCtrl.text)) _igRow(),
          const SizedBox(height: 12),
          if (_downloading) ...[
            Row(children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: LinearProgressIndicator(minHeight: 6, value: _dlProgress),
                ),
              ),
              const SizedBox(width: 12),
              Text(_dlProgress == null ? '…' : '${(_dlProgress! * 100).round()}%',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
            ]),
            const SizedBox(height: 6),
            Row(children: [
              const Expanded(child: Text('جارٍ تحميل الفيديو…', style: TextStyle(color: Colors.white70))),
              TextButton(onPressed: () => setState(() => _cancelDl = true), child: const Text('إلغاء')),
            ]),
          ] else ...[
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _extracting ? null : _extract,
                icon: _extracting
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.travel_explore_rounded),
                label: Text(_extracting ? 'جارٍ فحص الرابط…' : 'استخراج الرابط المباشر والجودات'),
              ),
            ),
            if (_options.isNotEmpty) ...[
              const SizedBox(height: 14),
              _qualityTabs(),
            ],
            const SizedBox(height: 14),
            TextField(
              controller: _directCtrl,
              keyboardType: TextInputType.url,
              textDirection: TextDirection.ltr,
              minLines: 1,
              maxLines: 2,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'الرابط المباشر',
                hintText: 'يظهر هنا بعد الاستخراج/اختيار الجودة',
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.06),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                suffixIcon: IconButton(
                  tooltip: 'نسخ',
                  icon: const Icon(Icons.copy_rounded, size: 20),
                  onPressed: () {
                    final v = _directCtrl.text.trim();
                    if (v.isEmpty) return;
                    Clipboard.setData(ClipboardData(text: v));
                    _snack('تم نسخ الرابط');
                  },
                ),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _extracting ? null : _fromLink,
                icon: const Icon(Icons.download_rounded),
                label: const Text('حمّل وافتح للترجمة'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _extracting ? null : () => _fromLink(toQueue: true),
                icon: const Icon(Icons.playlist_add_rounded),
                label: const Text('حمّل وأضف لطابور الترجمة'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _extracting ? null : () => _fromLink(saveOnly: true),
                icon: const Icon(Icons.save_alt_rounded),
                label: const Text('تحميل الفيديو بدون ترجمة'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _openBrowser() async {
    if (_downloading) {
      _snack('انتظر انتهاء التحميل الحالي أو ألغه أولًا.');
      return;
    }
    final cur = _linkCtrl.text.trim();
    final url = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => BrowserPage(initial: cur.startsWith('http') ? cur : null)),
    );
    if (url == null || !mounted) return;
    setState(() {
      _linkCtrl.text = url;
      _directCtrl.clear();
      _options = [];
    });
    _onLinkChanged(url);
    _snack('تم وضع الرابط في خانة "ترجمة فيديو من رابط" ✓');
  }

  Widget _browserCard(TextTheme t) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: _openBrowser,
        child: Ink(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            color: Colors.white.withValues(alpha: 0.06),
            border: Border.all(color: const Color(0x33FF8A80)),
          ),
          child: Row(children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                  color: const Color(0xFFE53935).withValues(alpha: 0.25), shape: BoxShape.circle),
              child: const Icon(Icons.public_rounded, color: Color(0xFFFF8A80)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('متصفح للبحث عن الفيديو', style: t.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  Text('افتح أي موقع، وخذ رابط الصفحة اللي فيها الفيديو للتحميل',
                      style: t.bodySmall?.copyWith(color: Colors.white60)),
                ],
              ),
            ),
            const Icon(Icons.chevron_left_rounded, color: Colors.white54),
          ]),
        ),
      ),
    );
  }

  Widget _navCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Widget? badge,
  }) {
    final t = Theme.of(context).textTheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: onTap,
        child: Ink(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            color: Colors.white.withValues(alpha: 0.06),
            border: Border.all(color: const Color(0x33FF8A80)),
          ),
          child: Row(children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                  color: const Color(0xFFE53935).withValues(alpha: 0.25), shape: BoxShape.circle),
              child: Icon(icon, color: const Color(0xFFFF8A80)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: t.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  Text(subtitle, style: t.bodySmall?.copyWith(color: Colors.white60)),
                ],
              ),
            ),
            if (badge != null) badge,
            const Icon(Icons.chevron_left_rounded, color: Colors.white54),
          ]),
        ),
      ),
    );
  }

  Widget _queueCard() {
    return ListenableBuilder(
      listenable: QueueManager.I,
      builder: (context, _) {
        final q = QueueManager.I;
        final active = q.waitingCount;
        final sub = q.items.isEmpty
            ? 'أضف عدة فيديوهات وتُترجم واحدًا بعد الآخر'
            : q.isRunning
                ? 'يعمل الآن • $active بالانتظار • ${q.doneCount} اكتملت'
                : '$active بالانتظار • ${q.doneCount} اكتملت${q.errorCount > 0 ? ' • ${q.errorCount} فشلت' : ''}';
        return _navCard(
          icon: Icons.queue_play_next_rounded,
          title: 'طابور الترجمة',
          subtitle: sub,
          badge: q.isRunning
              ? const Padding(
                  padding: EdgeInsetsDirectional.only(end: 8),
                  child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.5)),
                )
              : null,
          onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => QueuePage(lang: _lang))),
        );
      },
    );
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
                IconButton(
                  tooltip: 'التحقق من وجود تحديث',
                  icon: const Icon(Icons.system_update_rounded, color: Colors.white70),
                  onPressed: () => UpdateChecker.checkAndShow(context),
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
              _linkCard(t),
              const SizedBox(height: 16),
              _browserCard(t),
              const SizedBox(height: 16),
              _queueCard(),
              const SizedBox(height: 16),
              _navCard(
                icon: Icons.history_rounded,
                title: 'السجل والمساحة',
                subtitle: 'الترجمات المحفوظة، حذفها، وتفريغ الملفات المؤقتة',
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HistoryPage())),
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
