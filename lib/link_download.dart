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
      return await _direct(uri, dir, onProgress, cancelled, referer);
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
    if (await file.exists() && await file.length() > 0) return (path: file.path, name: name);

    final client = http.Client();
    final part = File('${file.path}.part');
    try {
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


/// يقرأ صفحة ويب ويستخرج منها روابط الفيديو المباشرة.
class LinkExtractor {
  static final _metaRe = RegExp(
      r'''<meta[^>]+(?:property|name)=["'](?:og:video(?::secure_url|:url)?|twitter:player:stream)["'][^>]*>''',
      caseSensitive: false);
  static final _contentRe = RegExp(r'''content=["']([^"']+)["']''', caseSensitive: false);
  static final _tagSrcRe =
      RegExp(r'''<(?:video|source)[^>]+?(?:src|data-src)=["']([^"']+)["']''', caseSensitive: false);
  static final _ldRe = RegExp(r'''"contentUrl"\s*:\s*"([^"]+)"''', caseSensitive: false);
  static final _fileRe = RegExp(
      r'''https?://[^"'\s<>\\]+?\.(?:mp4|webm|mkv|mov|m4v)(?![A-Za-z0-9_])(?:\?[^"'\s<>\\]*)?''',
      caseSensitive: false);
  static final _m3u8Re = RegExp(r'''https?://[^"'\s<>\\]+?\.m3u8''', caseSensitive: false);
  static final _iframeRe = RegExp(r'''<iframe[^>]+?src=["']([^"']+)["']''', caseSensitive: false);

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
    return null;
  }

  void _scan(String html, Uri base, Set<String> out, Set<String> hls, List<Uri> frames) {
    void add(String? raw) {
      if (raw == null) return;
      final v = raw.trim();
      if (v.isEmpty || v.startsWith('data:') || v.startsWith('blob:')) return;
      final u = base.resolve(v);
      if (u.scheme != 'http' && u.scheme != 'https') return;
      final yt = _youtubeEmbed(u);
      if (yt != null) {
        out.add(yt);
        return;
      }
      final low = u.toString().toLowerCase();
      if (low.contains('.m3u8')) {
        hls.add(u.toString());
        return;
      }
      if (_fileRe.hasMatch(low)) out.add(u.toString());
    }

    for (final m in _metaRe.allMatches(html)) {
      add(_contentRe.firstMatch(m.group(0)!)?.group(1));
    }
    for (final m in _tagSrcRe.allMatches(html)) {
      add(m.group(1));
    }
    for (final m in _ldRe.allMatches(html)) {
      add(m.group(1));
    }
    for (final m in _fileRe.allMatches(html)) {
      add(m.group(0));
    }
    for (final m in _m3u8Re.allMatches(html)) {
      hls.add(m.group(0)!);
    }
    for (final m in _iframeRe.allMatches(html)) {
      final v = m.group(1)!.trim();
      if (v.isEmpty || v.startsWith('about:') || v.startsWith('javascript:')) continue;
      final u = base.resolve(v);
      if (u.scheme != 'http' && u.scheme != 'https') continue;
      final yt = _youtubeEmbed(u);
      if (yt != null) {
        out.add(yt);
      } else {
        frames.add(u);
      }
    }
  }

  Future<({String page, List<String> urls})> extract(String raw) async {
    var text = raw.trim();
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty || !uri.host.contains('.')) {
      throw TranslateException('الرابط غير صحيح. الصق رابط الصفحة كاملًا.');
    }
    final found = <String>{};
    final hls = <String>{};
    final frames = <Uri>[];
    try {
      _scan(await _get(uri), uri, found, hls, frames);
      for (final f in frames.take(3)) {
        try {
          _scan(await _get(f, referer: uri.toString()), f, found, hls, <Uri>[]);
        } catch (_) {}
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
    return (page: uri.toString(), urls: found.take(15).toList());
  }
}
