import 'dart:convert';

/// 공식 사이트 요청을 값으로 기록한다. 시계는 시험이 정한 가상 시각만 쓴다.
/// 스냅샷에는 헤더 allowlist·본문 필드 이름·핵심 식별값만 남기고 토큰·비밀번호·전화번호 값은 남기지 않는다.
class HttpTraceRecorder {
  HttpTraceRecorder({DateTime? start})
    : _start = start ?? DateTime.utc(2026, 12, 12, 9),
      now = start ?? DateTime.utc(2026, 12, 12, 9);

  final DateTime _start;
  DateTime now;
  final List<Map<String, Object?>> _entries = [];
  int _lastElapsedMs = 0;

  List<Map<String, Object?>> get entries => List.unmodifiable(_entries);

  void sleep(Duration delay) => now = now.add(delay);

  void record({
    required String source,
    required String method,
    required Uri uri,
    Map<String, String> headers = const {},
    Map<String, Object?>? fields,
    Map<String, Object?>? head,
    String? path,
  }) {
    final elapsed = now.difference(_start).inMilliseconds;
    _entries.add({
      'source': source,
      'method': method,
      'path': path ?? uri.path,
      'query_keys': (uri.queryParametersAll.keys.toList()..sort()),
      'headers': traceHeaders(headers),
      'fields': fields,
      'head': head,
      'delay_ms_since_prev': _entries.isEmpty
          ? 0
          : elapsed - _lastElapsedMs,
    });
    _lastElapsedMs = elapsed;
  }

  Map<String, Object?> snapshot(Map<String, Object?> scenarios) => {
    'scenarios': scenarios,
  };
}

const _allowedHeaderNames = [
  'user-agent',
  'referer',
  'x-requested-with',
  'accept',
  'accept-language',
  'content-type',
  'content_type',
  'origin',
];

/// 헤더 이름을 소문자로 맞춰 allowlist만 남긴다. 쿠키는 이름만, 권한 헤더는 있는지만 남긴다.
Map<String, String> traceHeaders(Map<String, String> raw) {
  final lower = {
    for (final entry in raw.entries) entry.key.toLowerCase(): entry.value,
  };
  final out = <String, String>{
    for (final name in _allowedHeaderNames)
      if (lower[name] != null) name: lower[name]!,
  };
  if (lower.containsKey('authorization')) out['authorization'] = 'present';
  final cookie = lower['cookie'];
  if (cookie != null && cookie.isNotEmpty) {
    final names =
        cookie
            .split(';')
            .map((part) => part.split('=').first.trim())
            .where((name) => name.isNotEmpty)
            .toList()
          ..sort();
    out['cookie_names'] = names.join(',');
  }
  return out;
}

/// 앱용 JSON 본문의 `head`에서 스냅샷에 남길 값만 고른다.
Map<String, Object?> traceNativeHead(Map<String, dynamic> head) => {
  for (final key in const [
    'appid',
    'app_name',
    'app_version',
    'system_name',
    'system_version',
    'device_id',
    'device_md',
    'screen_id',
    'service_id',
    'action',
    'callback_request_data_flag',
  ])
    if (head.containsKey(key)) key: head[key],
};

/// JSON 본문에서 필드 이름만 정렬해 남긴다.
List<String> traceJsonKeys(String body) {
  final decoded = jsonDecode(body);
  if (decoded is! Map) return const [];
  final bodyPart = decoded['body'];
  final source = bodyPart is Map ? bodyPart : decoded;
  return (source.keys.map((key) => '$key').toList()..sort());
}
