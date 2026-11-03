// Actual approved M1d settlement/GC + M1e disposition/sweep on a file DB.
import '../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, DatabaseException;
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/challenge/challenge_gc_gate.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'campaign/reconcile_gc_r4_fixture.dart' as f;
import 'campaign/reconcile_test_support.dart' as s;
import 'm1d_m1e_test_support.dart';

class _RevokeAfterAudit implements ReconcileUnitGuard {
  _RevokeAfterAudit(this.scene);
  final CombinedScene scene;
  @override
  Future<bool> valid(DatabaseExecutor tx) async =>
      await f.AuthorizedGuard(scene.scope).valid(tx) &&
      (await tx.query(
        'v3_client_state',
        where: 'scope=? AND key=?',
        whereArgs: [scene.scope, 'qevidence:$eventId'],
      )).isEmpty;
}

void main() {
  late CombinedScene x;
  setUp(() async {
    x = CombinedScene();
    await x.open();
  });
  tearDown(() => x.close());

  test(
    'actual S3 producer binds exact UTF-8 stored bytes; no queue/HTTP and no replace',
    () async {
      final raw = ' { "protocol":3, "challenge":null, "text":"합성😀" }\n';
      await x.putRaw('qack:$eventId', raw);
      // A stale caller map must not determine the stored copy's disposition.
      await x.source.h.db.transaction(
        (tx) =>
            x.join.recordQuarantined(SqlV3State(tx, x.scope), eventId, x.ack),
      );
      final row = (await x.state.read('chdisp:qack:$eventId'))!;
      expect(row['reason'], 'no_challenge');
      expect(row['qack_copy'], {
        'schema_version': 1,
        'producer': 'quarantined_copy',
        'state_scope': x.scope,
        'ack_key': 'qack:$eventId',
        'sha256': f.digest(raw),
        'bytes': utf8.encode(raw).length,
      });
      final before = await x.source.rawValue('chdisp:qack:$eventId');
      await x.record();
      expect(await x.source.rawValue('chdisp:qack:$eventId'), before);
      expect(await x.coordinator.store.all(), isEmpty);
      expect(x.network.calls, 0);
      final pin = await x.prepare();
      await x.reopen();
      final out = await x.step();
      expect(out.deleted, 1);
      expect(x.gateCalls, 1);
      expect(out.decisions.any((v) => v.rule == 'D9'), isTrue);
      expect(await x.source.rawValue('gcres:$eventId'), pin);
      expect(await x.source.rawValue('chdisp:qack:$eventId'), before);
      final audit = (await x.state.read('qevidence:$eventId'))!;
      expect(audit['qack_digest'], f.digest(raw));
      expect(audit['qack_bytes'], utf8.encode(raw).length);
      final again = await x.step();
      expect(again.deleted, 0);
      expect(again.decisions.any((v) => v.rule == 'D1'), isTrue);
      expect(x.gateCalls, 1);
    },
  );

  test(
    'D7 missing disposition is reached, then real producer alone unlocks D9',
    () async {
      final before = await x.payloads(), pin = await x.prepare();
      await x.reopen();
      final kept = await x.step();
      expect(kept.deleted, 0);
      expect(kept.decisions.any((v) => v.rule == 'D7'), isTrue);
      expect(x.gateCalls, 1);
      await x.expectKept(before, pin);
      await x.record();
      final out = await x.step();
      expect(out.deleted, 1);
      expect(x.gateCalls, 2);
      expect(await x.state.read('chdisp:qack:$eventId'), isNotNull);
      expect(await x.state.read('quarantined:$eventId'), isNotNull);
      expect(await x.coordinator.store.all(), isEmpty);
    },
  );

  test(
    'explicit Disabled is a control; default Unknown is never the no-gate control',
    () async {
      await x.prepare();
      await x.reopen();
      final unknown = ReconcileGc(
      writeRunner: algorithmSqlRunner((x.source.h.store).db),
        store: x.source.h.store,
        clock: () => x.source.now,
      );
      final a = await x.step(collector: unknown);
      expect(a.deleted, 0);
      expect(a.decisions.any((v) => v.rule == 'D7'), isTrue);
      final disabled = ReconcileGc(
      writeRunner: algorithmSqlRunner((x.source.h.store).db),
        store: x.source.h.store,
        clock: () => x.source.now,
        challengePolicy: GcChallengePolicy.disabled,
      );
      expect((await x.step(collector: disabled)).deleted, 1);
      expect(x.gateCalls, 0);
    },
  );

  test(
    'pre-copy disposition never binds the later first qack, even after record/sweep',
    () async {
      await x.state.remove('qack:$eventId');
      await x.record(noAck: true);
      final initial = await x.source.rawValue('chdisp:qack:$eventId');
      expect(
        (await x.state.read('chdisp:qack:$eventId'))!.containsKey('qack_copy'),
        isFalse,
      );
      await quarantineEntry(
        x.state,
        keyId: eventId,
        body: x.source.qb,
        cachedAck: x.ack,
        reason: 'synthetic',
        sourceReportId: 'rep-1',
        rawSha256: (x.source.input['raw'] as Map)['sha256'],
        supplementSha256: x.source.input['supplement_sha256'],
        connectionId: s.bindConn,
        consentGrantId: s.bindGrant,
        writerEpoch: 1,
        quarantinedAtMs: x.source.now.millisecondsSinceEpoch,
      );
      await x.record();
      await x.coordinator.sweep();
      expect(await x.source.rawValue('chdisp:qack:$eventId'), initial);
      final before = await x.payloads(), pin = await x.prepare();
      await x.reopen();
      final out = await x.step();
      expect(out.deleted, 0);
      expect(x.gateCalls, 1);
      expect(out.decisions.any((v) => v.rule == 'D7'), isTrue);
      await x.expectKept(before, pin);
    },
  );

  for (final label in ['legacy', 'undecodable', 'unknown-kind']) {
    test(
      'D7 $label disposition is not backfilled by record or sweep',
      () async {
        await x.state.write('chdisp:qack:$eventId', {
          'kind': label == 'legacy' ? 'untrusted' : label,
          'reason': 'had_challenge',
        });
        final original = await x.source.rawValue('chdisp:qack:$eventId');
        await x.record();
        await x.coordinator.sweep();
        expect(await x.source.rawValue('chdisp:qack:$eventId'), original);
        final before = await x.payloads(), pin = await x.prepare();
        await x.reopen();
        final out = await x.step();
        expect(out.deleted, 0);
        expect(x.gateCalls, 1);
        expect(out.decisions.any((v) => v.rule == 'D7'), isTrue);
        await x.expectKept(before, pin);
      },
    );
  }

  for (final mode in [
    'whitespace',
    'same JSON different key order',
    'new challenge',
    'undecodable',
    'list',
    'duplicate key',
    'decode sentinel',
  ]) {
    test(
      'D7 exact-copy mismatch: $mode; restoring original bytes deletes',
      () async {
        await x.record();
        final original = await x.source.rawValue('qack:$eventId');
        final pin = await x.prepare();
        await x.reopen();
        final raw = switch (mode) {
          'whitespace' => ' $original\n',
          'same JSON different key order' => encode({
            'challenge': x.ack['challenge'],
            'protocol': 3,
          }),
          'new challenge' => encode({
            'protocol': 3,
            'challenge': {'id': 'changed'},
          }),
          'undecodable' => '{broken',
          'list' => '[]',
          'duplicate key' => '{"protocol":3,"protocol":3}',
          _ => '{"_v3_decode_error":null}',
        };
        await x.putRaw('qack:$eventId', raw);
        final before = await x.payloads();
        final out = await x.step();
        expect(out.deleted, 0);
        expect(x.gateCalls, 1);
        expect(out.decisions.any((v) => v.rule == 'D7'), isTrue);
        await x.expectKept(before, pin);
        await x.putRaw('qack:$eventId', original);
        expect((await x.step()).deleted, 1);
      },
    );
  }

  final mutations = <String, void Function(Map<String, Object?>)>{
    'reason int': (v) => v['reason'] = 7,
    'id list': (v) => v['id'] = [],
    'reason absent': (v) => v.remove('reason'),
    'kind unknown': (v) => v['kind'] = 'future',
    'kind undecodable': (v) => v['kind'] = 'undecodable',
    'reason other string': (v) => v['reason'] = 'no_challenge',
    'binding absent': (v) => v.remove('qack_copy'),
    'binding list': (v) => v['qack_copy'] = [],
    'version float': (v) => (v['qack_copy'] as Map)['schema_version'] = 1.0,
    'version future': (v) => (v['qack_copy'] as Map)['schema_version'] = 2,
    'wrong scope': (v) => (v['qack_copy'] as Map)['state_scope'] = 'a' * 64,
    'wrong ack key': (v) => (v['qack_copy'] as Map)['ack_key'] = 'qack:other',
    'digest absent': (v) => (v['qack_copy'] as Map).remove('sha256'),
    'digest mismatch': (v) => (v['qack_copy'] as Map)['sha256'] = 'f' * 64,
    'bytes float': (v) => (v['qack_copy'] as Map)['bytes'] = 1.0,
    'bytes mismatch': (v) => (v['qack_copy'] as Map)['bytes'] = 1,
    'producer absent': (v) => (v['qack_copy'] as Map).remove('producer'),
    'producer unknown': (v) => (v['qack_copy'] as Map)['producer'] = 'legacy',
  };
  for (final m in mutations.entries) {
    test(
      'D7 typed disposition ${m.key}; valid restoration is positive control',
      () async {
        await x.record();
        final original = await x.source.rawValue('chdisp:qack:$eventId');
        final pin = await x.prepare();
        await x.reopen();
        await x.source.mutate('chdisp:qack:$eventId', m.value);
        final before = await x.payloads();
        final out = await x.step();
        expect(out.deleted, 0);
        expect(x.gateCalls, 1);
        expect(out.decisions.any((v) => v.rule == 'D7'), isTrue);
        await x.expectKept(before, pin);
        await x.putRaw('chdisp:qack:$eventId', original);
        expect((await x.step()).deleted, 1);
      },
    );
  }

  for (final raw in [
    '{broken',
    '[]',
    'null',
    '{"kind":"untrusted","kind":"none"}',
  ]) {
    test('D7 malformed disposition raw $raw is local Keep', () async {
      await x.putRaw('chdisp:qack:$eventId', raw);
      final before = await x.payloads(), pin = await x.prepare();
      await x.reopen();
      final out = await x.step();
      expect(out.deleted, 0);
      expect(x.gateCalls, 1);
      expect(out.decisions.any((v) => v.rule == 'D7'), isTrue);
      await x.expectKept(before, pin);
    });
  }

  for (final rule in ['C0', 'C2', 'C4', 'D3', 'D4', 'D5', 'D6']) {
    test(
      '$rule rejects before adapter; disposition cannot bypass M1d proof',
      () async {
        await x.record();
        if (rule == 'C0') {
          final out = await x.step(authorized: false);
          expect(out.deleted, 0);
          expect(out.recorded, 0);
          expect(out.decisions.single.rule, rule);
          expect(x.gateCalls, 0);
          return;
        }
        if (rule == 'C2') {
          await x.source.mutate(
            'qbatch:$eventId',
            (v) => ((v['events'] as List).single as Map)['writer_epoch'] = 1.0,
          );
        }
        if (rule == 'C4') {
          await x.source.h.db.delete(
            'campaign_reconcile_rec',
            where: "rec_key LIKE 'cert_gc_v2:%'",
          );
        }
        if (rule == 'C2' || rule == 'C4') {
          final out = await x.step();
          expect(out.deleted, 0);
          expect(out.recorded, 0);
          expect(out.decisions.any((v) => v.rule == rule), isTrue);
          expect(x.gateCalls, 0);
          return;
        }
        final pin = await x.prepare();
        if (rule == 'D3') {
          await x.source.mutate('gcres:$eventId', (v) => v.remove('tuple'));
        }
        if (rule == 'D4') {
          await x.source.h.db.delete(
            'campaign_reconcile_rec',
            where: "rec_key LIKE 'cert_gc_v2:%'",
          );
        }
        if (rule == 'D5') {
          await x.state.write('intent_item:${v3Hash(x.source.q)}:${f.itemId}', {
            'scope': x.source.q,
            'item_id': f.itemId,
            'identity': x.source.identity,
            'source_id': 'rep-1',
            'state': 'ready',
            'event_id': eventId,
            'source_revision': 1,
          });
        }
        if (rule == 'D6') {
          x.source.now = x.source.now.add(const Duration(days: 15));
        } else {
          await x.reopen();
        }
        final before = await x.payloads();
        final out = await x.step();
        expect(out.deleted, 0);
        expect(x.gateCalls, 0);
        expect(out.decisions.any((v) => v.rule == rule), isTrue);
        if (rule != 'D3') await x.expectKept(before, pin);
      },
    );
  }

  test(
    'S3 disposition and copy-binding share ACK transaction rollback',
    () async {
      await x.state.remove('qack:$eventId');
      await expectLater(
        x.source.h.db.transaction((tx) async {
          final st = SqlV3State(tx, x.scope);
          await st.write('qack:$eventId', x.ack);
          await x.join.recordQuarantined(st, eventId, x.ack);
          expect(
            (await st.read('chdisp:qack:$eventId'))!['qack_copy'],
            isNotNull,
          );
          throw StateError('rollback after provenance write');
        }),
        throwsStateError,
      );
      expect(await x.state.read('qack:$eventId'), isNull);
      expect(await x.state.read('chdisp:qack:$eventId'), isNull);
    },
  );

  test(
    'real SQL read failure in adapter is storage rollback, not D7 false',
    () async {
      await x.record();
      final before = await x.payloads(), pin = await x.prepare();
      await x.reopen();
      final collector = x.gc(
        gate: (tx, scope, id) async {
          x.gateCalls++;
          await tx.execute(
            'ALTER TABLE v3_client_state RENAME TO unavailable_copy_store',
          );
          return m1eChdispGateForGc(tx, scope, id);
        },
      );
      final out = await x.step(collector: collector);
      expect(out.deleted, 0);
      expect(x.gateCalls, 1);
      expect(out.decisions.any((v) => v.rule == 'C1'), isTrue);
      expect(out.decisions.any((v) => v.rule == 'D7'), isFalse);
      await x.expectKept(before, pin);
      expect((await x.step()).deleted, 1);
    },
  );

  test(
    'real SQL producer failure does not leave copy-bound permission',
    () async {
      await x.source.h.db.execute(
        "CREATE TRIGGER fail_disposition BEFORE INSERT ON v3_client_state "
        "WHEN NEW.key='chdisp:qack:$eventId' BEGIN SELECT RAISE(ABORT,'injected'); END",
      );
      final before = await x.payloads();
      await expectLater(x.record(), throwsA(isA<DatabaseException>()));
      expect(await x.state.read('chdisp:qack:$eventId'), isNull);
      for (final e in before.entries) {
        expect(await x.source.rawValue(e.key), e.value);
      }
    },
  );

  test(
    'D10 post-guard rollback preserves exact copies, disposition and immutable resolution',
    () async {
      await x.record();
      final before = await x.payloads(), pin = await x.prepare();
      final disp = await x.source.rawValue('chdisp:qack:$eventId');
      await x.reopen();
      final out = await x.step(guard: _RevokeAfterAudit(x));
      expect(out.deleted, 0);
      expect(x.gateCalls, 1);
      expect(out.decisions.any((v) => v.rule == 'D10'), isTrue);
      await x.expectKept(before, pin);
      expect(await x.source.rawValue('chdisp:qack:$eventId'), disp);
      expect((await x.step()).deleted, 1);
    },
  );

  for (final order in ['GC first', 'sweep first', 'concurrent']) {
    test(
      'actual deletion + sweep + queue + three due owners: $order',
      () async {
        final pin = await x.prepare();
        await x.reopen();
        final c = x.coordinator;
        if (order == 'GC first') {
          final kept = await x.step();
          expect(kept.deleted, 0);
          expect(kept.decisions.any((v) => v.rule == 'D7'), isTrue);
          await c.sweep();
        } else if (order == 'sweep first') {
          await c.sweep();
        }
        final results = await Future.wait<Object?>([
          x.step(),
          c.sweep(),
          nextReconcileDue(
            x.source.h.store,
            s.keyOf(),
            now: x.source.now,
            uploadPause: true,
          ),
          nextGcDue(x.source.h.store, now: x.source.now),
          c.challengeNextRun(),
          x.source.h.db.transaction(
            (tx) => ChallengeStore(tx, x.scope).enqueueFromAck(
              uploadRequestId: '88888888-8888-4888-8888-888888888888',
              ack: x.ack,
              now: x.source.now,
            ),
          ),
        ]).timeout(const Duration(seconds: 30));
        final first = results[0] as GcResult, second = await x.step();
        expect(first.deleted + second.deleted, 1);
        expect(x.gateCalls, greaterThanOrEqualTo(1));
        expect(await x.source.rawValue('gcres:$eventId'), pin);
        expect(await x.state.read('qack:$eventId'), isNull);
        expect(await x.state.read('qbatch:$eventId'), isNull);
        expect(await x.state.read('qevidence:$eventId'), isNotNull);
        expect(await x.state.read('chdisp:qack:$eventId'), isNotNull);
        expect((await c.store.all()).length, 1);
        expect(x.network.calls, 0);
        expect(results[2], isA<Due>());
        expect(results[3], isA<Due>());
      },
    );
  }

  test(
    'malformed first disposition is local D7; later valid candidate still deletes',
    () async {
      const other = '33333333-3333-4333-8333-333333333332';
      final qb = jsonDecode(encode(x.source.qb)) as Map<String, Object?>;
      ((qb['events'] as List).single as Map)['event_id'] = other;
      await quarantineEntry(
        x.state,
        keyId: other,
        body: qb,
        cachedAck: x.ack,
        reason: 'synthetic',
        sourceReportId: 'rep-1',
        rawSha256: (x.source.input['raw'] as Map)['sha256'],
        supplementSha256: x.source.input['supplement_sha256'],
        connectionId: s.bindConn,
        consentGrantId: s.bindGrant,
        writerEpoch: 1,
        quarantinedAtMs: x.source.now.millisecondsSinceEpoch,
      );
      await repairQuarantined(x.state, other);
      await x.record();
      await x.record(id: other);
      await x.source.mutate('chdisp:qack:$eventId', (v) => v['reason'] = 7);
      final before = await x.payloads(), pin = await x.prepare(candidates: 2);
      await x.reopen();
      final out = await x.step();
      expect(out.deleted, 1);
      expect(x.gateCalls, 2);
      expect(
        out.decisions.any((v) => v.eventId == eventId && v.rule == 'D7'),
        isTrue,
      );
      expect(
        out.decisions.any((v) => v.eventId == other && v.rule == 'D9'),
        isTrue,
      );
      await x.expectKept(before, pin);
      expect(await x.state.read('qack:$other'), isNull);
      expect(await x.state.read('qbatch:$other'), isNull);
    },
  );
  for (final raw in [
    '{broken',
    '[]',
    '{"challenge":null,"challenge":{}}',
    '{"nested":{"x":1,"\\u0078":2}}',
    '{"_v3_decode_error":"synthetic"}',
    '{"padding":"${'x' * (3 * 1024 * 1024)}"}',
  ]) {
    test(
      'S3 undecodable copy has no binding (${raw.length} bytes prefix ${raw.substring(0, raw.length > 20 ? 20 : raw.length)})',
      () async {
        await x.putRaw('qack:$eventId', raw);
        await x.record();
        final disp = (await x.state.read('chdisp:qack:$eventId'))!;
        expect(disp['kind'], 'undecodable');
        expect(disp.containsKey('qack_copy'), isFalse);
        final before = await x.payloads(), pin = await x.prepare();
        await x.reopen();
        final result = await x.step();
        expect(result.deleted, 0);
        expect(x.gateCalls, 1);
        expect(result.decisions.any((v) => v.rule == 'D7'), isTrue);
        await x.expectKept(before, pin);
      },
    );
  }
}
