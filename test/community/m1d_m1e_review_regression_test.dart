// Portable copy of the fixed external review probe; assertions preserved.
import '../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/challenge/challenge_gc_gate.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'campaign/reconcile_gc_r4_fixture.dart' as f;
import 'campaign/reconcile_test_support.dart' as s;
import 'challenge/m1e_support.dart' as e;

Future<void> record(f.Scene x, {bool noAck = false}) => x.h.db.transaction((
  tx,
) async {
  final st = SqlV3State(tx, x.scope),
      ack = noAck ? null : await SqlV3State(tx, x.scope).read('qack:${f.k}');
  await V3ChallengeJoin(
    owner: s.accountId,
    liveContext: (_) async => null,
    now: () => x.now,
  ).recordQuarantined(st, f.k, ack);
});
void main() {
  for (final mode in [
    'C0',
    'C2',
    'C4',
    'D3',
    'D4',
    'D5',
    'D6',
    'D7_missing',
    'same_copy',
    'first_copy_after_null',
    'new_undecodable_copy',
    'malformed_chdisp',
    'undecodable_disposition',
    'unknown_disposition',
  ]) {
    test('approved M1d actual adapter $mode', () async {
      final x = f.Scene();
      await x.open();
      addTearDown(x.close);
      var calls = 0;
      ReconcileGc gc() => ReconcileGc(
      writeRunner: algorithmSqlRunner((x.h.store).db),
        store: x.h.store,
        clock: () => x.now,
        challengePolicy: GcChallengePolicy.requireDisposition,
        chdispGate: (tx, scope, id) async {
          calls++;
          return m1eChdispGateForGc(tx, scope, id);
        },
      );
      if (mode == 'first_copy_after_null') {
        await x.state.remove('qack:${f.k}');
        await record(x, noAck: true);
        final ack = {'protocol': 3, 'challenge': e.challengeJson()};
        await quarantineEntry(
          x.state,
          keyId: f.k,
          body: x.qb,
          cachedAck: ack,
          reason: 'synthetic',
          sourceReportId: 'rep-1',
          rawSha256: (x.input['raw'] as Map)['sha256'],
          supplementSha256: x.input['supplement_sha256'],
          connectionId: s.bindConn,
          consentGrantId: s.bindGrant,
          writerEpoch: 1,
          quarantinedAtMs: x.now.millisecondsSinceEpoch,
        );
        await record(x);
      } else if (mode != 'D7_missing') {
        await record(x);
      }
      if (mode == 'new_undecodable_copy') {
        await x.putRaw('qack:${f.k}', '{undecodable-new-copy');
      }
      if (mode == 'malformed_chdisp') {
        await x.mutate('chdisp:qack:${f.k}', (m) => m['reason'] = 7);
      }
      if (mode == 'undecodable_disposition') {
        await x.mutate('chdisp:qack:${f.k}', (m) => m['kind'] = 'undecodable');
      }
      if (mode == 'unknown_disposition') {
        await x.mutate('chdisp:qack:${f.k}', (m) => m['kind'] = 'unknown-kind');
      }
      if (mode == 'C2') {
        await x.mutate(
          'qbatch:${f.k}',
          (m) => ((m['events'] as List).single as Map)['event_id'] =
              'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
        );
      }
      if (mode == 'C4') {
        await x.h.db.delete(
          'campaign_reconcile_rec',
          where: "rec_key LIKE 'cert_gc_v2:%'",
        );
      }
      if (mode == 'C0') {
        final out = await gc().gcStep(budgetTime: const Duration(minutes: 1));
        expect(out.deleted, 0);
        expect(calls, 0);
        expect(out.decisions.any((v) => v.rule == 'C0'), true);
        return;
      }
      await gc().recordReopen(guard: f.AuthorizedGuard(x.scope));
      final a = await gc().gcStep(
        guard: f.AuthorizedGuard(x.scope),
        budgetTime: const Duration(minutes: 1),
      );
      if (mode == 'C2' || mode == 'C4') {
        expect(a.decisions.any((v) => v.rule == mode), true);
        expect(a.recorded, 0);
        expect(a.deleted, 0);
        expect(calls, 0);
        return;
      }
      final originalResolution = await x.rawValue('gcres:${f.k}');
      expect(a.recorded, 1, reason: 'real GR-C must exist before D7');
      expect(calls, 0);
      if (mode == 'D3') {
        await x.mutate('gcres:${f.k}', (m) => m.remove('tuple'));
      }
      if (mode == 'D4') {
        await x.h.db.delete(
          'campaign_reconcile_rec',
          where: "rec_key LIKE 'cert_gc_v2:%'",
        );
      }
      if (mode == 'D5') {
        await x.state.write('intent_item:${v3Hash(x.q)}:${f.itemId}', {
          'scope': x.q,
          'item_id': f.itemId,
          'identity': x.identity,
          'source_id': 'rep-1',
          'state': 'ready',
          'event_id': f.k,
          'source_revision': 1,
        });
      }
      x.now = x.now.add(const Duration(days: 15));
      if (mode != 'D6') {
        await x.h.reopen();
        await gc().recordReopen(guard: f.AuthorizedGuard(x.scope));
      }
      final out = await gc().gcStep(
        guard: f.AuthorizedGuard(x.scope),
        budgetTime: const Duration(minutes: 1),
      );
      if (mode != 'D3') {
        expect(await x.rawValue('gcres:${f.k}'), originalResolution);
      }
      if (['D3', 'D4', 'D5', 'D6'].contains(mode)) {
        expect(out.deleted, 0);
        expect(calls, 0);
        expect(out.decisions.any((v) => v.rule == mode), true);
      } else if (mode == 'same_copy') {
        expect(out.deleted, 1);
        expect(calls, 1);
        expect(await x.state.read('chdisp:qack:${f.k}'), isNotNull);
      } else {
        expect(
          out.deleted,
          0,
          reason: 'only this exact qack disposition can authorize deletion',
        );
      }
    });
  }
}
