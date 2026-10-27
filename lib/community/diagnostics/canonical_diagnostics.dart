import 'dart:convert';

/// diagnostics-v1 only. Upload canonicalJson is a separate contract.
String canonicalDiagnostics(Object? value) {
  if (value == null || value is bool || value is String) {
    return jsonEncode(value);
  }
  if (value is int && value.abs() <= 9007199254740991) return '$value';
  if (value is List) return '[${value.map(canonicalDiagnostics).join(',')}]';
  if (value is Map<String, dynamic>) {
    final keys = value.keys.toList()..sort(_unicodeOrder);
    return '{${keys.map((key) => '${jsonEncode(key)}:${canonicalDiagnostics(value[key])}').join(',')}}';
  }
  throw const FormatException('diagnostics_canonical_type');
}

int _unicodeOrder(String a, String b) {
  final left = a.runes.toList(), right = b.runes.toList();
  for (var i = 0; i < left.length && i < right.length; i++) {
    if (left[i] != right[i]) return left[i].compareTo(right[i]);
  }
  return left.length.compareTo(right.length);
}
