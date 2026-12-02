import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// المفتاح الافتراضي (يمكن تغييره من الإعدادات داخل التطبيق).
const kDefaultApiKey = 'AQ.Ab8RN6J9K_oQuoc4MzKdwGHfhJgROyn1dPp8TLVaav9ZxwQMrw';

/// طول المقطع الصوتي الذي يُترجم في كل طلب (بالثواني).
const kChunkSec = 300;

/// نماذج Gemini بالترتيب: إن لم يتوفر الأول يجرّب التالي تلقائيًا.
const _models = [
  'gemini-3.8-flash',
  'gemini-3.6-flash',
  'gemini-3.5-flash',
  'gemini-2.5-flash',
];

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

  void close() => _client.close();

  /// يستخرج الصوت مقطعًا مقطعًا ويترجمه عبر Gemini، ويحفظ التقدم لاستكماله لاحقًا.
  Future<void> run({
    required String path,
    required Lang lang,
    required bool Function() cancelled,
    required void Function(List<Cue> cues, int done, int total) onProgress,
  }) async {
    final docs = await getApplicationDocumentsDirectory();
    final tmp = await getTemporaryDirectory();
    final size = await File(path).length();
    var base = path.split('/').last.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_');
    if (base.length > 40) base = base.substring(0, 40);
    final cache = File('${docs.path}/tr_${base}_${size}_${lang.code}_$kChunkSec.json');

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

    final wavPath = '${tmp.path}/vt_chunk.wav';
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
        await cache.writeAsString(jsonEncode({
          'total': total,
          'done': done,
          'cues': cues.map((c) => c.toJson()).toList(),
        }));
        onProgress(List.of(cues), done, chunks());
      }
    } finally {
      try {
        final f = File(wavPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<List<Cue>> _transcribe(Uint8List wav, Lang lang) async {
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
      throw TranslateException('مفتاح API غير صالح أو غير مفعّل. عدّله من الإعدادات.\n$keyErr');
    }
    if (quota) {
      throw TranslateException('تم تجاوز حدّ الاستخدام المسموح لمفتاح API. انتظر قليلًا ثم اضغط إعادة المحاولة.');
    }
    throw TranslateException('فشلت الترجمة: ${lastErr ?? 'خطأ غير معروف'}');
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
