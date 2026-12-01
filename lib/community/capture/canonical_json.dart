// 해시용 정규 JSON (contracts/community-ingest/canonical-json.md).
//
// 규칙: object 키 UTF-16 코드 단위 오름차순(재귀), 구분자 `,`·`:` 공백 없음,
// `"` → `\"`, `\` → `\\` 만 이스케이프, 비ASCII 그대로, null 키 생략 없음.
import 'dart:collection';

Object? _sortKeys(Object? value) {
  if (value is Map) {
    final sorted = SplayTreeMap<String, Object?>(
      (a, b) => _compareUtf16(a, b),
    );
    for (final entry in value.entries) {
      sorted[entry.key.toString()] = _sortKeys(entry.value);
    }
    return sorted;
  }
  if (value is List) return value.map(_sortKeys).toList(growable: false);
  return value;
}

int _compareUtf16(String a, String b) {
  final ac = a.codeUnits;
  final bc = b.codeUnits;
  final n = ac.length < bc.length ? ac.length : bc.length;
  for (var i = 0; i < n; i++) {
    if (ac[i] != bc[i]) return ac[i] - bc[i];
  }
  return ac.length - bc.length;
}

String _escape(String s) {
  StringBuffer? out;
  var start = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final String replacement;
    if (c == 0x22) {
      replacement = r'\"';
    } else if (c == 0x5c) {
      replacement = r'\\';
    } else if (c >= 0xd800 && c <= 0xdfff) {
      if (c <= 0xdbff && i + 1 < s.length) {
        final next = s.codeUnitAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          i++;
          continue;
        }
      }
      // String.runes replaced unpaired UTF-16 units with U+FFFD.
      replacement = '\uFFFD';
    } else {
      continue;
    }
    (out ??= StringBuffer())
      ..write(s.substring(start, i))
      ..write(replacement);
    start = i + 1;
  }
  if (out == null) return s;
  out.write(s.substring(start));
  return out.toString();
}

String _encode(Object? value) {
  if (value == null) return 'null';
  if (value is String) return '"${_escape(value)}"';
  if (value is int) return value.toString();
  if (value is Map) {
    final parts = <String>[];
    for (final entry in value.entries) {
      parts.add('"${_escape(entry.key.toString())}":${_encode(entry.value)}');
    }
    return '{${parts.join(',')}}';
  }
  if (value is List) {
    return '[${value.map(_encode).join(',')}]';
  }
  throw ArgumentError('canonical JSON 에는 object/string/정수/null 만 쓸 수 있다: $value');
}

/// 정규 JSON 문자열.
String canonicalJson(Object? value) => _encode(_sortKeys(value));
