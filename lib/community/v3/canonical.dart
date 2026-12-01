// community-canonical-v3 reference codec; hash these UTF-8 bytes with SHA-256.
import 'dart:convert';

String canonicalV3(Object? value) {
  String quote(String s) {
    StringBuffer? escaped;
    var start = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0) throw const FormatException('canonical_invalid_string');
      if (c >= 0xd800 && c <= 0xdbff) {
        if (++i >= s.length ||
            s.codeUnitAt(i) < 0xdc00 ||
            s.codeUnitAt(i) > 0xdfff) {
          throw const FormatException('canonical_invalid_string');
        }
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        throw const FormatException('canonical_invalid_string');
      } else if (c < 32 || c == 34 || c == 92) {
        final escape = switch (c) {
          8 => r'\b',
          9 => r'\t',
          10 => r'\n',
          12 => r'\f',
          13 => r'\r',
          34 => r'\"',
          92 => r'\\',
          _ => '\\u${c.toRadixString(16).padLeft(4, '0')}',
        };
        (escaped ??= StringBuffer('"'))
          ..write(s.substring(start, i))
          ..write(escape);
        start = i + 1;
      }
    }
    if (escaped == null) return '"$s"';
    escaped
      ..write(s.substring(start))
      ..write('"');
    return escaped.toString();
  }
  final seen = <Object>[];
  String encode(Object? v) {
    if (v == null) return 'null';
    if (v is bool) return v ? 'true' : 'false';
    if (v is String) return quote(v);
    if (v is num) {
      if (!v.isFinite || v.abs() > 9007199254740991 || v != v.truncateToDouble() || (v == 0 && v.isNegative)) {
        throw const FormatException('canonical_invalid_number');
      }
      return v.toInt().toString();
    }
    if (seen.any((x) => identical(x, v))) throw const FormatException('canonical_invalid_value');
    seen.add(v);
    try {
      if (v is List) return '[${v.map(encode).join(',')}]';
      if (v is Map && v.keys.every((k) => k is String)) {
        final keys = v.keys.cast<String>().toList()..sort();
        return '{${keys.map((k) => '${quote(k)}:${encode(v[k])}').join(',')}}';
      }
      throw const FormatException('canonical_invalid_value');
    } finally { seen.removeLast(); }
  }
  return encode(value);
}

List<int> signingBytes(String method, String route, Map<String, Object?> envelope) {
  if (method != 'POST' || !RegExp(r'^/community-ingest-v3(?:/[a-z0-9/-]+)?$').hasMatch(route)) {
    throw const FormatException('signature_route_invalid');
  }
  final body = Map<String, Object?>.from(envelope)..remove('signature');
  if(body['events'] is List) {
    body['events']=(body['events'] as List).map((event) {
      final item=Map<String,Object?>.from(event as Map);
      if(item['raw'] is Map) { final raw=Map<String,Object?>.from(item['raw'] as Map)..remove('body');item['raw']=raw; }
      return item;
    }).toList();
  }
  return utf8.encode(canonicalV3({'canonical':'community-canonical-v3', 'method':method, 'route':route, 'body':body}));
}
