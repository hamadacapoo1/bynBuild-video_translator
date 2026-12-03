import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'translator.dart';

typedef Downloaded = ({String path, String name});

const _noNet = 'لا يوجد اتصال بالإنترنت. تحقق من الشبكة ثم أعد المحاولة.';
const _ua = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

bool _isYoutube(Uri u) {
  final h = u.host.toLowerCase();
  return h == 'youtu.be' || h.endsWith('youtube.com') || h.endsWith('youtube-nocookie.com');
}

/// يحمّل الفيديو من رابط (يوتيوب أو رابط مباشر لملف فيديو) إلى مجلد الكاش.
/// يرجع null إذا أُلغي التحميل.
class LinkDownloader {
  Future<Downloaded?> download(
    String raw, {
    required void Function(double? progress) onProgress,
    required bool Function() cancelled,
    String? referer,
    String? nameHint,
  }) async {
    var text = raw.trim();
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty || !uri.host.contains('.')) {
      throw TranslateException('الرابط غير صحيح. الصق رابط الفيديو كاملًا.');
    }
    final dir = await getTemporaryDirectory();
    try {
      if (_isYoutube(uri)) return await _youtube(text, dir, onProgress, cancelled);
      return await _direct(uri, dir, onProgress, cancelled, referer, nameHint);
    } on SocketException {
      throw TranslateException(_noNet);
    } on http.ClientException {
      throw TranslateException(_noNet);
    } on TimeoutException {
      throw TranslateException('انتهت مهلة الاتصال بالرابط.');
    }
  }

  Future<Downloaded?> _direct(
    Uri uri,
    Directory dir,
    void Function(double?) onProgress,
    bool Function() cancelled,
    String? referer,
    String? nameHint,
  ) async {
    final id = uri.toString().hashCode.toUnsigned(32).toRadixString(16);
    final file = File('${dir.path}/link_$id.mp4');
    var name = 'video.mp4';
    final seg = uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
    if (seg != null) {
      try {
        final d = Uri.decodeComponent(seg);
        if (d.contains('.')) name = d;
      } catch (_) {}
    }
    if (nameHint != null && nameHint.trim().isNotEmpty) {
      name = '${nameHint.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim()}.mp4';
    }
    if (await file.exists() && await file.length() > 0) return (path: file.path, name: name);

    final client = http.Client();
    final part = File('${file.path}.part');
    try {
      // روابط يوتيوب المباشرة (googlevideo) تُحمَّل على دفعات لتجنّب بطء/رفض الاتصال الطويل
      if (uri.host.toLowerCase().endsWith('googlevideo.com')) {
        final got = await _chunked(client, uri, part, onProgress, cancelled);
        if (got < 0) {
          if (await part.exists()) await part.delete();
          return null;
        }
        if (got < 1024) {
          if (await part.exists()) await part.delete();
          throw TranslateException('الملف الذي تم تحميله فارغ أو غير صالح.');
        }
        await part.rename(file.path);
        return (path: file.path, name: name);
      }
      final req = http.Request('GET', uri)..headers['User-Agent'] = _ua;
      if (referer != null && referer.isNotEmpty) req.headers['Referer'] = referer;
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw TranslateException('تعذّر تحميل الرابط (رمز ${resp.statusCode}). تأكد أنه رابط مباشر لملف فيديو.');
      }
      final ct = (resp.headers['content-type'] ?? '').toLowerCase();
      if (ct.contains('text/html') || ct.contains('json')) {
        throw TranslateException(
            'هذا الرابط صفحة ويب وليس ملف فيديو مباشرًا. استخدم رابط يوتيوب أو رابطًا ينتهي بـ .mp4 مثلًا.');
      }
      if (ct.contains('mpegurl')) {
        throw TranslateException('روابط البث المباشر (m3u8) غير مدعومة.');
      }
      final total = resp.contentLength;
      final sink = part.openWrite();
      var got = 0;
      var aborted = false;
      try {
        await for (final chunk in resp.stream) {
          if (cancelled()) {
            aborted = true;
            break;
          }
          sink.add(chunk);
          got += chunk.length;
          onProgress(total != null && total > 0 ? got / total : null);
        }
      } finally {
        await sink.close();
      }
      if (aborted) {
        if (await part.exists()) await part.delete();
        return null;
      }
      if (got < 1024) {
        if (await part.exists()) await part.delete();
        throw TranslateException('الملف الذي تم تحميله فارغ أو غير صالح.');
      }
      await part.rename(file.path);
      return (path: file.path, name: name);
    } catch (_) {
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close();
    }
  }

  /// يحمّل الملف على دفعات (Range). يرجع عدد البايتات، أو -1 عند الإلغاء.
  Future<int> _chunked(
    http.Client client,
    Uri uri,
    File part,
    void Function(double?) onProgress,
    bool Function() cancelled,
  ) async {
    const chunk = 9 * 1024 * 1024;
    var start = 0;
    int? total;
    final sink = part.openWrite();
    try {
      while (total == null || start < total) {
        if (cancelled()) return -1;
        final req = http.Request('GET', uri)
          ..headers['User-Agent'] = _ua
          ..headers['Range'] = 'bytes=$start-${start + chunk - 1}';
        final resp = await client.send(req).timeout(const Duration(seconds: 30));
        if (resp.statusCode == 416) break;
        if (resp.statusCode != 200 && resp.statusCode != 206) {
          throw TranslateException('تعذّر تحميل الرابط (رمز ${resp.statusCode}). قد يكون الرابط انتهت صلاحيته، استخرجه من جديد.');
        }
        final cr = resp.headers['content-range'];
        if (cr != null && cr.contains('/')) {
          total ??= int.tryParse(cr.split('/').last);
        } else if (resp.statusCode == 200) {
          total ??= resp.contentLength;
        }
        var got = 0;
        await for (final c in resp.stream) {
          if (cancelled()) return -1;
          sink.add(c);
          got += c.length;
          start += c.length;
          onProgress(total != null && total > 0 ? start / total : null);
        }
        if (resp.statusCode == 200 || got == 0) break;
      }
    } finally {
      await sink.close();
    }
    return start;
  }

  Future<Downloaded?> _youtube(
    String url,
    Directory dir,
    void Function(double?) onProgress,
    bool Function() cancelled,
  ) async {
    final yt = YoutubeExplode();
    File? part;
    try {
      onProgress(null);
      final video = await yt.videos.get(url);
      final file = File('${dir.path}/yt_${video.id.value}.mp4');
      final name = '${video.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim()}.mp4';
      if (await file.exists() && await file.length() > 0) return (path: file.path, name: name);

      final manifest = await yt.videos.streamsClient.getManifest(video.id);
      if (manifest.muxed.isEmpty) {
        throw TranslateException('لا توجد نسخة قابلة للتحميل لهذا الفيديو.');
      }
      final info = manifest.muxed.withHighestBitrate();
      final total = info.size.totalBytes;
      part = File('${file.path}.part');
      final sink = part.openWrite();
      var got = 0;
      var aborted = false;
      try {
        await for (final chunk in yt.videos.streamsClient.get(info)) {
          if (cancelled()) {
            aborted = true;
            break;
          }
          sink.add(chunk);
          got += chunk.length;
          onProgress(total > 0 ? got / total : null);
        }
      } finally {
        await sink.close();
      }
      if (aborted) {
        if (await part.exists()) await part.delete();
        return null;
      }
      await part.rename(file.path);
      return (path: file.path, name: name);
    } on YoutubeExplodeException catch (e) {
      try {
        if (part != null && await part.exists()) await part.delete();
      } catch (_) {}
      throw TranslateException('تعذّر جلب الفيديو من يوتيوب: ${e.message}');
    } catch (_) {
      try {
        if (part != null && await part.exists()) await part.delete();
      } catch (_) {}
      rethrow;
    } finally {
      yt.close();
    }
  }
}


typedef Quality = ({String label, String url});

/// يقرأ صفحة ويب (أو رابط يوتيوب) ويستخرج رابط الفيديو الرئيسي بكل جوداته المتاحة.
class _Cand {
  _Cand(this.url, this.tier, this.order, {this.q, this.explicit = false});
  final String url;
  int tier;
  final int order;
  int? q;
  bool explicit;
}

class LinkExtractor {
  // الأولوية (الأقل = الأفضل): 0 وسم og:video | 1 contentUrl | 2 وسم video/source أو كائن JSON فيه جودة |
  // 3 مشغّل يوتيوب مضمّن | 4 أي رابط ملف فيديو في الصفحة | +10 داخل iframe | +20 يبدو إعلانًا/معاينة.
  static final _metaRe = RegExp(
      r'''<meta[^>]+(?:property|name)=["'](?:og:video(?::secure_url|:url)?|twitter:player:stream)["'][^>]*>''',
      caseSensitive: false);
  static final _contentRe = RegExp(r'''content=["']([^"']+)["']''', caseSensitive: false);
  static final _tagRe = RegExp(r'<(?:video|source)\b[^>]*>', caseSensitive: false);
  static final _srcAttr = RegExp(r'''\b(?:src|data-src)=["']([^"']+)["']''', caseSensitive: false);
  static final _qAttr = RegExp(
      r'''\b(?:size|res|label|title|data-res|data-quality|data-label|quality|height)=["']([^"']+)["']''',
      caseSensitive: false);
  static final _objRe = RegExp(r'\{[^{}]{0,800}\}');
  static final _jqRe = RegExp(
      r'''["'](?:label|quality|res|resolution|height)["']?\s*:\s*["']?([0-9]{3,4}p?|[0-9]{3,5}x[0-9]{3,4}|[A-Za-z0-9 ]{2,6})''',
      caseSensitive: false);
  static final _ldRe = RegExp(r'''"contentUrl"\s*:\s*"([^"]+)"''', caseSensitive: false);
  static final _fileRe = RegExp(
      r'''https?://[^"'\s<>\\]+?\.(?:mp4|webm|mkv|mov|m4v)(?![A-Za-z0-9_])(?:\?[^"'\s<>\\]*)?''',
      caseSensitive: false);
  static final _m3u8Re = RegExp(r'''https?://[^"'\s<>\\]+?\.m3u8''', caseSensitive: false);
  static final _iframeRe = RegExp(r'''<iframe[^>]+?src=["']([^"']+)["']''', caseSensitive: false);
  static final _extRe = RegExp(r'\.(?:mp4|webm|mkv|mov|m4v)(?![A-Za-z0-9_])', caseSensitive: false);
  static final _junkRe = RegExp(
      r'(preview|trailer|sprite|thumb|teaser|banner|promo|advert|/ads?/|[_\-.]ads?[_\-./]|intro|sample)',
      caseSensitive: false);
  static final _titleMetaRe =
      RegExp(r'''<meta[^>]+property=["']og:title["'][^>]*>''', caseSensitive: false);
  static final _titleTagRe = RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false);

  static int? _okQ(int h) => (h >= 144 && h <= 4320) ? h : null;

  static int? _qualityOf(String s) {
    final t = s.toLowerCase().trim();
    var m = RegExp(r'(\d{3,4})\s*p(?![a-z])').firstMatch(t);
    if (m != null) return _okQ(int.parse(m.group(1)!));
    m = RegExp(r'\d{3,5}\s*x\s*(\d{3,4})').firstMatch(t);
    if (m != null) return _okQ(int.parse(m.group(1)!));
    if (RegExp(r'^\d{3,4}$').hasMatch(t)) {
      final n = int.parse(t);
      return const [144, 240, 360, 480, 540, 576, 720, 1080, 1440, 2160, 4320].contains(n) ? n : null;
    }
    if (t == '4k' || t == 'uhd') return 2160;
    if (t == 'fhd' || t == 'full hd') return 1080;
    if (t == 'hd') return 720;
    if (t == 'sd') return 480;
    return null;
  }

  static int? _urlQ(String url) {
    final a = _qualityOf(url);
    if (a != null) return a;
    final m = RegExp(r'[_\-/](144|240|360|480|720|1080|1440|2160)(?=[_\-./?])').firstMatch(url);
    return m == null ? null : int.parse(m.group(1)!);
  }

  static String _norm(String url) => url
      .toLowerCase()
      .replaceAll(RegExp(r'\d{3,4}p(?![a-z])'), 'Q')
      .replaceAll(RegExp(r'\d{3,5}x\d{3,4}'), 'Q')
      .replaceAll(RegExp(r'[_\-/](144|240|360|480|720|1080|1440|2160)(?=[_\-./?])'), '/Q');

  Future<String> _get(Uri u, {String? referer}) async {
    final r = await http.get(u, headers: {
      'User-Agent': _ua,
      'Accept-Language': 'en-US,en;q=0.8,ar;q=0.6',
      if (referer != null) 'Referer': referer,
    }).timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) {
      throw TranslateException('تعذّر فتح الصفحة (رمز ${r.statusCode}).');
    }
    return utf8
        .decode(r.bodyBytes, allowMalformed: true)
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u002F', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&');
  }

  String? _youtubeEmbed(Uri u) {
    if (!_isYoutube(u)) return null;
    final segs = u.pathSegments;
    final i = segs.indexOf('embed');
    if (i >= 0 && i + 1 < segs.length) return 'https://youtu.be/${segs[i + 1]}';
    if (u.host == 'youtu.be' || u.path == '/watch') return u.toString();
    return null;
  }

  /// حجم الملف من الترويسات فقط (بدون تحميله) لاختيار الأكبر عند التعادل.
  Future<int> _size(String url, String referer) async {
    final c = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers['User-Agent'] = _ua
        ..headers['Referer'] = referer
        ..headers['Range'] = 'bytes=0-0';
      final r = await c.send(req).timeout(const Duration(seconds: 8));
      final cr = r.headers['content-range'];
      if (cr != null && cr.contains('/')) return int.tryParse(cr.split('/').last) ?? 0;
      return r.contentLength ?? 0;
    } catch (_) {
      return 0;
    } finally {
      c.close();
    }
  }

  String? _titleOf(String html) {
    String? t;
    final m = _titleMetaRe.firstMatch(html);
    if (m != null) t = _contentRe.firstMatch(m.group(0)!)?.group(1);
    t ??= _titleTagRe.firstMatch(html)?.group(1);
    t = t?.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t == null || t.isEmpty) return null;
    return t.length > 80 ? t.substring(0, 80) : t;
  }

  void _scan(String html, Uri base, Map<String, _Cand> out, Set<String> hls, List<Uri> frames, int bump) {
    var n = out.length;
    void add(String? raw, int tier, {bool anyExt = false, int? q, bool explicit = false}) {
      if (raw == null) return;
      final v = raw.trim();
      if (v.isEmpty || v.startsWith('data:') || v.startsWith('blob:')) return;
      final u = base.resolve(v);
      if (u.scheme != 'http' && u.scheme != 'https') return;
      String url;
      final yt = _youtubeEmbed(u);
      if (yt != null) {
        url = yt;
      } else {
        final low = u.toString().toLowerCase();
        if (low.contains('.m3u8')) {
          hls.add(u.toString());
          return;
        }
        if (!anyExt && !_extRe.hasMatch(low)) return;
        url = u.toString();
      }
      var t = tier + bump;
      if (_junkRe.hasMatch(url)) t += 20;
      final ex = out[url];
      if (ex == null) {
        out[url] = _Cand(url, t, n++, q: q ?? _urlQ(url), explicit: explicit);
      } else {
        if (t < ex.tier) ex.tier = t;
        if (q != null) {
          ex.q = q;
          ex.explicit = ex.explicit || explicit;
        }
      }
    }

    for (final m in _metaRe.allMatches(html)) {
      add(_contentRe.firstMatch(m.group(0)!)?.group(1), 0);
    }
    for (final m in _ldRe.allMatches(html)) {
      add(m.group(1), 1, anyExt: true);
    }
    for (final m in _tagRe.allMatches(html)) {
      final tag = m.group(0)!;
      final ql = _qAttr.firstMatch(tag)?.group(1);
      final q = ql == null ? null : _qualityOf(ql);
      add(_srcAttr.firstMatch(tag)?.group(1), 2, anyExt: true, q: q, explicit: q != null);
    }
    for (final m in _objRe.allMatches(html)) {
      final o = m.group(0)!;
      final f = _fileRe.firstMatch(o);
      final qm = _jqRe.firstMatch(o);
      if (f == null || qm == null) continue;
      final q = _qualityOf(qm.group(1)!);
      if (q != null) add(f.group(0), 2, q: q, explicit: true);
    }
    for (final m in _iframeRe.allMatches(html)) {
      final v = m.group(1)!.trim();
      if (v.isEmpty || v.startsWith('about:') || v.startsWith('javascript:')) continue;
      final u = base.resolve(v);
      if (u.scheme != 'http' && u.scheme != 'https') continue;
      if (_youtubeEmbed(u) != null) {
        add(v, 3);
      } else {
        frames.add(u);
      }
    }
    for (final m in _fileRe.allMatches(html)) {
      add(m.group(0), 4);
    }
    for (final m in _m3u8Re.allMatches(html)) {
      hls.add(m.group(0)!);
    }
  }

  Future<({String page, String? title, List<Quality> options})> _youtube(String text) async {
    final yt = YoutubeExplode();
    try {
      final video = await yt.videos.get(text);
      final manifest = await yt.videos.streamsClient.getManifest(video.id);
      final list = manifest.muxed.toList()
        ..sort((a, b) => b.videoResolution.height.compareTo(a.videoResolution.height));
      if (list.isEmpty) throw TranslateException('لا توجد نسخة قابلة للتحميل لهذا الفيديو.');
      final seen = <int>{};
      final opts = <Quality>[];
      for (final s in list) {
        final h = s.videoResolution.height;
        if (!seen.add(h)) continue;
        opts.add((label: '${h}p • ${s.size.totalMegaBytes.toStringAsFixed(1)} MB', url: s.url.toString()));
      }
      return (page: text, title: video.title, options: opts);
    } on YoutubeExplodeException catch (e) {
      throw TranslateException('تعذّر جلب الفيديو من يوتيوب: ${e.message}');
    } on SocketException {
      throw TranslateException(_noNet);
    } on http.ClientException {
      throw TranslateException(_noNet);
    } finally {
      yt.close();
    }
  }

  Future<({String page, String? title, List<Quality> options})> extract(String raw) async {
    var text = raw.trim();
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty || !uri.host.contains('.')) {
      throw TranslateException('الرابط غير صحيح. الصق رابط الصفحة كاملًا.');
    }
    if (_isYoutube(uri)) return _youtube(text);

    final found = <String, _Cand>{};
    final hls = <String>{};
    final frames = <Uri>[];
    String? title;
    try {
      final html = await _get(uri);
      title = _titleOf(html);
      _scan(html, uri, found, hls, frames, 0);
      // لا نفحص الـ iframes إلا إذا لم نجد فيديو واضحًا في الصفحة نفسها (تجنبًا لفيديوهات الإعلانات)
      if (!found.values.any((c) => c.tier <= 4)) {
        for (final f in frames.take(3)) {
          try {
            _scan(await _get(f, referer: uri.toString()), f, found, hls, <Uri>[], 10);
          } catch (_) {}
        }
      }
    } on SocketException {
      throw TranslateException(_noNet);
    } on http.ClientException {
      throw TranslateException(_noNet);
    } on TimeoutException {
      throw TranslateException('انتهت مهلة فتح الصفحة.');
    }
    if (found.isEmpty) {
      throw TranslateException(hls.isNotEmpty
          ? 'وجدت الفيديو كبثّ مباشر (m3u8) وهو غير مدعوم حاليًا.'
          : 'لم أجد رابط فيديو مباشر في هذه الصفحة. قد يكون الفيديو يُحمَّل بالجافاسكربت أو يحتاج تسجيل دخول.');
    }
    final list = found.values.toList()
      ..sort((a, b) => a.tier != b.tier ? a.tier.compareTo(b.tier) : a.order.compareTo(b.order));
    final best = list.first;

    // الجودات المتعددة لنفس الفيديو
    var sib = list.where((c) => c.q != null && c.tier == best.tier && (c.explicit || _norm(c.url) == _norm(best.url))).toList();
    if (sib.length > 8) {
      sib = sib.where((c) => _norm(c.url) == _norm(best.url)).toList();
    }
    final byQ = <int, _Cand>{};
    for (final c in sib) {
      byQ.putIfAbsent(c.q!, () => c);
    }
    if (byQ.length >= 2) {
      final qs = byQ.keys.toList()..sort((a, b) => b.compareTo(a));
      return (page: uri.toString(), title: title, options: [for (final q in qs) (label: '${q}p', url: byQ[q]!.url)]);
    }

    // لا جودات متعددة: نختار الأكبر حجمًا عند التعادل
    final top = list.where((c) => c.tier == best.tier).take(6).toList();
    var pick = top.first;
    if (top.length > 1) {
      var bestSize = -1;
      for (final c in top) {
        if (_isYoutube(Uri.parse(c.url))) continue;
        final sz = await _size(c.url, uri.toString());
        if (sz > bestSize) {
          bestSize = sz;
          pick = c;
        }
      }
    }
    return (
      page: uri.toString(),
      title: title,
      options: [(label: pick.q != null ? '${pick.q}p' : 'الجودة الأصلية', url: pick.url)],
    );
  }
}
