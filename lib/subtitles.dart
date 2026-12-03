import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'translator.dart';

/// جدول ترميز windows-1256 (للبايتات 0x80..0xFF) لقراءة ملفات SRT العربية القديمة.
const List<int> _cp1256 = <int>[
  0x20AC, 0x067E, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
  0x02C6, 0x2030, 0x0679, 0x2039, 0x0152, 0x0686, 0x0698, 0x0688,
  0x06AF, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
  0x06A9, 0x2122, 0x0691, 0x203A, 0x0153, 0x200C, 0x200D, 0x06BA,
  0x00A0, 0x060C, 0x00A2, 0x00A3, 0x00A4, 0x00A5, 0x00A6, 0x00A7,
  0x00A8, 0x00A9, 0x06BE, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x00AF,
  0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x00B6, 0x00B7,
  0x00B8, 0x00B9, 0x061B, 0x00BB, 0x00BC, 0x00BD, 0x00BE, 0x061F,
  0x06C1, 0x0621, 0x0622, 0x0623, 0x0624, 0x0625, 0x0626, 0x0627,
  0x0628, 0x0629, 0x062A, 0x062B, 0x062C, 0x062D, 0x062E, 0x062F,
  0x0630, 0x0631, 0x0632, 0x0633, 0x0634, 0x0635, 0x0636, 0x00D7,
  0x0637, 0x0638, 0x0639, 0x063A, 0x0640, 0x0641, 0x0642, 0x0643,
  0x00E0, 0x0644, 0x00E2, 0x0645, 0x0646, 0x0647, 0x0648, 0x00E7,
  0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x0649, 0x064A, 0x00EE, 0x00EF,
  0x064B, 0x064C, 0x064D, 0x064E, 0x00F4, 0x064F, 0x0650, 0x00F7,
  0x0651, 0x00F9, 0x0652, 0x00FB, 0x00FC, 0x200E, 0x200F, 0x06D2,
];

/// يحوّل بايتات ملف الترجمة إلى نص: UTF-8 (مع/بدون BOM) أو UTF-16، وإلا windows-1256.
String decodeSubtitleBytes(List<int> input) {
  var b = input;
  if (b.length >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) {
    return utf8.decode(b.sublist(3), allowMalformed: true);
  }
  if (b.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF))) {
    final le = b[0] == 0xFF;
    final units = <int>[];
    for (var i = 2; i + 1 < b.length; i += 2) {
      units.add(le ? (b[i] | (b[i + 1] << 8)) : ((b[i] << 8) | b[i + 1]));
    }
    return String.fromCharCodes(units);
  }
  try {
    return utf8.decode(b);
  } on FormatException {
    return String.fromCharCodes([for (final x in b) x < 0x80 ? x : _cp1256[x - 0x80]]);
  }
}

final RegExp _timeLine = RegExp(
  r'(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[,.](\d{1,3})\s*-->\s*(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[,.](\d{1,3})',
);

double _tm(String? h, String? m, String? s, String? ms) {
  final hh = int.tryParse(h ?? '0') ?? 0;
  final mm = int.tryParse(m ?? '0') ?? 0;
  final ss = int.tryParse(s ?? '0') ?? 0;
  final f = int.tryParse((ms ?? '0').padRight(3, '0')) ?? 0;
  return hh * 3600 + mm * 60 + ss + f / 1000;
}

/// يقرأ ملف SRT أو VTT ويرجع المقاطع مرتبة زمنيًا (فارغة إن لم يجد شيئًا صالحًا).
List<Cue> parseSubtitles(String raw) {
  final text = raw.replaceAll('\uFEFF', '').replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final out = <Cue>[];
  for (final block in text.split(RegExp(r'\n[ \t]*\n'))) {
    final lines = block.split('\n');
    var ti = -1;
    RegExpMatch? m;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].contains('-->')) {
        m = _timeLine.firstMatch(lines[i]);
        if (m != null) {
          ti = i;
          break;
        }
      }
    }
    if (m == null || ti < 0) continue;
    final s = _tm(m.group(1), m.group(2), m.group(3), m.group(4));
    var e = _tm(m.group(5), m.group(6), m.group(7), m.group(8));
    final body = lines
        .sublist(ti + 1)
        .map((l) => l.replaceAll(RegExp(r'<[^>]*>'), '').replaceAll(RegExp(r'\{\\[^}]*\}'), '').trim())
        .where((l) => l.isNotEmpty)
        .join('\n');
    if (body.isEmpty) continue;
    if (e <= s) e = s + 2;
    out.add(Cue(s, e, body));
  }
  out.sort((a, b) => a.s.compareTo(b.s));
  return out;
}

/// يزيح توقيت المقاطع بمقدار [off] ثانية (موجب = تأخير الترجمة، سالب = تقديمها).
List<Cue> shiftCues(List<Cue> src, double off) {
  if (off == 0) return src;
  final out = <Cue>[];
  for (final c in src) {
    final e = c.e + off;
    if (e <= 0.05) continue;
    final s = c.s + off;
    out.add(Cue(s < 0 ? 0.0 : s, e, c.t));
  }
  return out;
}

/// هل أغلب النص المقروء بحروف من اليمين لليسار (عربي/فارسي/عبري)؟
bool looksRtl(List<Cue> cues) {
  var rtl = 0, latin = 0;
  for (final c in cues.take(80)) {
    for (final r in c.t.runes) {
      if ((r >= 0x0590 && r <= 0x08FF) || (r >= 0xFB1D && r <= 0xFEFF)) {
        rtl++;
      } else if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A)) {
        latin++;
      }
    }
  }
  return rtl > latin;
}

String fmtOffset(double v) {
  final s = v.abs().toStringAsFixed(1);
  if (v > 0) return '+$s';
  if (v < 0) return '−$s';
  return s;
}

String fmtBytes(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// يحفظ المقاطع كملف SRT (UTF-8 مع BOM) عبر نافذة الحفظ. يرجع المسار أو null عند الإلغاء.
Future<String?> saveSrtFile(String videoName, List<Cue> cues) async {
  var base = videoName;
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
  if (base.isEmpty) base = 'subtitles';
  final bytes = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode(buildSrt(cues, false))]);
  return FilePicker.platform.saveFile(
    dialogTitle: 'حفظ ملف الترجمة',
    fileName: '$base.srt',
    type: FileType.custom,
    allowedExtensions: ['srt'],
    bytes: bytes,
  );
}
