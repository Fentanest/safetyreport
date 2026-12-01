// community-canonical-v3 reference codec; hash these UTF-8 bytes with SHA-256.
import 'dart:convert';

String canonicalV3(Object? value) {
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
      final escape = {8:r'\b', 9:r'\t', 10:r'\n', 12:r'\f', 13:r'\r', 34:r'\"', 92:r'\\'}[c];
      if (escape != null) { b.write(escape); }
      else if (c < 32) { b.write('\\u${c.toRadixString(16).padLeft(4, '0')}'); }
      else { b.writeCharCode(c); }
    }
    return '${b.toString()}"';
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
