import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'control_v2_schema.g.dart';

/// Diagnostics contain a fixed rule/path, never a capability or payload value.
final class ControlV2ProtocolError implements Exception {
  const ControlV2ProtocolError(this.rule, [this.path = r'$']);
  final String rule;
  final String path;
  @override
  String toString() => 'ControlV2ProtocolError($rule at $path)';
}

/// Contract canonical JSON. Floating point and malformed Unicode are forbidden.
String controlV2Canonical(Object? value) {
  if (value == null || value is bool || value is int) return '$value';
  if (value is String) {
    final units = value.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final u = units[i];
      if (u >= 0xd800 && u <= 0xdbff) {
        if (++i >= units.length || units[i] < 0xdc00 || units[i] > 0xdfff) {
          throw const ControlV2ProtocolError('unicode_scalar');
        }
      } else if (u >= 0xdc00 && u <= 0xdfff) {
        throw const ControlV2ProtocolError('unicode_scalar');
      }
    }
    return jsonEncode(value);
  }
  if (value is List) {
    return '[${value.map(controlV2Canonical).join(',')}]';
  }
  if (value is Map && value.keys.every((k) => k is String)) {
    final keys = value.keys.cast<String>().toList()..sort(_scalarCompare);
    return '{${keys.map((k) => '${controlV2Canonical(k)}:${controlV2Canonical(value[k])}').join(',')}}';
  }
  throw const ControlV2ProtocolError('json_type');
}

int _scalarCompare(String a, String b) {
  final x = a.runes.toList(), y = b.runes.toList();
  for (var i = 0; i < x.length && i < y.length; i++) {
    final c = x[i].compareTo(y[i]);
    if (c != 0) return c;
  }
  return x.length.compareTo(y.length);
}

Object? controlV2Freeze(Object? value) {
  controlV2Canonical(value);
  if (value is Map) {
    return Map<String, Object?>.unmodifiable({
      for (final e in value.entries) e.key as String: controlV2Freeze(e.value),
    });
  }
  if (value is List) {
    return List<Object?>.unmodifiable(value.map(controlV2Freeze));
  }
  // Validate all scalar values, including integer/Unicode restrictions.
  controlV2Canonical(value);
  return value;
}

/// The generated definition is a byte-for-byte semantic copy of the shared
/// schema, bundled in Dart because background engines cannot rely on assets
/// registered by a foreground entry point.
final class ControlV2Contract {
  ControlV2Contract._()
    : schema = controlV2Freeze(jsonDecode(controlV2SchemaJson)) as Map;
  static final instance = ControlV2Contract._();
  final Map schema;
  Map get businessMethods => schema['x-businessMethods'] as Map;

  void validate(String definition, Object? value) {
    controlV2Canonical(value);
    final defs = schema[r'$defs'] as Map;
    final rule = defs[definition];
    if (rule is! Map) throw const ControlV2ProtocolError('unknown_definition');
    _check(rule, value, r'$');
    _relations(definition, value);
  }

  void _check(Map rule, Object? value, String path) {
    if (rule.containsKey(r'$ref')) {
      final ref = rule[r'$ref'] as String;
      if (!ref.startsWith(r'#/$defs/')) {
        throw ControlV2ProtocolError('schema_reference', path);
      }
      _check((schema[r'$defs'] as Map)[ref.substring(8)] as Map, value, path);
      _relations(ref.substring(8), value);
    }
    if (rule.containsKey('const') && !_same(value, rule['const'])) {
      throw ControlV2ProtocolError('const', path);
    }
    if (rule['enum'] case final List values) {
      if (!values.any((v) => _same(v, value))) {
        throw ControlV2ProtocolError('enum', path);
      }
    }
    if (rule['type'] case final Object types) {
      final list = types is List ? types : [types];
      if (!list.any(
        (t) => switch (t) {
          'object' => value is Map,
          'array' => value is List,
          'string' => value is String,
          'integer' => value is int,
          'boolean' => value is bool,
          'null' => value == null,
          _ => false,
        },
      )) {
        throw ControlV2ProtocolError('type', path);
      }
    }
    if (value is Map) {
      final properties = rule['properties'] as Map? ?? const {};
      for (final key in rule['required'] as List? ?? const []) {
        if (!value.containsKey(key)) {
          throw ControlV2ProtocolError('required', '$path.$key');
        }
      }
      for (final e in value.entries) {
        if (e.key is! String ||
            (rule['additionalProperties'] == false &&
                !properties.containsKey(e.key))) {
          // Do not echo an unknown field name that may itself contain secrets.
          throw ControlV2ProtocolError('unknown_field', path);
        }
        if (properties[e.key] case final Map child) {
          _check(child, e.value, '$path.${e.key}');
        }
      }
    }
    if (value is String) {
      final length = value.runes.length;
      if ((rule['minLength'] is int && length < (rule['minLength'] as int)) ||
          (rule['maxLength'] is int && length > (rule['maxLength'] as int))) {
        throw ControlV2ProtocolError('length', path);
      }
      if (rule['pattern'] case final String pattern) {
        final match = RegExp(pattern).firstMatch(value);
        if (match == null || match.start != 0 || match.end != value.length) {
          throw ControlV2ProtocolError('pattern', path);
        }
      }
    }
    if (value is int) {
      if ((rule['minimum'] is int && value < (rule['minimum'] as int)) ||
          (rule['maximum'] is int && value > (rule['maximum'] as int))) {
        throw ControlV2ProtocolError('range', path);
      }
    }
    if (value is List) {
      if (rule['maxItems'] is int && value.length > (rule['maxItems'] as int)) {
        throw ControlV2ProtocolError('items', path);
      }
      if (rule['items'] case final Map item) {
        for (var i = 0; i < value.length; i++) {
          _check(item, value[i], '$path[$i]');
        }
      }
    }
    for (final child in rule['allOf'] as List? ?? const []) {
      _check(child as Map, value, path);
    }
    for (final key in ['oneOf', 'anyOf']) {
      if (rule[key] case final List variants) {
        final count = variants
            .where((r) => _matches(r as Map, value, path))
            .length;
        if (count == 0 || (key == 'oneOf' && count != 1)) {
          throw ControlV2ProtocolError(key, path);
        }
      }
    }
    if (rule['not'] case final Map inverse) {
      if (_matches(inverse, value, path)) {
        throw ControlV2ProtocolError('not', path);
      }
    }
    if (rule['if'] case final Map condition) {
      final branch = _matches(condition, value, path)
          ? rule['then']
          : rule['else'];
      if (branch is Map) _check(branch, value, path);
    }
  }

  bool _matches(Map rule, Object? value, String path) {
    try {
      _check(rule, value, path);
      return true;
    } on ControlV2ProtocolError {
      return false;
    }
  }

  bool _same(Object? a, Object? b) =>
      controlV2Canonical(a) == controlV2Canonical(b);

  void _relations(String definition, Object? value) {
    if (value is! Map) return;
    if (value.containsKey('intentTicket')) validateTicket(value);
    if (value['ticket'] case final Map ticket) {
      validateTicket(ticket);
    }
    if (definition == 'requestHandle') {
      final lane = value['lane'] == 'work' ? 'w' : 's';
      if (value['requestId'] != 'r2:${value['rootId']}:$lane:${value['seq']}') {
        throw const ControlV2ProtocolError('request_identity');
      }
    }
    if (definition == 'laneState') {
      final through = value['acceptedThrough'] as int;
      final exhausted = through == 9223372036854775807;
      if (value['sequenceExhausted'] != exhausted ||
          value['nextSeq'] != (exhausted ? null : through + 1)) {
        throw const ControlV2ProtocolError('lane_cursor');
      }
    }
    if (definition == 'observationReply') {
      for (final state in (value['lanes'] as Map).values) {
        validate('laneState', state);
      }
    }
    if (definition == 'laneSnapshotReply') {
      validate('laneState', value['state']);
    }
    if (definition == 'transportReply' && value.containsKey('laneState')) {
      validate('laneState', value['laneState']);
    }
    if (definition == 'businessCommand') {
      _byteLimit(value['payload'], 'payloadByteLimit');
    }
    if (definition == 'businessReply') {
      _byteLimit(value['result'], 'resultByteLimit');
    }
  }

  void _byteLimit(Object? value, String limit) {
    final maxBytes = (schema['x-rules'] as Map)[limit] as int;
    if (utf8.encode(controlV2Canonical(value)).length > maxBytes) {
      throw const ControlV2ProtocolError('byte_limit');
    }
  }

  /// D240: `purpose` is in the signed ct2 core only when present, so an
  /// unlabelled ticket keeps its existing canonical bytes.
  Map<String, Object?> ticketCore(Map ticket) => {
    for (final key in (schema['x-rules'] as Map)['ticketSigningTuple'] as List)
      key as String: ticket[key],
    if (ticket.containsKey('purpose')) 'purpose': ticket['purpose'],
  };

  /// Methods a `purpose:"bootstrap"` ticket may stage (contract ticketPurpose).
  /// A contract without the D240 rule has no bootstrap label to request.
  late final Set<String> bootstrapPurposeMethods = () {
    final rule = (schema['x-engineOrphan'] as Map?)?['ticketPurpose'];
    if (rule is! Map || rule['signedCoreOnlyWhenPresent'] != true) {
      throw const ControlV2ProtocolError('ticket_purpose_contract');
    }
    return Set<String>.unmodifiable(
      (rule['stageAllowed'] as List).cast<String>(),
    );
  }();

  /// Native verifies the secret MAC. Dart verifies canonical core binding so a
  /// mismatched native reply cannot be adopted/ACKed by the wrong consumer.
  void validateTicket(Map ticket) {
    final token = ticket['intentTicket'];
    if (token is! String) throw const ControlV2ProtocolError('ticket');
    final parts = token.split('.');
    if (parts.length != 3 ||
        parts[0] != 'ct2' ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(parts[2])) {
      throw const ControlV2ProtocolError('ticket');
    }
    try {
      final bytes = base64Url.decode(base64Url.normalize(parts[1]));
      if (base64Url.encode(bytes).replaceAll('=', '') != parts[1] ||
          utf8.decode(bytes) != controlV2Canonical(ticketCore(ticket))) {
        throw const ControlV2ProtocolError('ticket_binding');
      }
    } on FormatException {
      throw const ControlV2ProtocolError('ticket_encoding');
    }
  }

  String digest(Map ticket, int seq, Map command) => sha256
      .convert(
        utf8.encode(
          controlV2Canonical({
            'ticketCore': ticketCore(ticket),
            'seq': seq,
            'command': command,
          }),
        ),
      )
      .toString();
}
