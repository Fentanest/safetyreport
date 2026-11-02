// Pure GC decoding: no I/O and no coercion/default evidence. SQL failures are
// deliberately left to the transaction owner; malformed data is candidate-local.
library;

import 'dart:convert';

enum GcDecodeKind { valid, missing, malformed, unsupportedLegacy }

class GcDecoded<T> {
  const GcDecoded(this.kind, {this.value, this.reason});
  final GcDecodeKind kind;
  final T? value;
  final String? reason;
}

GcDecoded<Map<String, Object?>> decodeGcObject(String? raw) {
  if (raw == null) return const GcDecoded(GcDecodeKind.missing);
  try {
    final v = strictGcJson(raw);
    if (v is! Map<String, Object?>) {
      return const GcDecoded(GcDecodeKind.malformed, reason: 'object_required');
    }
    return GcDecoded(GcDecodeKind.valid, value: v);
  } on FormatException catch (e) {
    return GcDecoded(GcDecodeKind.malformed, reason: e.message);
  }
}

Map<String, Object?>? gcObject(Object? v) =>
    v is Map<String, Object?> ? v : null;
Object? strictGcJson(String raw) {
  final parser = _StrictJson(raw);
  final value = parser.value(0);
  parser.space();
  if (parser.p != raw.length) throw const FormatException('json_trailing');
  return value;
}

class _StrictJson {
  _StrictJson(this.s);
  final String s;
  int p = 0;
  Never bad() => throw const FormatException('json_malformed_or_duplicate');
  void space() {
    while (p < s.length && [32, 9, 10, 13].contains(s.codeUnitAt(p))) {
      p++;
    }
  }

  String string() {
    final start = p;
    if (p >= s.length || s[p] != '"') bad();
    p++;
    while (p < s.length) {
      final c = s.codeUnitAt(p++);
      if (c == 34) {
        final v = jsonDecode(s.substring(start, p)) as String;
        for (var i = 0; i < v.length; i++) {
          final n = v.codeUnitAt(i);
          if (n == 0) bad();
          if (n >= 0xd800 && n <= 0xdbff) {
            if (++i >= v.length) bad();
            final low = v.codeUnitAt(i);
            if (low < 0xdc00 || low > 0xdfff) bad();
          } else if (n >= 0xdc00 && n <= 0xdfff) {
            bad();
          }
        }
        return v;
      }
      if (c == 92) {
        if (p >= s.length) bad();
        p++;
      }
    }
    bad();
  }

  Object? value(int depth) {
    if (depth > 128) bad();
    space();
    if (p >= s.length) bad();
    if (s[p] == '"') return string();
    if (s[p] == '{') {
      p++;
      space();
      final out = <String, Object?>{};
      if (p < s.length && s[p] == '}') {
        p++;
        return out;
      }
      while (true) {
        space();
        final key = string();
        if (out.containsKey(key)) bad();
        space();
        if (p >= s.length || s[p++] != ':') bad();
        out[key] = value(depth + 1);
        space();
        if (p >= s.length) bad();
        final c = s[p++];
        if (c == '}') return out;
        if (c != ',') bad();
      }
    }
    if (s[p] == '[') {
      p++;
      space();
      final out = <Object?>[];
      if (p < s.length && s[p] == ']') {
        p++;
        return out;
      }
      while (true) {
        out.add(value(depth + 1));
        space();
        if (p >= s.length) bad();
        final c = s[p++];
        if (c == ']') return out;
        if (c != ',') bad();
      }
    }
    final start = p;
    while (p < s.length &&
        ![32, 9, 10, 13, 44, 93, 125].contains(s.codeUnitAt(p))) {
      p++;
    }
    if (start == p) bad();
    final scalar = jsonDecode(s.substring(start, p));
    if (scalar is num && !scalar.isFinite) bad();
    return scalar;
  }
}
