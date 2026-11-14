import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../support/control_v2_golden_driver.dart';

String _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${_canonical(value[k])}').join(',')}}';
  }
  if (value is List) return '[${value.map(_canonical).join(',')}]';
  return jsonEncode(value);
}

void main() {
  test(
    'shared v2 codec includes lane in signed ticket and exact Int64/UTF-8',
    () {
      final vectors = loadControlV2Asset('golden-transitions.json');
      final keyHex = vectors['syntheticHmacKeyHex'] as String;
      final key = [
        for (var i = 0; i < keyHex.length; i += 2)
          int.parse(keyHex.substring(i, i + 2), radix: 16),
      ];
      final tickets = <String>{};
      for (final raw in vectors['codec'] as List) {
        final c = raw as Map;
        final encoded = _canonical(c['core'] ?? c['value']);
        expect(encoded, c['canonical'], reason: c['name'] as String);
        final bytes = utf8.encode(encoded);
        if (c.containsKey('hmacSha256')) {
          final mac = Hmac(sha256, key).convert(bytes).toString();
          expect(mac, c['hmacSha256']);
          final token =
              'ct2.${base64Url.encode(bytes).replaceAll('=', '')}.$mac';
          expect(token, c['ticket']);
          tickets.add(token);
        }
        if (c.containsKey('sha256')) {
          expect(sha256.convert(bytes).toString(), c['sha256']);
        }
      }
      expect(tickets, hasLength(2));
    },
  );
  test(
    'schema fixes business methods, NotRun and both producer/lane slot counts',
    () {
      final schema = loadControlV2Asset('schema.json');
      expect(schema['x-businessMethods'], hasLength(32));
      expect(
        schema['x-businessMethods']['endUnitWithOutcome']['lane'],
        'settle',
      );
      expect(schema['x-rules']['producerSlotsPerRoot'], 4);
      expect(schema['x-rules']['laneHeadsPerRoot'], 2);
      expect(schema['x-rules']['ticketSigningTuple'], contains('lane'));
      final scenarios =
          loadControlV2Asset('golden-transitions.json')['scenarios'] as List;
      final names = scenarios.map((s) => s['name']).toSet();
      expect(names, hasLength(scenarios.length));
      expect(
        names,
        containsAll([
          'not_run_entered_prepared_skip',
          'outcome_rollback_cancel_parent_end_restart',
          'lane_bound_ticket_cannot_cross_consume',
          'old_valid_ticket_runs_once',
          'receipt_slots_20000_and_cleanup_reserved',
        ]),
      );
    },
  );
}
