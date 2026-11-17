import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../support/control_v2_golden_driver.dart';
import 'package:safetyreport/community/campaign/control/control_v2_schema.g.dart';
import 'dart:io';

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
    'reduced schema/generated copy removes product methods and proof fallback',
    () {
      final schema = loadControlV2Asset('schema.json');
      expect(schema['x-businessMethods'], hasLength(24));
      expect(schema[r'$defs']['rpc']['oneOf'], hasLength(11));
      for (final name in schema['x-retiredBusinessMethods'] as List) {
        expect((schema['x-businessMethods'] as Map).containsKey(name), isFalse);
        expect((schema[r'$defs'] as Map).containsKey('payload_$name'), isFalse);
      }
      expect(schema['x-rules']['producerSlotsPerRoot'], 4);
      expect(schema['x-rules']['laneHeadsPerRoot'], 2);
      expect(schema['x-rules']['fixedCampaignRoots'], 0);
      expect(schema['x-rules']['ticketSigningTuple'], contains('lane'));
      expect(
        schema[r'$defs']['payload_reserveUnit']['properties'].containsKey(
          'outcomeRequired',
        ),
        isFalse,
      );
      final bytes = File(
        'contracts/campaign-control-v2/schema.json',
      ).readAsBytesSync();
      expect(sha256.convert(bytes).toString(), controlV2SchemaSha256);
      expect(jsonDecode(controlV2SchemaJson), schema);
      // sha256 digests are hex and may contain a retired short name by chance (e.g. "…cbd27…"); they are values, not
      // wire names, so they are masked before looking for retired names.
      final encoded = jsonEncode(
        schema,
      ).replaceAll(RegExp(r'[0-9a-f]{64}'), '<sha256>');
      expect(encoded, contains('<sha256>'));
      for (final retired in [
        'co2',
        'ro2',
        'bd2',
        'nativeObservationReceipt',
        'decideBusinessBody',
        'actualResourcesEndedProof',
      ]) {
        expect(encoded, isNot(contains(retired)));
      }
      final scenarios =
          loadControlV2Asset('golden-transitions.json')['scenarios'] as List;
      final names = scenarios.map((s) => s['name']).toSet();
      expect(names, hasLength(scenarios.length));
      expect(
        scenarios.where((c) => c['executor'] == 'native_only'),
        hasLength(28),
      );
      expect(
        scenarios.where((c) => c['executor'] == 'dart_only'),
        hasLength(2),
      );
      expect(
        scenarios.where((c) => c['executor'] == 'dart_native'),
        hasLength(31), // E9: + case61
      );
      expect(
        (schema[r'$defs']['args_finishOwnedScope']['properties'] as Map)
            .containsKey('resourcesEnded'),
        isFalse,
      );
      expect(schema[r'$defs']['args_finishOwnedScope'], isNotNull);
      expect(
        schema[r'$defs']['workerFinishArgs']['properties'].containsKey(
          'resourcesEnded',
        ),
        isFalse,
      );
      expect(
        scenarios.where(
          (c) => c['caseId'] <= 23 && c['executor'] == 'native_only',
        ),
        hasLength(13),
      );
      expect(
        scenarios.where(
          (c) => c['caseId'] <= 23 && c['executor'] == 'dart_native',
        ),
        hasLength(9),
      );
      expect(
        scenarios.where(
          (c) => c['caseId'] <= 23 && c['executor'] == 'dart_only',
        ),
        hasLength(1),
      );
      for (final scenario in scenarios) {
        final common = scenario['commonSteps'] ?? scenario['steps'];
        expect(common, isNotEmpty);
        for (final decision in scenario['decisionBranches'] ?? []) {
          expect(decision['selected'], 'first_binding_exception');
          expect(scenario['steps'], [
            ...common as List,
            ...decision['variants'][decision['selected']]['steps'] as List,
          ]);
          for (final branch in (decision['variants'] as Map).values) {
            expect(branch['steps'], isNotEmpty);
          }
        }
        for (final platform in ['android', 'ios']) {
          final policy = scenario['platforms'][platform] as Map;
          if (policy['mode'] == 'DEFERRED_IOS') {
            expect(policy['steps'], isEmpty);
            expect(policy['releaseBlocker'], isTrue);
            expect(policy['requiredBeforeIosRelease'], isTrue);
            expect(policy['decision'], 'D227');
          } else if (policy['mode'] == 'decision_pending') {
            expect(policy['steps'], isEmpty);
            for (final branch in (policy['variants'] as Map).values) {
              if (branch['mode'] == 'DEFERRED_IOS') {
                expect(branch['releaseBlocker'], isTrue);
                expect(branch['requiredBeforeIosRelease'], isTrue);
              } else {
                expect(branch['steps'] ?? common, isNotEmpty);
              }
            }
          } else {
            expect(policy['steps'] ?? common, isNotEmpty);
          }
        }
      }
      expect(
        names,
        containsAll([
          'auth_write_100008_controls_bound_to_real_sql',
          'retired_tasks_and_all_old_tickets_never_initialize_control',
          'release_stop_reply_loss_retains_original_cleanup',
          'original_revision_normal_writer_and_lock_order',
          'other_producer_wins_between_snapshot_and_stage',
        ]),
      );
      expect(names, isNot(contains('old_valid_ticket_runs_once')));
      expect(names, isNot(contains('last_settle_demand_crash_recovery')));
    },
  );
}
