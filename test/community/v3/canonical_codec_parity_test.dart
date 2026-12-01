import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/canonical_json.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';

// Keep the pre-optimization encoders independent of the production codecs.
String _originalCanonicalV3(Object? value) {
  String quote(String s) {
    final units = s.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final c = units[i];
      if (c == 0) throw const FormatException('canonical_invalid_string');
      if (c >= 0xd800 && c <= 0xdbff) {
        if (++i >= units.length || units[i] < 0xdc00 || units[i] > 0xdfff) {
          throw const FormatException('canonical_invalid_string');
        }
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        throw const FormatException('canonical_invalid_string');
      }
    }
    // Explicit escape table, including slash/DEL/U+2028 left literal like TS.
    final b = StringBuffer('"');
    for (final c in s.runes) {
      final escape = {
        8: r'\b',
        9: r'\t',
        10: r'\n',
        12: r'\f',
        13: r'\r',
        34: r'\"',
        92: r'\\',
      }[c];
      if (escape != null) {
        b.write(escape);
      } else if (c < 32) {
        b.write('\\u${c.toRadixString(16).padLeft(4, '0')}');
      } else {
        b.writeCharCode(c);
      }
    }
    return '${b.toString()}"';
  }

  final seen = <Object>[];
  String encode(Object? v) {
    if (v == null) return 'null';
    if (v is bool) return v ? 'true' : 'false';
    if (v is String) return quote(v);
    if (v is num) {
      if (!v.isFinite ||
          v.abs() > 9007199254740991 ||
          v != v.truncateToDouble() ||
          (v == 0 && v.isNegative)) {
        throw const FormatException('canonical_invalid_number');
      }
      return v.toInt().toString();
    }
    if (seen.any((x) => identical(x, v))) {
      throw const FormatException('canonical_invalid_value');
    }
    seen.add(v);
    try {
      if (v is List) return '[${v.map(encode).join(',')}]';
      if (v is Map && v.keys.every((k) => k is String)) {
        final keys = v.keys.cast<String>().toList()..sort();
        return '{${keys.map((k) => '${quote(k)}:${encode(v[k])}').join(',')}}';
      }
      throw const FormatException('canonical_invalid_value');
    } finally {
      seen.removeLast();
    }
  }

  return encode(value);
}

Object? _sortKeys(Object? value) {
  if (value is Map) {
    final sorted = SplayTreeMap<String, Object?>((a, b) => _compareUtf16(a, b));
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
  final out = StringBuffer();
  for (final rune in s.runes) {
    if (rune == 0x22) {
      out.write('\\"');
    } else if (rune == 0x5C) {
      out.write('\\\\');
    } else {
      out.writeCharCode(rune);
    }
  }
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
  throw ArgumentError(
    'canonical JSON 에는 object/string/정수/null 만 쓸 수 있다: $value',
  );
}

/// 정규 JSON 문자열.
String _originalCanonicalJson(Object? value) => _encode(_sortKeys(value));

typedef _Encode = String Function(Object?);

Object _outcome(_Encode encode, Object? value) {
  try {
    return utf8.encode(encode(value));
  } on FormatException catch (error) {
    return (error.runtimeType, error.message);
  } on ArgumentError catch (error) {
    return (error.runtimeType, error.message);
  }
}

void main() {
  final high = String.fromCharCode(0xd83d);
  final low = String.fromCharCode(0xde80);
  final block = '합성 신고 답변입니다.\n후속 내용 🚀 \t"\\/\r\n';
  final large = List.filled(180, block).join();
  final values = <String, Object?>{
    'null': null,
    'empty string': '',
    'empty object': <String, Object?>{},
    'empty array': <Object?>[],
    'LF, CR, CRLF': 'a\nb\rc\r\nd',
    'Korean and emoji': '한글 🚀 안전',
    'explicit valid surrogate pair': 'before$high${low}after',
    'lone high': 'before${high}after',
    'lone high at end': 'end$high',
    'lone low': 'before${low}after',
    'invalid pair order': '$low$high',
    'NUL': 'before\x00after',
    'quotes, backslash, solidus, separators and DEL': '"\\/\u2028\u2029\x7f',
    'combining Unicode': '가가 é e\u0301',
    'UTF-16 key ordering': {'\uffff': 3, '🚀': 2, 'a': 1, '한글': 0},
    'surrogates in a key': {high: 1, low: 2, '$high$low': 3},
    'NUL in a key': {'\x00': 1},
    'large S20 response': {
      'result': large,
      'meta': [
        '\r',
        null,
        {'n': 12},
      ],
    },
    'deeply nested values': List.generate(64, (i) => i).fold<Object?>(
      'leaf " 🚀\r\n',
      (value, i) => i.isEven ? {'x': value} : [value],
    ),
    'bool': true,
    'unsupported key': {7: 'value'},
    'unsupported value': Object(),
    'zero': 0,
    'negative zero': -0.0,
    'finite integral double': 42.0,
    'positive safe integer': 9007199254740991,
    'negative safe integer': -9007199254740991,
    'positive unsafe integer': 9007199254740992,
    'negative unsafe integer': -9007199254740992,
    'safe integer as a double': 9007199254740991.0,
    'outside safe range as a double': 9007199254740992.0,
    'fraction': 0.125,
    'negative fraction': -0.125,
    'NaN': double.nan,
    'infinite': double.infinity,
    'negative infinity': double.negativeInfinity,
    for (var code = 1; code <= 0x1f; code++)
      'control ${code.toRadixString(16)}': '🚀${String.fromCharCode(code)}한글',
  };

  test('canonical codecs preserve reference UTF-8 and exception contracts', () {
    expect(utf8.encode(large).length, greaterThanOrEqualTo(6700));
    for (final MapEntry(key: name, value: value) in values.entries) {
      expect(
        _outcome(canonicalV3, value),
        _outcome(_originalCanonicalV3, value),
        reason: 'V3 $name',
      );
      expect(
        _outcome(canonicalJson, value),
        _outcome(_originalCanonicalJson, value),
        reason: 'capture $name',
      );
    }
    final cycle = <Object?>[];
    cycle.add(cycle);
    expect(_outcome(canonicalV3, cycle), _outcome(_originalCanonicalV3, cycle));
  });

  test(
    'journal supplement wire projection agrees with the reference codec',
    () {
      for (final MapEntry(key: name, value: value) in values.entries) {
        final String encoded;
        try {
          encoded = jsonEncode({'value': value});
        } on JsonUnsupportedObjectError {
          continue;
        }
        final supplement = jsonDecode(encoded);
        String? captureSha, wireSha;
        try {
          captureSha = sha256
              .convert(utf8.encode(_originalCanonicalJson(supplement)))
              .toString();
          wireSha = sha256
              .convert(utf8.encode(_originalCanonicalV3(supplement)))
              .toString();
        } on ArgumentError {
          // Capture forbids values such as bools or doubles.
        } on FormatException {
          // The V3 codec has stricter number and string requirements.
        }
        final observation = NormalObservation.tryRead({
          'event_id': 'journal',
          'source_report_id': 'fixture',
          'source_revision': 1,
          'captured_at': '2026-11-20T12:00:00.000Z',
          'capture_trigger': 'fixture',
          'raw_sha256': 'a' * 64,
          'raw_fetched_at': '2026-11-20T12:00:00.000Z',
          'raw_source': 'crawl',
          'supplement_sha256': captureSha ?? 'b' * 64,
          'supplement_json': encoded,
        });
        expect(observation, isNotNull, reason: name);
        expect(
          observation!.alternateWireSupplementSha,
          wireSha == captureSha ? null : wireSha,
          reason: name,
        );
      }
      // R6-A1: the samples above never put a risky value (unsafe integer or
      // lone surrogate) together with a control character, so shrinking the
      // _needsWireValidation guard still passes. These combined supplements
      // keep the guard honest: the encoded text carries both the guard
      // trigger (16-digit integer or \uD800-\uDFFF escape) and a control
      // escape, while the reference codecs still agree on the outcome.
      final combinedSupplements = <String, Object?>{
        'positive unsafe integer with controls': {
          'big': 9007199254740992,
          'note': 'a\nb\tc\rd',
        },
        'negative unsafe integer with controls': {
          'big': -9007199254740992,
          'note': 'a\nb\tc',
        },
        'lone high surrogate with controls':
            'before${high}after\nend\t',
        'lone low surrogate with controls': 'before${low}after\nend',
      };
      for (final MapEntry(key: name, value: value)
          in combinedSupplements.entries) {
        final encoded = jsonEncode({'value': value});
        if (name.contains('unsafe integer')) {
          expect(
            RegExp(r'[0-9]{16}').hasMatch(encoded),
            isTrue,
            reason: '$name guard trigger',
          );
        } else {
          expect(
            RegExp(r'\\u[dD][89a-fA-F]').hasMatch(encoded),
            isTrue,
            reason: '$name guard trigger',
          );
        }
        expect(
          RegExp(r'\\[btnfr]').hasMatch(encoded),
          isTrue,
          reason: '$name control escape',
        );
        final supplement = jsonDecode(encoded);
        String? captureSha, wireSha;
        try {
          captureSha = sha256
              .convert(utf8.encode(_originalCanonicalJson(supplement)))
              .toString();
          wireSha = sha256
              .convert(utf8.encode(_originalCanonicalV3(supplement)))
              .toString();
        } on ArgumentError {
          // Capture forbids values such as bools or doubles.
        } on FormatException {
          // The V3 codec has stricter number and string requirements.
        }
        final observation = NormalObservation.tryRead({
          'event_id': 'journal',
          'source_report_id': 'fixture',
          'source_revision': 1,
          'captured_at': '2026-11-20T12:00:00.000Z',
          'capture_trigger': 'fixture',
          'raw_sha256': 'a' * 64,
          'raw_fetched_at': '2026-11-20T12:00:00.000Z',
          'raw_source': 'crawl',
          'supplement_sha256': captureSha ?? 'b' * 64,
          'supplement_json': encoded,
        });
        expect(observation, isNotNull, reason: name);
        expect(
          observation!.alternateWireSupplementSha,
          wireSha == captureSha ? null : wireSha,
          reason: name,
        );
      }
    },
  );
}
