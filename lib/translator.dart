import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// مفتاح API المدمج في التطبيق (Groq). لتغييره عدّل القيمة أدناه ثم أعد البناء.
const kDefaultApiKey = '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';

/// طول المقطع الصوتي الذي يُترجم في كل طلب (بالثواني).
const kChunkSec = 300;

/// نماذج Gemini بالترتيب: إن لم يتوفر الأول يجرّب التالي تلقائيًا.
const _models = [
  'gemini-3.8-flash',
  'gemini-3.6-flash',
  'gemini-3.5-flash',
  'gemini-2.5-flash',
];

typedef _Seg = ({double s, double e, String t});

class Lang {
  const Lang(this.code, this.name, this.native, this.rtl);
  final String code, name, native;
  final bool rtl;
}

const kLangs = <Lang>[
  Lang('ar', 'Arabic', 'العربية', true),
  Lang('en', 'English', 'English', false),
  Lang('fr', 'French', 'Français', false),
  Lang('es', 'Spanish', 'Español', false),
  Lang('de', 'German', 'Deutsch', false),
  Lang('tr', 'Turkish', 'Türkçe', false),
  Lang('ru', 'Russian', 'Русский', false),
  Lang('it', 'Italian', 'Italiano', false),
  Lang('pt', 'Portuguese', 'Português', false),
  Lang('hi', 'Hindi', 'हिन्दी', false),
  Lang('ja', 'Japanese', '日本語', false),
  Lang('ko', 'Korean', '한국어', false),
  Lang('zh', 'Simplified Chinese', '中文', false),
  Lang('id', 'Indonesian', 'Bahasa Indonesia', false),
  Lang('fa', 'Persian', 'فارسی', true),
  Lang('ur', 'Urdu', 'اردو', true),
];

class Cue {
  Cue(this.s, this.e, this.t);
  double s, e;
  String t;

  Map<String, dynamic> toJson() => {'s': s, 'e': e, 't': t};
  factory Cue.fromJson(Map<String, dynamic> j) =>
      Cue((j['s'] as num).toDouble(), (j['e'] as num).toDouble(), j['t'] as String);
}

class TranslateException implements Exception {
  TranslateException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// ترجمة محفوظة لفيديو (ملف JSON داخل مجلد التطبيق).
class TrData {
  TrData({
    required this.cues,
    required this.done,
    required this.total,
    this.name,
    this.path,
    this.lang,
    this.kind,
  });
  final List<Cue> cues;
  final int done;
  final double total;
  final String? name, path, lang, kind;

  /// الترجمة المستوردة تُعدّ مكتملة دائمًا؛ والمترجمة تكتمل عند تغطية كل مدة الفيديو.
  bool get complete => kind == 'imported' || (total > 0 && done * kChunkSec >= total);
}

/// قراءة/كتابة ملفات الترجمة المحفوظة (يستعملها المشغّل والطابور وشاشة السجل).
class TrCache {
  static String baseOf(String path) {
    var base = path.split('/').last.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_');
    if (base.length > 40) base = base.substring(0, 40);
    return base;
  }

  /// معرّف الفيديو (اسم مختصر + الحجم)، ويلزم وجود الملف.
  static Future<String> idOf(String path) async => '${baseOf(path)}_${await File(path).length()}';

  static Future<File> file(String path, String langCode, {bool imported = false}) async {
    final docs = await getApplicationDocumentsDirectory();
    final id = await idOf(path);
    return File(imported ? '${docs.path}/imp_$id.json' : '${docs.path}/tr_${id}_${langCode}_$kChunkSec.json');
  }

  static Future<TrData?> read(File f) async {
    try {
      if (!await f.exists()) return null;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return TrData(
        cues: (m['cues'] as List).map((e) => Cue.fromJson(e as Map<String, dynamic>)).toList(),
        done: (m['done'] as num).toInt(),
        total: (m['total'] as num).toDouble(),
        name: m['name'] as String?,
        path: m['path'] as String?,
        lang: m['lang'] as String?,
        kind: m['kind'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(
    File f, {
    required List<Cue> cues,
    required int done,
    required double total,
    String? name,
    String? path,
    String? lang,
    String kind = 'translated',
  }) {
    return f.writeAsString(jsonEncode({
      'total': total,
      'done': done,
      'cues': cues.map((c) => c.toJson()).toList(),
      'name': name,
      'path': path,
      'lang': lang,
      'kind': kind,
      'ts': DateTime.now().millisecondsSinceEpoch,
    }));
  }
}

String _p(int v, [int w = 2]) => v.toString().padLeft(w, '0');

String _ts(double sec) {
  final ms = (sec * 1000).round();
  return '${_p(ms ~/ 3600000)}:${_p((ms ~/ 60000) % 60)}:${_p((ms ~/ 1000) % 60)},${_p(ms % 1000, 3)}';
}

/// يبني ملف SRT من المقاطع؛ للغات RTL تُضاف علامات اتجاه لضبط علامات الترقيم.
String buildSrt(List<Cue> input, bool rtl) {
  final cues = [...input]..sort((a, b) => a.s.compareTo(b.s));
  final sb = StringBuffer();
  var idx = 1;
  for (var i = 0; i < cues.length; i++) {
    final c = cues[i];
    var end = c.e;
    if (i + 1 < cues.length && end > cues[i + 1].s) end = cues[i + 1].s;
    if (end - c.s < 0.3) end = c.s + 0.3;
    final lines = c.t
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .map((l) => rtl ? '\u200F$l\u200F' : l);
    sb
      ..writeln(idx++)
      ..writeln('${_ts(c.s)} --> ${_ts(end)}')
      ..writeln(lines.join('\n'))
      ..writeln();
  }
  return sb.toString();
}

class Translator {
  Translator(this.apiKey);
  final String apiKey;
  final http.Client _client = http.Client();
  static const _ch = MethodChannel('audio_extractor');
  static int _modelIdx = 0;

  /// ملفات الترجمة الجاري العمل عليها الآن (تمنع ترجمة الفيديو نفسه مرتين في وقت واحد).
  static final Set<String> _busy = {};

  void close() => _client.close();

  /// يستخرج الصوت مقطعًا مقطعًا ويترجمه عبر Gemini، ويحفظ التقدم لاستكماله لاحقًا.
  Future<void> run({
    required String path,
    required Lang lang,
    required bool Function() cancelled,
    required void Function(List<Cue> cues, int done, int total) onProgress,
    String? name,
  }) async {
    final tmp = await getTemporaryDirectory();
    final cache = await TrCache.file(path, lang.code);

    final cues = <Cue>[];
    var done = 0;
    var total = 0.0;
    if (await cache.exists()) {
      try {
        final m = jsonDecode(await cache.readAsString()) as Map<String, dynamic>;
        done = m['done'] as int;
        total = (m['total'] as num).toDouble();
        cues.addAll((m['cues'] as List).map((e) => Cue.fromJson(e as Map<String, dynamic>)));
      } catch (_) {
        cues.clear();
        done = 0;
        total = 0;
      }
    }
    int chunks() => total > 0 ? (total / kChunkSec).ceil() : 0;
    if (done > 0) onProgress(List.of(cues), done, chunks());

    if (!_busy.add(cache.path)) {
      throw TranslateException('هذا الفيديو قيد الترجمة بالفعل (في الطابور أو في شاشة أخرى).');
    }
    final wavPath = '${tmp.path}/vt_chunk_${cache.path.hashCode.abs()}.wav';
    try {
      while (true) {
        if (cancelled()) return;
        if (total > 0 && done * kChunkSec >= total) break;
        final start = done * kChunkSec.toDouble();

        try {
          final t = await _ch.invokeMethod<double>('extract', {
            'path': path,
            'start': start,
            'len': kChunkSec.toDouble(),
            'out': wavPath,
          });
          if (t != null && t > 0) total = t;
        } on PlatformException catch (e) {
          if (e.code == 'NO_AUDIO') {
            throw TranslateException('هذا الفيديو لا يحتوي على مسار صوت.');
          }
          throw TranslateException(
              'تعذّر قراءة الصوت من الفيديو (${e.message ?? e.code}). قد يكون ترميز الصوت غير مدعوم على جهازك.');
        }
        if (cancelled()) return;

        final bytes = await File(wavPath).readAsBytes();
        final hasAudio = bytes.length > 44 + 32000; // أكثر من ثانية
        if (!hasAudio && total <= 0) break;
        if (hasAudio) {
          final list = await _transcribe(bytes, lang);
          if (cancelled()) return;
          for (final c in list) {
            cues.add(Cue(c.s + start, c.e + start, c.t));
          }
        }
        done++;
        cues.sort((a, b) => a.s.compareTo(b.s));
        await TrCache.write(
          cache,
          cues: cues,
          done: done,
          total: total,
          name: name ?? path.split('/').last,
          path: path,
          lang: lang.code,
        );
        onProgress(List.of(cues), done, chunks());
      }
    } finally {
      _busy.remove(cache.path);
      try {
        final f = File(wavPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<List<Cue>> _transcribe(Uint8List wav, Lang lang) async {
    if (apiKey.startsWith('gsk_')) return _groqTranscribe(wav, lang);
    final prompt = 'You are a professional subtitle translator. Listen to this audio, which is a part of a '
        'video\'s soundtrack. Transcribe all spoken dialogue and sung lyrics, and translate them into '
        '${lang.name}. Return a JSON array of subtitle cues in chronological order. Each cue has: '
        '"start" and "end" (time from the beginning of THIS audio, format MM:SS.s), and "text" '
        '(the translation in ${lang.name}: natural, faithful to the meaning, at most two short lines). '
        'Each cue should last between 1 and 7 seconds. Do not describe sounds or music. Do not include the '
        'original language text. If there is no speech, return an empty array.';
    final body = jsonEncode({
      'contents': [
        {
          'parts': [
            {'text': prompt},
            {
              'inlineData': {'mimeType': 'audio/wav', 'data': base64Encode(wav)}
            },
          ]
        }
      ],
      'generationConfig': {
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'ARRAY',
          'items': {
            'type': 'OBJECT',
            'properties': {
              'start': {'type': 'STRING'},
              'end': {'type': 'STRING'},
              'text': {'type': 'STRING'},
            },
            'required': ['start', 'end', 'text'],
          },
        },
      },
    });
    return _parse(await _generate(body));
  }

  /// مفاتيح AIza تعمل مع Gemini API، ومفاتيح AQ. (Vertex AI express) تعمل مع aiplatform.
  late bool _vertex = !apiKey.startsWith('AIza');

  Uri _url(String model) => Uri.parse(_vertex
      ? 'https://aiplatform.googleapis.com/v1/publishers/google/models/$model:generateContent'
      : 'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent');

  Future<String> _generate(String body) async {
    String? lastErr;
    var quota = false;
    for (var round = 0; round < 2; round++) {
      String? keyErr;
      models:
      for (var mi = _modelIdx; mi < _models.length; mi++) {
        for (var attempt = 0; attempt < 3; attempt++) {
          http.Response r;
          try {
            r = await _client
                .post(
                  _url(_models[mi]),
                  headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
                  body: body,
                )
                .timeout(const Duration(minutes: 5));
          } on SocketException {
            throw TranslateException('لا يوجد اتصال بالإنترنت. تحقق من الشبكة ثم أعد المحاولة.');
          } on http.ClientException {
            throw TranslateException('لا يوجد اتصال بالإنترنت. تحقق من الشبكة ثم أعد المحاولة.');
          } on TimeoutException {
            lastErr = 'انتهت مهلة الاتصال بالخدمة.';
            continue;
          }

          if (r.statusCode == 200) {
            _modelIdx = mi;
            return _extractText(r.body);
          }
          final msg = _errMsg(r.body);
          final low = msg.toLowerCase();
          lastErr = '(${r.statusCode}) $msg';
          quota = r.statusCode == 429;
          if (r.statusCode == 429 || r.statusCode >= 500) {
            if (attempt < 2) {
              await Future.delayed(Duration(seconds: 6 + attempt * 10));
              continue;
            }
            break; // جرّب النموذج التالي
          }
          if (r.statusCode == 404 || ((r.statusCode == 400 || r.statusCode == 403) && low.contains('model') && !low.contains('api key'))) {
            break; // النموذج غير متاح لهذا المفتاح
          }
          if (r.statusCode == 401 || r.statusCode == 403 || low.contains('api key') || low.contains('api_key')) {
            keyErr = lastErr;
            break models;
          }
          throw TranslateException('خطأ من الخدمة $lastErr');
        }
      }
      if (keyErr == null) break;
      if (round == 0) {
        // قد يكون المفتاح من النوع الآخر: بدّل نقطة الاتصال وأعد المحاولة
        _vertex = !_vertex;
        _modelIdx = 0;
        continue;
      }
      throw TranslateException('مفتاح API غير صالح أو غير مفعّل.\n$keyErr');
    }
    if (quota) {
      throw TranslateException('تم تجاوز حدّ الاستخدام المسموح لمفتاح API. انتظر قليلًا ثم اضغط إعادة المحاولة.');
    }
    throw TranslateException('فشلت الترجمة: ${lastErr ?? 'خطأ غير معروف'}');
  }


  // ───────────── Groq: Whisper (تفريغ الصوت) + Llama (الترجمة) ─────────────
  static const _whisperModels = ['whisper-large-v3', 'whisper-large-v3-turbo'];
  static const _chatModels = ['llama-3.3-70b-versatile', 'openai/gpt-oss-120b', 'llama-3.1-8b-instant'];
  static const _groq = 'https://api.groq.com/openai/v1';
  static const _noNet = 'لا يوجد اتصال بالإنترنت. تحقق من الشبكة ثم أعد المحاولة.';
  int _chatIdx = 0;

  String _utf(http.Response r) => utf8.decode(r.bodyBytes, allowMalformed: true);

  TranslateException _groqError(int code, String msg) {
    if (code == 401) return TranslateException('مفتاح Groq غير صالح أو منتهي.\n($msg)');
    if (code == 413) return TranslateException('مقطع الصوت أكبر من المسموح به لدى Groq.');
    if (code == 429) {
      return TranslateException(
          'تم تجاوز حدّ الاستخدام المجاني لدى Groq. انتظر قليلًا (أو إلى الغد إن كان الحد اليومي) ثم اضغط إعادة المحاولة.\n($msg)');
    }
    return TranslateException('خطأ من الخدمة ($code): $msg');
  }

  /// يرسل الطلب مع إعادة المحاولة عند 429 و 5xx وانقطاع المهلة.
  Future<http.Response> _groqSend(Future<http.Response> Function() send) async {
    for (var attempt = 0;; attempt++) {
      http.Response r;
      try {
        r = await send().timeout(const Duration(minutes: 5));
      } on SocketException {
        throw TranslateException(_noNet);
      } on http.ClientException {
        throw TranslateException(_noNet);
      } on TimeoutException {
        if (attempt >= 2) throw TranslateException('انتهت مهلة الاتصال بالخدمة.');
        continue;
      }
      if ((r.statusCode == 429 || r.statusCode >= 500) && attempt < 4) {
        final ra = int.tryParse(r.headers['retry-after'] ?? '') ?? (8 + attempt * 8);
        await Future.delayed(Duration(seconds: ra.clamp(2, 60).toInt()));
        continue;
      }
      return r;
    }
  }

  Future<List<Cue>> _groqTranscribe(Uint8List wav, Lang lang) async {
    final segs = await _whisper(wav);
    final out = <Cue>[];
    for (var i = 0; i < segs.length; i += 40) {
      final end = i + 40 < segs.length ? i + 40 : segs.length;
      final batch = segs.sublist(i, end);
      final tr = await _translateBatch(batch.map((x) => x.t).toList(), lang);
      for (var j = 0; j < batch.length; j++) {
        final t = tr[j].trim();
        if (t.isEmpty) continue;
        final b = batch[j];
        out.add(Cue(b.s, b.e > b.s ? b.e : b.s + 2, t));
      }
    }
    return out;
  }

  Future<List<_Seg>> _whisper(Uint8List wav) async {
    int? lastCode;
    var lastMsg = '';
    for (final model in _whisperModels) {
      final r = await _groqSend(() async {
        final req = http.MultipartRequest('POST', Uri.parse('$_groq/audio/transcriptions'))
          ..headers['Authorization'] = 'Bearer $apiKey'
          ..fields['model'] = model
          ..fields['response_format'] = 'verbose_json'
          ..fields['temperature'] = '0'
          ..files.add(http.MultipartFile.fromBytes('file', wav, filename: 'chunk.wav'));
        return http.Response.fromStream(await _client.send(req));
      });
      final body = _utf(r);
      if (r.statusCode == 200) {
        final m = jsonDecode(body) as Map<String, dynamic>;
        final out = <_Seg>[];
        for (final x in (m['segments'] as List? ?? const [])) {
          if (x is! Map) continue;
          final t = (x['text'] ?? '').toString().trim();
          final ns = (x['no_speech_prob'] as num?)?.toDouble() ?? 0;
          if (t.isEmpty || ns > 0.8) continue;
          out.add((s: (x['start'] as num).toDouble(), e: (x['end'] as num).toDouble(), t: t));
        }
        return out;
      }
      lastCode = r.statusCode;
      lastMsg = _errMsg(body);
      if (r.statusCode == 401) throw _groqError(401, lastMsg);
      // 404 / 429 / 400: جرّب النموذج التالي
    }
    throw _groqError(lastCode ?? 0, lastMsg);
  }

  List<String>? _chatList;

  /// يجلب نماذج المحادثة المتاحة فعليًا لمفتاح Groq (بدل الاعتماد على أسماء ثابتة قد تُحذف).
  Future<List<String>> _availableChatModels() async {
    if (_chatList != null) return _chatList!;
    final out = <String>[];
    try {
      final r = await _client
          .get(Uri.parse('$_groq/models'), headers: {'Authorization': 'Bearer $apiKey'})
          .timeout(const Duration(seconds: 20));
      if (r.statusCode == 200) {
        final data = (jsonDecode(_utf(r))['data'] as List?) ?? const [];
        for (final m in data) {
          if (m is! Map) continue;
          final id = (m['id'] ?? '').toString();
          if (id.isEmpty || m['active'] == false) continue;
          if (RegExp(r'whisper|guard|tts|playai|orpheus|embed|safeguard|compound', caseSensitive: false)
              .hasMatch(id)) {
            continue;
          }
          out.add(id);
        }
      }
    } catch (_) {}
    const prefs = ['llama-3.3-70b', 'gpt-oss-120b', 'llama-4', 'kimi', 'qwen', 'gpt-oss-20b', 'llama-3.1-8b'];
    int rank(String id) {
      final l = id.toLowerCase();
      for (var i = 0; i < prefs.length; i++) {
        if (l.contains(prefs[i])) return i;
      }
      return prefs.length;
    }

    out.sort((a, b) => rank(a).compareTo(rank(b)));
    _chatList = out.isNotEmpty ? out.take(6).toList() : List.of(_chatModels);
    return _chatList!;
  }

  Future<http.Response> _chat(String model, String system, String user, {required bool json}) {
    return _groqSend(() => _client.post(
          Uri.parse('$_groq/chat/completions'),
          headers: {'Authorization': 'Bearer $apiKey', 'Content-Type': 'application/json'},
          body: jsonEncode({
            'model': model,
            'temperature': 0.2,
            if (json) 'response_format': {'type': 'json_object'},
            'messages': [
              {'role': 'system', 'content': system},
              {'role': 'user', 'content': user},
            ],
          }),
        ));
  }

  Future<List<String>> _translateBatch(List<String> lines, Lang lang) async {
    final input = {for (var i = 0; i < lines.length; i++) '${i + 1}': lines[i]};
    final system = 'You are a professional subtitle translator. The user sends a JSON object whose values are '
        'consecutive lines of speech from a video. Translate every value into ${lang.name}, keeping the same keys. '
        'Translate the meaning naturally, as subtitles; keep each line short; do not merge, skip or reorder lines; '
        'do not add notes. Reply with ONLY the resulting JSON object.';
    final user = jsonEncode(input);
    final models = await _availableChatModels();
    String? rate, other;
    var parseFailed = false;

    for (var k = 0; k < models.length; k++) {
      final mi = (_chatIdx + k) % models.length;
      final model = models[mi];
      var r = await _chat(model, system, user, json: true);
      if (r.statusCode == 400) {
        // بعض النماذج لا تدعم response_format، نعيد المحاولة بدونه
        r = await _chat(model, system, user, json: false);
      }
      final body = _utf(r);
      if (r.statusCode == 200) {
        try {
          final content = (jsonDecode(body)['choices'][0]['message']['content'] ?? '').toString();
          final a = content.indexOf('{');
          final b = content.lastIndexOf('}');
          final m = jsonDecode(content.substring(a, b + 1)) as Map<String, dynamic>;
          _chatIdx = mi;
          return [for (var i = 0; i < lines.length; i++) (m['${i + 1}'] ?? lines[i]).toString()];
        } catch (_) {
          parseFailed = true;
          continue;
        }
      }
      final msg = _errMsg(body);
      if (r.statusCode == 401) throw _groqError(401, msg);
      if (r.statusCode == 429) {
        rate ??= msg;
      } else if (r.statusCode != 404) {
        other ??= '(${r.statusCode}) [$model] $msg';
      }
    }
    if (rate != null) throw _groqError(429, rate);
    if (other != null) throw TranslateException('خطأ من خدمة الترجمة: $other');
    if (parseFailed) throw TranslateException('وصل ردّ غير مفهوم من خدمة الترجمة، أعد المحاولة.');
    throw TranslateException(
        'لا يوجد نموذج ترجمة متاح لمفتاح Groq الحالي. النماذج التي جرّبتها: ${models.join(', ')}');
  }

  String _errMsg(String body) {
    try {
      final m = jsonDecode(body);
      final e = m['error'];
      if (e is Map && e['message'] != null) return e['message'].toString();
    } catch (_) {}
    return body.length > 160 ? body.substring(0, 160) : body;
  }

  String _extractText(String body) {
    try {
      final m = jsonDecode(body) as Map<String, dynamic>;
      final cands = m['candidates'] as List?;
      if (cands == null || cands.isEmpty) return '[]';
      final parts = (cands.first['content']?['parts'] as List?) ?? const [];
      return parts.map((p) => (p['text'] ?? '').toString()).join();
    } catch (_) {
      return '[]';
    }
  }

  List<Cue> _parse(String text) {
    final t = text.replaceAll('```json', '').replaceAll('```', '').trim();
    final a = t.indexOf('[');
    if (a < 0) return [];
    final b = t.lastIndexOf(']');
    List raw;
    try {
      if (b <= a) throw const FormatException();
      raw = jsonDecode(t.substring(a, b + 1)) as List;
    } catch (_) {
      // ردّ مقطوع: نحاول إنقاذ ما اكتمل منه
      final lb = t.lastIndexOf('}');
      if (lb <= a) throw TranslateException('وصل ردّ غير مفهوم من الخدمة، أعد المحاولة.');
      try {
        raw = jsonDecode('${t.substring(a, lb + 1)}]') as List;
      } catch (_) {
        throw TranslateException('وصل ردّ غير مفهوم من الخدمة، أعد المحاولة.');
      }
    }
    final out = <Cue>[];
    for (final m in raw) {
      if (m is! Map) continue;
      final txt = (m['text'] ?? '').toString().trim();
      if (txt.isEmpty) continue;
      final s = _secs(m['start']);
      var e = _secs(m['end']);
      if (e <= s) e = s + 2;
      out.add(Cue(s, e, txt));
    }
    return out;
  }

  double _secs(dynamic v) {
    if (v is num) return v.toDouble();
    var sec = 0.0;
    for (final x in v.toString().trim().split(':')) {
      sec = sec * 60 + (double.tryParse(x.replaceAll(',', '.')) ?? 0);
    }
    return sec;
  }
}
