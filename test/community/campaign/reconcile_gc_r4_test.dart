import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'reconcile_test_support.dart' as s;
import 'reconcile_gc_r4_fixture.dart';

void main() {
  for (final mode in [
    'valid',
    'event_double',
    'marker_double',
    'duplicate_json',
    'invalid_supplement',
    'non_uuid_local',
    'valid_barrier',
    'repair_missing_source',
    'delivered_good',
    'delivered_bad_raw',
    'queue_mismatch',
    'other_row_good',
    'other_row_bad_address',
    'request_bad_account',
    'request_bad_rid',
    'unknown_chdisp',
    'unknown_authority',
  ]) {
    test('Astra exact rule $mode', () async {
      final f = Scene();
      await f.open(
        barrier: mode.contains('barrier') || mode == 'repair_missing_source',
        local: mode == 'non_uuid_local' ? 'local-1' : localId,
      );
      addTearDown(f.close);
      if (mode == 'event_double') {
        await f.mutate(
          'qbatch:$k',
          (m) => ((m['events'] as List).single as Map)['writer_epoch'] = 1.0,
        );
      }
      if (mode == 'marker_double') {
        await f.mutate('quarantined:$k', (m) => m['writer_epoch'] = 1.0);
      }
      if (mode == 'duplicate_json') {
        final raw = await f.rawValue('qbatch:$k');
        await f.putRaw(
          'qbatch:$k',
          raw.replaceFirst(
            '"writer_epoch":1',
            '"writer_epoch":2,"writer_epoch":1',
          ),
        );
      }
      if (mode == 'invalid_supplement') {
        await f.mutate('qbatch:$k', (m) {
          final e = (m['events'] as List).single as Map;
          e['supplement'] = {'unknown_key': true};
          e['supplement_sha256'] = v3Hash(e['supplement']);
        });
      }
      if (mode == 'repair_missing_source') {
        await f.mutate('repair:$k', (m) => m.remove('source_report_id'));
      }
      if (mode.startsWith('delivered_')) {
        await f.addRef(
          delivered: true,
          wrongTracking: mode == 'delivered_bad_raw',
        );
      }
      if (mode == 'queue_mismatch') await f.addRef(queueMismatch: true);
      if (mode.startsWith('other_row_')) {
        const item2 = '99999999-9999-4999-8999-999999999992';
        final hash = mode == 'other_row_good' ? v3Hash(f.q) : 'a' * 64;
        await f.state.write('intent_item:$hash:$item2', {
          'scope': f.q,
          'item_id': item2,
          'identity': f.identity,
          'source_id': 'rep-1',
          'state': 'ready',
          'event_id': '33333333-3333-4333-8333-333333333332',
          'source_revision': 1,
        });
      }
      if (mode.startsWith('request_bad_')) {
        final rid = f.h.transport.bodies.single['request_id'] as String;
        final rec = RecStore(f.h.db), key = s.keyOf().stableId;
        final row = (await rec.get(key, 1, 'req:$rid'))!;
        (row['canonical_body'] as Map)[mode == 'request_bad_account'
                ? 'account_id'
                : 'request_id'] =
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
        await rec.put(key, 1, 'req:$rid', row, f.now);
      }
      final result = await f.collect(
        gate: mode != 'unknown_chdisp',
        authorized: mode != 'unknown_authority',
      );

      const allow = [
        'valid',
        'valid_barrier',
        'delivered_good',
        'other_row_good',
      ];
      expect(result.$2, allow.contains(mode) ? 1 : 0);
    });
  }
  for (final mode in [
    'normal',
    'campaign_lane',
    'ack_other_request',
    'ack_other_digest',
    'receipt_other_binding',
  ]) {
    test('GR-N exact proof $mode', () async {
      final f = Scene();
      await f.open(certified: false, normalProof: true);
      addTearDown(f.close);
      final e = f.e2!;
      if (mode == 'campaign_lane') {
        await f.mutate('tracking:$e', (m) {
          m['purpose'] = 'campaign';
          m['head_namespace'] = 'campaign:1:';
        });
      }
      if (mode == 'ack_other_request') {
        await f.mutate(
          'tracking:$e',
          (m) => (m['ack'] as Map)['request_id'] =
              'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
        );
      }
      if (mode == 'ack_other_digest') {
        await f.mutate(
          'tracking:$e',
          (m) => (m['ack'] as Map)['request_digest'] = 'f' * 64,
        );
      }
      if (mode == 'receipt_other_binding') {
        await f.mutate('receipt:$e', (m) => m['_binding'] = 'f' * 64);
      }
      final result = await f.collect();

      expect(result.$2, mode == 'normal' ? 1 : 0);
    });
  }
}
