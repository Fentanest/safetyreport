import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_codec.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_rules.dart';
import 'package:safetyreport/community/campaign/reconcile_gc_schema.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'reconcile_gc_r4_fixture.dart';
import 'reconcile_test_support.dart' as s;

void main() {
  Future<int> eligible(Scene f, {ReconcileGc? gc}) async {
    final g = gc ?? f.gc(), auth = AuthorizedGuard(f.scope);
    await g.recordReopen(guard: auth);
    final first = await g.gcStep(
      guard: auth,
      budgetTime: const Duration(minutes: 1),
    );
    if (first.recorded > 0) expect(first.deleted, 0);
    f.now = f.now.add(const Duration(days: 15));
    await f.h.reopen();
    final reopened = ReconcileGc(
      writeRunner: algorithmSqlRunner((f.h.store).db),
      store: f.h.store,
      normalEvidence: g.normalEvidence,
      chdispGate: g.chdispGate,
      challengePolicy: g.challengePolicy,
      clock: () => f.now,
      minAge: g.minAge,
    );
    await reopened.recordReopen(guard: auth);
    final second = await reopened.gcStep(
      guard: auth,
      budgetTime: const Duration(minutes: 1),
    );
    return first.deleted + second.deleted;
  }

  Future<void> record(Scene f) async {
    final g = f.gc();
    await g.recordReopen(guard: AuthorizedGuard(f.scope));
    expect(
      (await g.gcStep(
        guard: AuthorizedGuard(f.scope),
        budgetTime: const Duration(minutes: 1),
      )).recorded,
      1,
    );
  }

  Future<void> preserved(Scene f, String qb, String ack) async {
    expect(await f.rawValue('qbatch:$k'), qb);
    expect(await f.rawValue('qack:$k'), ack);
    expect(await f.state.read('qevidence:$k'), isNull);
  }

  test(
    'fixed event/supplement/observation/request schemas match compiled verifier data',
    () {
      for (final e in gcWireSchemas.entries) {
        final source = jsonDecode(
          File('contracts/community-ingest-v3/${e.key}').readAsStringSync(),
        );
        expect(
          campaignCanonicalDigest(e.value),
          campaignCanonicalDigest(source),
        );
      }
      expect(
        () => (gcWireSchemas['event.schema.json'] as Map)['type'] = 'array',
        throwsUnsupportedError,
      );
    },
  );
  test(
    'strict object decoding rejects nested/escaped duplicate keys and malformed variants',
    () {
      for (final raw in [
        '{"x":1,"x":1}',
        '{"x":{"a":1,"\\u0061":2}}',
        '[]',
        'null',
        '"object"',
        '{"x":1e999}',
      ]) {
        expect(decodeGcObject(raw).kind, GcDecodeKind.malformed, reason: raw);
      }
      expect(decodeGcObject(null).kind, GcDecodeKind.missing);
    },
  );
  final targetCases = <String, void Function(Map<String, Object?>)>{
    'raw body duplicated key': (m) {
      final e = (m['events'] as List).single as Map;
      final raw = e['raw'] as Map;
      raw['body'] = '{"result":{"x":1,"x":2}}';
      raw['sha256'] = digest(raw['body'] as String);
      raw['size'] = utf8.encode(raw['body'] as String).length;
    },
    'raw invalid result': (m) {
      final e = (m['events'] as List).single as Map;
      final raw = e['raw'] as Map;
      raw['body'] = '{"result":[]}';
      raw['sha256'] = digest(raw['body'] as String);
      raw['size'] = utf8.encode(raw['body'] as String).length;
    },
    'supplement unknown key with matching digest': (m) {
      final e = (m['events'] as List).single as Map;
      (e['supplement'] as Map)['unknown'] = true;
      e['supplement_sha256'] = v3Hash(e['supplement']);
    },
    'supplement required nullable absent': (m) {
      final e = (m['events'] as List).single as Map;
      (e['supplement'] as Map).remove('rating');
      e['supplement_sha256'] = v3Hash(e['supplement']);
    },
    'supplement float integer': (m) {
      final e = (m['events'] as List).single as Map;
      (e['supplement'] as Map)['photo_count'] = 1.0;
      e['supplement_sha256'] = v3Hash(e['supplement']);
    },
    'event calendar invalid': (m) =>
        ((m['events'] as List).single as Map)['captured_at'] =
            '2026-02-30T12:00:00Z',
    'raw missing source': (m) =>
        (((m['events'] as List).single as Map)['raw'] as Map).remove('source'),
    'metadata required nullable absent': (m) =>
        (((m['events'] as List).single as Map)['metadata'] as Map).remove(
          'collected_at',
        ),
  };
  for (final c in targetCases.entries) {
    test(
      'C2 schema alone rejects ${c.key}; restoration deletes exactly once',
      () async {
        final f = Scene();
        await f.open();
        addTearDown(f.close);
        final original = await f.rawValue('qbatch:$k'),
            marker = await f.rawValue('quarantined:$k');
        await f.mutate('qbatch:$k', c.value);
        final bad = (await f.state.read('qbatch:$k'))!;
        final e = (bad['events'] as List).single as Map;
        await f.mutate('quarantined:$k', (m) {
          m['raw_sha256'] = (e['raw'] as Map)['sha256'];
          m['supplement_sha256'] = e['supplement_sha256'];
        });
        expect(
          decodeQuarantineTarget(
            stateScope: f.scope,
            eventId: k,
            qbatchRaw: await f.rawValue('qbatch:$k'),
            markerRaw: await f.rawValue('quarantined:$k'),
          ),
          isNull,
        );
        final qb = await f.rawValue('qbatch:$k'),
            ack = await f.rawValue('qack:$k');
        expect(await eligible(f), 0);
        await preserved(f, qb, ack);
        await f.putRaw('qbatch:$k', original);
        await f.putRaw('quarantined:$k', marker);
        expect(await eligible(f), 1);
      },
    );
  }
  const tupleFields = [
    'state_scope',
    'owner',
    'dataset',
    'local',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'source_report_key',
    'content_revision',
    'raw_sha256',
    'supplement_sha256',
  ];
  for (final field in tupleFields) {
    for (final mode in ['missing', 'wrong_type']) {
      test(
        'D3 saved tuple $field $mode cannot be substituted by digest',
        () async {
          final f = Scene();
          await f.open();
          addTearDown(f.close);
          await record(f);
          final original = await f.rawValue('gcres:$k');
          await f.mutate('gcres:$k', (m) {
            final t = m['tuple'] as Map;
            if (mode == 'missing') {
              t.remove(field);
            } else {
              t[field] = field == 'writer_epoch' || field == 'content_revision'
                  ? 1.0
                  : false;
            }
            m['tuple_digest_v2'] = campaignCanonicalDigest({
              'version': 2,
              ...t,
            });
          });
          final corrupted = await f.rawValue('gcres:$k'),
              qb = await f.rawValue('qbatch:$k'),
              ack = await f.rawValue('qack:$k');
          expect(await eligible(f), 0);
          expect(await f.rawValue('gcres:$k'), corrupted);
          await preserved(f, qb, ack);
          await f.putRaw('gcres:$k', original);
          expect(await eligible(f), 1);
        },
      );
    }
  }
  for (final field in ['attempt_seq', 'request_id', 'local', 'copy_digest']) {
    test('D4 typed pinned GR-C $field and exact copy required', () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await record(f);
      final original = await f.rawValue('gcres:$k');
      await f.mutate(
        'gcres:$k',
        (m) => (m['proof_ref'] as Map)[field] = field == 'attempt_seq'
            ? 1.0
            : null,
      );
      expect(await eligible(f), 0);
      await f.putRaw('gcres:$k', original);
      expect(await eligible(f), 1);
    });
  }
  for (final field in [
    'canonical_body',
    'body_digest',
    'sequence',
    'attempt_seq',
    'phase_ms',
    'phase_digest',
    'device_only',
  ]) {
    test('C4 request $field strict validation is local Unproved', () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      final rid = f.h.transport.bodies.single['request_id'] as String,
          rec = RecStore(f.h.db),
          run = s.keyOf().stableId;
      final original = (await rec.get(run, 1, 'req:$rid'))!;
      final bad = (jsonDecode(jsonEncode(original)) as Map)
          .cast<String, Object?>();
      bad[field] = field == 'canonical_body'
          ? []
          : field == 'sequence' || field == 'attempt_seq' || field == 'phase_ms'
          ? 1.0
          : null;
      await rec.put(run, 1, 'req:$rid', bad, f.now);
      expect(await eligible(f), 0);
      await RecStore(f.h.db).put(run, 1, 'req:$rid', original, f.now);
      expect(await eligible(f), 1);
    });
  }
  for (final raw in ['{"n":1.0}', '{"n":-1}', '{}', 'null']) {
    test('C6 missing/malformed reopen $raw is never zero-filled', () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await f.h.db.insert('campaign_reconcile_rec', {
        'run_key': recGlobalRun,
        'attempt_seq': 0,
        'rec_key': 'reopen',
        'value_json': raw,
        'updated_ms': f.now.millisecondsSinceEpoch,
      });
      final g = f.gc();
      await g.recordReopen(guard: AuthorizedGuard(f.scope));
      final result = await g.gcStep(guard: AuthorizedGuard(f.scope));
      expect(result.recorded, 0);
      expect(result.deleted, 0);
      expect(
        (await f.h.db.query(
          'campaign_reconcile_rec',
          where: 'run_key=? AND rec_key=?',
          whereArgs: [recGlobalRun, 'reopen'],
        )).single['value_json'],
        raw,
      );
    });
  }
  test(
    'C0 missing or trivial authority has no metadata/payload writes',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      final before = await f.h.db.query(
        'campaign_reconcile_rec',
        orderBy: 'rec_key',
      );
      final result = await f.gc().gcStep();
      expect(result.recorded, 0);
      expect(result.deleted, 0);
      expect(result.decisions.single.rule, 'C0');
      expect(
        await f.h.db.query('campaign_reconcile_rec', orderBy: 'rec_key'),
        before,
      );
    },
  );
  test(
    'D7 explicit policies and exact qack digest stay independent of resolution',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      final unknown = f.gc(gate: false);
      expect(await eligible(f, gc: unknown), 0);
      final strict = ReconcileGc(
      writeRunner: algorithmSqlRunner((f.h.store).db),
        store: f.h.store,
        clock: () => f.now,
        challengePolicy: GcChallengePolicy.requireDisposition,
      );
      expect(await eligible(f, gc: strict), 0);
      final disabled = ReconcileGc(
      writeRunner: algorithmSqlRunner((f.h.store).db),
        store: f.h.store,
        clock: () => f.now,
        challengePolicy: GcChallengePolicy.disabled,
      );
      expect(await eligible(f, gc: disabled), 1);
    },
  );
  test('D7 changed qack bytes cannot reuse the previous disposition', () async {
    final f = Scene();
    await f.open();
    addTearDown(f.close);
    await record(f);
    final original = await f.rawValue('qack:$k');
    await f.putRaw('qack:$k', '{"protocol":3,"new":true}');
    expect(await eligible(f), 0);
    await f.putRaw('qack:$k', original);
    expect(await eligible(f), 1);
  });
  test(
    'D1 collected audit is idempotent; qack reappearance is SourceMissing, not delete',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      expect(await eligible(f), 1);
      final result = await f.gc().gcStep(guard: AuthorizedGuard(f.scope));
      expect(result.deleted, 0);
      expect(result.decisions.any((d) => d.rule == 'D1'), isTrue);
      await f.state.write('qack:$k', {'new': true});
      final next = await f.gc().gcStep(guard: AuthorizedGuard(f.scope));
      expect(next.deleted, 0);
      expect(next.decisions.any((d) => d.rule == 'D2'), isTrue);
      expect(await f.state.read('qack:$k'), isNotNull);
    },
  );
  test(
    'D9/D10 actual audit/delete SQL failures roll back both payloads and counters',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await record(f);
      f.now = f.now.add(const Duration(days: 15));
      await f.h.reopen();
      await f.gc().recordReopen(guard: AuthorizedGuard(f.scope));
      final qb = await f.rawValue('qbatch:$k'),
          ack = await f.rawValue('qack:$k');
      for (final target in ['qevidence:', 'qack:', 'qbatch:']) {
        await f.h.db.execute(
          "CREATE TRIGGER fail_write BEFORE ${target == 'qevidence:' ? 'INSERT' : 'DELETE'} ON v3_client_state WHEN ${target == 'qevidence:' ? 'NEW' : 'OLD'}.key='$target$k' BEGIN SELECT RAISE(ABORT,'write failure'); END",
        );
        final result = await f.gc().gcStep(guard: AuthorizedGuard(f.scope));
        expect(result.deleted, 0);
        expect(result.recorded, 0);
        expect(result.decisions.last.rule, 'D10');
        await preserved(f, qb, ack);
        await f.h.db.execute('DROP TRIGGER fail_write');
      }
      expect((await f.gc().gcStep(guard: AuthorizedGuard(f.scope))).deleted, 1);
    },
  );
  for (final field in [
    'schema_version',
    'verifier_version',
    'created_ms',
    'reopen_at_create',
  ]) {
    test('D3/D6 $field float does not pass equality', () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await record(f);
      final before = await f.rawValue('gcres:$k');
      await f.mutate(
        'gcres:$k',
        (m) => m[field] = (m[field] as num).toDouble(),
      );
      expect(await eligible(f), 0);
      await f.putRaw('gcres:$k', before);
      expect(await eligible(f), 1);
    });
  }
  for (final field in ['source_report_id', 'writer_epoch', 'requested']) {
    test(
      'R1/R5 repair $field is required and typed; repair never releases L',
      () async {
        final f = Scene();
        await f.open(barrier: true);
        addTearDown(f.close);
        final before = await f.rawValue('repair:$k');
        await f.mutate(
          'repair:$k',
          (m) => m[field] = field == 'writer_epoch' ? 1.0 : null,
        );
        expect(await eligible(f), 0);
        await f.putRaw('repair:$k', before);
        expect(await eligible(f), 1);
      },
    );
  }
  for (final field in [
    'raw',
    'binding',
    'ack_request',
    'ack_digest',
    'content_revision',
  ]) {
    test(
      'R4/R5 delivered tracking $field cannot be released by flags',
      () async {
        final f = Scene();
        await f.open();
        addTearDown(f.close);
        await f.addRef(delivered: true);
        final before = await f.rawValue('tracking:$k');
        await f.mutate('tracking:$k', (m) {
          if (field == 'raw') {
            ((m['event'] as Map)['raw'] as Map)['sha256'] = 'f' * 64;
          }
          if (field == 'binding') {
            (m['binding'] as Map)['writer_epoch'] = 1.0;
          }
          if (field == 'ack_request') {
            (m['ack'] as Map)['request_id'] =
                'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
          }
          if (field == 'ack_digest') {
            (m['ack'] as Map)['request_digest'] = 'f' * 64;
          }
          if (field == 'content_revision') {
            ((((m['ack'] as Map)['results'] as List).single as Map)['content']
                    as Map)['content_revision'] =
                1.0;
          }
        });
        expect(await eligible(f), 0);
        await f.putRaw('tracking:$k', before);
        expect(await eligible(f), 1);
      },
    );
  }
  test(
    'R4 existing queue mismatch is not prune; complete L/E survives real prune',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      await f.addRef(queueMismatch: true);
      expect(await eligible(f), 0);
      await f.h.db.delete(
        'v3_source_queue',
        where: 'scope=? AND item_id=?',
        whereArgs: [f.q, itemId],
      );
      expect(await eligible(f), 1);
    },
  );
  test(
    'R8 settlement address is checked before excluding another event',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      const other = '33333333-3333-4333-8333-333333333332',
          item = '99999999-9999-4999-8999-999999999992';
      final row = {
        'scope': f.q,
        'item_id': item,
        'source_id': 'rep-1',
        'identity': f.identity,
        'state': 'ready',
        'event_id': other,
        'kind': 'quarantinedDurable',
        'reference': 'quarantined:$other',
      };
      final bad = 'settlement:${'a' * 64}:$item';
      await f.state.write(bad, row);
      expect(await eligible(f), 0);
      await f.state.remove(bad);
      await f.state.write('settlement:${v3Hash(f.q)}:$item', row);
      expect(
        (await auditReferences(
          f.h.db,
          decodeQuarantineTarget(
            stateScope: f.scope,
            eventId: k,
            qbatchRaw: await f.rawValue('qbatch:$k'),
            markerRaw: await f.rawValue('quarantined:$k'),
          )!,
          localId,
        )).verdict,
        RefVerdict.notRelevant,
      );
      expect(await eligible(f), 1);
    },
  );
  final normalCases = <String, void Function(Map<String, Object?>)>{
    'request_id': (m) =>
        m['request_id'] = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    'request_digest': (m) => m['request_digest'] = 'f' * 64,
    'owner': (m) => m['account_id'] = null,
    'binding': (m) => (m['binding'] as Map)['writer_epoch'] = 1.0,
    'revision': (m) => (m['event'] as Map)['source_revision'] = 1.0,
    'ack_receipt': (m) =>
        (((m['ack'] as Map)['results'] as List).single as Map)['receipt_id'] =
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  };
  for (final c in normalCases.entries) {
    test(
      'GR-N ${c.key} provenance required with valid target and producer control',
      () async {
        final f = Scene();
        await f.open(certified: false, normalProof: true);
        addTearDown(f.close);
        final key = 'tracking:${f.e2}', original = await f.rawValue(key);
        await f.mutate(key, c.value);
        expect(await eligible(f), 0);
        await f.putRaw(key, original);
        expect(await eligible(f), 1);
      },
    );
  }
  test(
    'G24 closed historical attempt requires its own archive; never current fix substitution',
    () async {
      final f = Scene();
      await f.open(certified: false);
      addTearDown(f.close);
      final run = (await f.h.store.loadRun(s.keyOf()))!;
      final fix = CampaignManifestFix(
        manifestVersion: run.checkpoint['manifest_version'] as String,
        manifestSha256: run.checkpoint['manifest_sha256'] as String,
        totalPages: run.checkpoint['total_pages'] as int,
        totalItems: run.checkpoint['total_items'] as int,
        pageShas: (run.checkpoint['page_shas'] as List).cast<String>(),
      );
      final item = CampaignItem(
        sourceReportKey: v3SourceKey('rep-1'),
        contentRevision: 1,
        rawSha256: (f.input['raw'] as Map)['sha256'] as String,
        supplementSha256: f.input['supplement_sha256'] as String,
        state: 'candidate',
        exclusionReason: null,
      );
      f.h.transport.handler = (_) async => f.h.accountPending(
        fix,
        target: 1,
        unresolved: 1,
        missing: [1],
        next: 'a' * 64,
        device: f.h.deviceComplete(fix, [item]),
      );
      await f.h.step();
      expect(
        await f.h.rec('cert_gc_v2:99999999-9999-4999-8999-999999999999'),
        isNotNull,
      );
      await f.h.store.rollAttempt(
        s.keyOf(),
        reason: 'rollover',
        expectedSeq: 1,
        now: f.h.clock,
      );
      final closed = (await f.h.db.query(
        'campaign_attempts',
        where: 'run_key=? AND attempt_seq=1',
        whereArgs: [s.keyOf().stableId],
      )).single;
      final archive = closed['archived_checkpoint_json'];
      expect(archive, isA<String>());
      await f.h.db.update(
        'campaign_attempts',
        {'archived_checkpoint_json': null},
        where: 'run_key=? AND attempt_seq=1',
        whereArgs: [s.keyOf().stableId],
      );
      await f.h.db.update(
        'campaign_runs',
        {'checkpoint_json': archive},
        where: 'run_key=?',
        whereArgs: [s.keyOf().stableId],
      );
      expect(await eligible(f), 0);
      await f.h.db.update(
        'campaign_attempts',
        {'archived_checkpoint_json': archive},
        where: 'run_key=? AND attempt_seq=1',
        whereArgs: [s.keyOf().stableId],
      );
      expect(await eligible(f), 1);
      expect((await f.h.store.loadRun(s.keyOf()))!.attemptSeq, 2);
      expect((await f.h.store.loadRun(s.keyOf()))!.state, isNot('complete'));
    },
  );
  test(
    'G39 malformed target and malformed GR-C never starve independent normal proof',
    () async {
      final f = Scene();
      await f.open(normalProof: true);
      addTearDown(f.close);
      const bad = '33333333-3333-4333-8333-333333333330';
      final qb = (jsonDecode(jsonEncode(f.qb)) as Map).cast<String, Object?>();
      ((qb['events'] as List).single as Map)['event_id'] = bad;
      ((qb['events'] as List).single as Map)['writer_epoch'] = 1.0;
      await f.state.write(
        'quarantined:$bad',
        (await f.state.read('quarantined:$k'))!,
      );
      await f.state.write('qbatch:$bad', qb);
      final badBefore = await f.rawValue('qbatch:$bad');
      final rid = f.h.transport.bodies.single['request_id'] as String;
      final rec = RecStore(f.h.db),
          request = (await rec.get(s.keyOf().stableId, 1, 'req:$rid'))!;
      request['canonical_body'] = [];
      await rec.put(s.keyOf().stableId, 1, 'req:$rid', request, f.now);
      expect(await eligible(f), 1);
      expect(await f.rawValue('qbatch:$bad'), badBefore);
    },
  );
  test(
    'C0 quota observation without authority is read-only even above limits',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      final batch = f.h.db.batch();
      for (var i = 0; i < 1001; i++) {
        batch.insert('v3_client_state', {
          'scope': f.scope,
          'key': 'qbatch:synthetic$i',
          'value': '{}',
        });
      }
      await batch.commit(noResult: true);
      final before = await f.h.db.query(
        'campaign_reconcile_rec',
        orderBy: 'run_key,attempt_seq,rec_key',
      );
      final observation = await ReconcileGc(
      writeRunner: algorithmSqlRunner((f.h.store).db),
        store: f.h.store,
      ).evaluateQuota(f.h.db);
      expect(observation.softExceeded, isTrue);
      expect(
        await f.h.db.query(
          'campaign_reconcile_rec',
          orderBy: 'run_key,attempt_seq,rec_key',
        ),
        before,
      );
    },
  );
  test(
    'C6 malformed control generations are not coerced into writable state',
    () async {
      final f = Scene();
      await f.open();
      addTearDown(f.close);
      final rec = RecStore(f.h.db);
      await rec.put(recGlobalRun, 0, 'gc_state', {
        'req_gen': 1.0,
        'eval_gen': 0,
        'next_ms': null,
      }, f.now);
      final before = await f.h.db.query(
        'campaign_reconcile_rec',
        orderBy: 'run_key,attempt_seq,rec_key',
      );
      final result = await f.gc().gcStep(guard: AuthorizedGuard(f.scope));
      expect(result.recorded, 0);
      expect(result.deleted, 0);
      expect(result.decisions.single.rule, 'C6');
      expect(
        await f.h.db.query(
          'campaign_reconcile_rec',
          orderBy: 'run_key,attempt_seq,rec_key',
        ),
        before,
      );
    },
  );
  test(
    'GR-N raw ACK provenance cannot contradict cached tracking or be pruned away',
    () async {
      final f = Scene();
      await f.open(certified: false, normalProof: true);
      addTearDown(f.close);
      final key = 'ack:${f.e2}', original = await f.rawValue(key);
      await f.mutate(key, (m) => m['request_digest'] = 'f' * 64);
      expect(await eligible(f), 0);
      await f.state.remove(key);
      expect(await eligible(f), 0);
      await f.h.db.rawInsert(
        'INSERT INTO v3_client_state(scope,key,value) VALUES(?,?,?)',
        [f.scope, key, original],
      );
      expect(await eligible(f), 1);
    },
  );
}
