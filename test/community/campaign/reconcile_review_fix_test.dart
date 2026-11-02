// Reviewer(sol) mobile-m1d-e4241f5a 반례 재현(수정 없이 통과해야 하고 e4241f5a에서는 실패):
// P2-A 다른 scope/binding 증명서로 삭제 / P2-B intent_item 참조 / P2-C 영구 보존 20건 starvation /
// P2-D Retry-After의 run 단위 하한 / P2-E 필수 certificate 필드 / P3-A late 요약 2KiB.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_cert.dart';
import 'package:safetyreport/community/campaign/reconcile_constants.dart';
import 'package:safetyreport/community/campaign/reconcile_decide.dart';
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;

import 'reconcile_test_support.dart';

final myScope = v3StateScope(owner: accountId, dataset: 'd' * 64, local: 'local-1');

void main() {
  late Harness h;
  late DateTime now;
  late List<CampaignItem> gitems;
  late CampaignManifestFix fix;

  Map<String, Object?> body({
    String account = accountId,
    String dataset = 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
    String conn = 'conn',
    String grant = 'grant',
    int epoch = 1,
    String sid = 'rep-1',
    int rev = 1,
  }) =>
      {
        'account_id': account,
        'dataset_key': dataset,
        'connection_id': conn,
        'consent_grant_id': grant,
        'writer_epoch': epoch,
        'events': [
          {
            'source_report_id': sid,
            'source_revision': rev,
            'raw': {'sha256': 'a' * 64},
            'supplement_sha256': 'b' * 64,
          }
        ],
      };

  Future<void> put(String scope, String key, Map<String, Object?> v) => h.db.insert(
      'v3_client_state', {'scope': scope, 'key': key, 'value': jsonEncode(v)});
  Future<bool> has(String scope, String key) async => (await h.db.query('v3_client_state',
          where: 'scope=? AND key=?', whereArgs: [scope, key]))
      .isNotEmpty;

  ReconcileGc gc() =>
      ReconcileGc(store: h.store, clock: () => now);

  /// gcres 기록 → 14일 + reopen → 삭제를 시도한다. 삭제된 건수.
  Future<int> gcFully(ReconcileGc g) async {
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    now = now.add(const Duration(days: 15));
    return (await g.gcStep()).deleted;
  }

  setUp(() async {
    h = await Harness.create();
    now = t0;
    await SqlV3State(h.db, myScope).initialize();
    gitems = [
      CampaignItem(
          sourceReportKey: v3SourceKey('rep-1'),
          rawSha256: 'a' * 64,
          supplementSha256: 'b' * 64,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null),
    ];
    fix = await h.start(items: gitems);
    // 실제 settler로 device complete 증명서를 정착시킨다.
    h.transport.handler = (b) async => h.accountComplete(fix, target: 1, device: h.deviceComplete(fix, gitems));
    await h.step();
    expect((await h.store.loadRun(keyOf()))!.state, CampaignStates.complete);
  });
  tearDown(() => h.dispose());

  group('P2-A: 소유(scope·binding) 확인', () {
    test('대조: 같은 scope·binding이면 삭제된다', () async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body());
      await put(myScope, 'qack:K', {'x': 1});
      expect(await gcFully(gc()), 1);
    });
    for (final c in <String, (String scope, Map<String, Object?> b)>{
      '다른 계정(scope·account_id)': (
        v3StateScope(owner: 'other-account', dataset: 'd' * 64, local: 'local-1'),
        body(account: 'other-account')
      ),
      '다른 dataset': (
        v3StateScope(owner: accountId, dataset: 'e' * 64, local: 'local-1'),
        body(dataset: 'e' * 64)
      ),
      '다른 local': (
        v3StateScope(owner: accountId, dataset: 'd' * 64, local: 'local-2'),
        body()
      ),
      '같은 scope 다른 connection': (myScope, body(conn: 'other-conn')),
      '같은 scope 다른 grant': (myScope, body(grant: 'other-grant')),
      '같은 scope 다른 writer_epoch': (myScope, body(epoch: 2)),
      '같은 scope·scope 문자열은 맞지만 본문 account가 다름': (myScope, body(account: 'x')),
    }.entries) {
      test('불인정: ${c.key}', () async {
        await SqlV3State(h.db, c.value.$1).initialize();
        await put(c.value.$1, 'quarantined:K', {'r': 1});
        await put(c.value.$1, 'qbatch:K', c.value.$2);
        await put(c.value.$1, 'qack:K', {'x': 1});
        expect(await gcFully(gc()), 0);
        expect(await has(c.value.$1, 'qbatch:K'), isTrue);
        expect(await has(c.value.$1, 'gcres:K'), isFalse);
      });
    }
  });

  group('P2-B: 미해결 intent_item 참조', () {
    test('settlement 없는 ready intent_item이 K를 가리키면 repair가 있어도 삭제 0', () async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body());
      await put(myScope, 'qack:K', {'x': 1});
      await put(myScope, 'repair:K', {'requested': true});
      await put(myScope, 'intent_item:scopehash:item1',
          {'event_id': 'K', 'identity': 'i', 'source_id': 'rep-1'});
      expect(await gcFully(gc()), 0);
      expect(await has(myScope, 'qbatch:K'), isTrue);
    });
    test('접미사 상관이 틀린 settlement는 해제 아님 (R2-P2-A 선행)', () async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body());
      await put(myScope, 'qack:K', {'x': 1});
      await put(myScope, 'repair:K', {'requested': true});
      await put(myScope, 'intent_item:scopehash:item1',
          {'event_id': 'K', 'identity': 'i', 'source_id': 'rep-1'});
      await put(myScope, 'settlement:scopehash:item1', {'event_id': 'K', 'kind': 'quarantinedDurable'});
      // 접미사가 v3Hash(scope):item 과 맞지 않는 settlement는 상관되지 않았다 → 삭제 0 (R2-P2-A)
      expect(await gcFully(gc()), 0);
    });
    test('다른 event를 가리키는 intent_item은 막지 않는다', () async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body());
      await put(myScope, 'qack:K', {'x': 1});
      await put(myScope, 'intent_item:scopehash:item2',
          {'event_id': 'OTHER', 'identity': 'i', 'source_id': 'rep-1'});
      expect(await gcFully(gc()), 1);
    });
  });


  group('R2-P2-A: settlement는 링크와 완전 상관된 내구 정착일 때만 해제', () {
    const q = 'qscope';
    final suffix = '${v3Hash(q)}:item1';
    Future<void> seed({
      Map<String, Object?>? settlement,
      String linkEvent = 'K',
    }) async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body());
      await put(myScope, 'qack:K', {'x': 1});
      await put(myScope, 'repair:K', {'requested': true});
      await put(myScope, 'intent_item:$suffix',
          {'event_id': linkEvent, 'identity': 'idn', 'source_id': 'rep-1'});
      if (settlement != null) await put(myScope, 'settlement:$suffix', settlement);
    }

    Map<String, Object?> st({
      String event = 'K',
      String identity = 'idn',
      String source = 'rep-1',
      String scope = q,
      String item = 'item1',
      String kind = 'quarantinedDurable',
    }) =>
        {
          'scope': scope,
          'item_id': item,
          'identity': identity,
          'source_id': source,
          'state': 'ready',
          'event_id': event,
          'kind': kind,
          'reference': 'ref',
        };

    test('settlement 없음 → 삭제 0', () async {
      await seed();
      expect(await gcFully(gc()), 0);
    });
    for (final c in <String, Map<String, Object?>>{
      '다른(이전) event를 가리키는 settlement': st(event: 'OLD'),
      '같은 event지만 identity 다름': st(identity: 'other'),
      '같은 event지만 source 다름': st(source: 'other'),
      'scope 접미사 불일치': st(scope: 'other-scope'),
      'item 접미사 불일치': st(item: 'item2'),
      '내구 종류가 아님(pending)': st(kind: 'pending'),
      '내구 종류가 아님(빈 값)': st(kind: ''),
    }.entries) {
      test('불해제: ${c.key}', () async {
        await seed(settlement: c.value);
        expect(await gcFully(gc()), 0);
        expect(await has(myScope, 'qbatch:K'), isTrue);
      });
    }
    for (final kind in ['delivered', 'quarantinedDurable', 'finalNonDelivery']) {
      test('대조: 완전 상관된 내구 settlement($kind) → 삭제', () async {
        await seed(settlement: st(kind: kind));
        expect(await gcFully(gc()), 1);
      });
    }
    test('여러 링크 중 하나만 미해결이어도 삭제 0', () async {
      await seed(settlement: st());
      await put(myScope, 'intent_item:${v3Hash(q)}:item2',
          {'event_id': 'K', 'identity': 'idn2', 'source_id': 'rep-1'});
      expect(await gcFully(gc()), 0);
    });
  });

  group('R2-P2-B: Retry-After run 하한은 roll 경합·인증 오류에서도 보존', () {
    Future<(Harness, Duration)> setup() async {
      final h2 = await Harness.create();
      await h2.start(items: gitems);
      return (h2, const Duration(hours: 1));
    }

    Future<void> rollA2(Harness h2) async {
      await h2.store.rollAttempt(keyOf(), reason: 'content_change', expectedSeq: 1, now: h2.clock);
      await h2.freezeAndCommit(gitems, version: '77777777-7777-4777-8777-77777777bbbb');
    }

    test('응답 대기 중 content_change roll → 뒤늦게 503+Retry-After 1h 도착: a2도 정확히 1h', () async {
      final (h2, hint) = await setup();
      final t = h2.clock;
      h2.transport.handler = (b) async {
        await rollA2(h2); // 응답 전에 a2가 commit된다
        throw const V3Failure('service_unavailable',
            retryable: true, retryAfter: Duration(hours: 1), httpStatus: 503);
      };
      final r1 = await h2.step(expected: 1);
      expect(r1, isA<StepWait>());
      expect((r1 as StepWait).until, t.add(hint));
      expect((await RecStore(h2.db).get(keyOf().stableId, 0, 'backoff'))!['until_ms'],
          t.add(hint).millisecondsSinceEpoch);
      h2.clock = t.add(const Duration(seconds: 1));
      final calls = h2.transport.calls;
      final r2 = await h2.step();
      expect(r2, isA<StepWait>());
      expect((r2 as StepWait).until, t.add(hint));
      expect(h2.transport.calls, calls);
      final owner0 = await nextReconcileDue(h2.store, keyOf(), now: h2.clock, uploadPause: false);
      expect((owner0 as RunnableAt).at, t.add(hint));
      await h2.dispose();
    });

    for (final c in <(String code, int status)>[
      ('session_expired', 401),
      ('needs_auth', 401),
      ('reattest_required', 403),
      ('service_unavailable', 503), // 대조군
    ]) {
      test('${c.$1}(${c.$2}) + Retry-After 1h → roll 뒤 a2도 1h', () async {
        final (h2, hint) = await setup();
        final t = h2.clock;
        h2.transport.handler = (b) async => throw V3Failure(c.$1,
            retryable: true, retryAfter: const Duration(hours: 1), httpStatus: c.$2);
        final r1 = await h2.step();
        expect((r1 as StepWait).until, t.add(hint));
        await rollA2(h2);
        h2.clock = t.add(const Duration(seconds: 1));
        final calls = h2.transport.calls;
        final r2 = await h2.step();
        expect(r2, isA<StepWait>());
        expect((r2 as StepWait).until, t.add(hint));
        expect(h2.transport.calls, calls);
        await h2.dispose();
      });
    }

    test('ingest_paused 503 + Retry-After: run 하한도 보존(WaitExternal 유지)', () async {
      final (h2, hint) = await setup();
      final t = h2.clock;
      h2.transport.handler = (b) async => throw const V3Failure('ingest_paused',
          retryable: true, retryAfter: Duration(hours: 1), httpStatus: 503);
      expect(await h2.step(), isA<StepWaitExternal>());
      await rollA2(h2);
      h2.clock = t.add(const Duration(seconds: 1));
      final r2 = await h2.step();
      expect((r2 as StepWait).until, t.add(hint));
      await h2.dispose();
    });

    test('HTTP 응답 없는 실패(연결 오류)는 run 하한 0, 인증 오류라도 HTTP 상태가 없으면 attempt 대기', () async {
      final (h2, _) = await setup();
      h2.transport.handler = (b) async => throw const V3Failure('needs_auth', retryable: false);
      await h2.step();
      expect(await RecStore(h2.db).get(keyOf().stableId, 0, 'backoff'), isNull);
      await h2.dispose();
    });

    test('fence가 닫혀 있으면(scope 변경) run 하한도 쓰지 않는다', () async {
      final (h2, _) = await setup();
      h2.transport.handler = (b) async {
        h2.scopeOk = false;
        throw const V3Failure('service_unavailable',
            retryable: true, retryAfter: Duration(hours: 1), httpStatus: 503);
      };
      await h2.step();
      expect(await RecStore(h2.db).get(keyOf().stableId, 0, 'backoff'), isNull);
      await h2.dispose();
    });
  });

  group('P2-C: 영구 보존 후보가 뒤 후보를 굶기지 않는다', () {
    test('근거 없는 선두 20건 + 21번째 유효 후보: 기본 예산 20으로도 gcres 기록·삭제에 도달', () async {
      // 정렬 선두: 근거 없는 20건 (다른 content)
      for (var i = 0; i < 20; i++) {
        final k = 'A${i.toString().padLeft(2, '0')}';
        await put(myScope, 'quarantined:$k', {'r': 1});
        await put(myScope, 'qbatch:$k', body(sid: 'no-evidence-$i'));
        await put(myScope, 'qack:$k', {'x': 1});
      }
      await put(myScope, 'quarantined:Z', {'r': 1});
      await put(myScope, 'qbatch:Z', body());
      await put(myScope, 'qack:Z', {'x': 1});
      final g = gc();
      await g.recordReopen();
      var recorded = 0;
      String? lastKey;
      var calls = 0;
      // 100ms 시간 예산 때문에 한 호출의 방문 수는 적을 수 있다. 중요한 것은 매 호출이
      // 영속 위치를 **반드시 전진**시켜 유한 호출 안에 모든 후보에 도달한다는 것.
      while (recorded == 0 && calls < 40) {
        final rr = await g.gcStep();
        recorded += rr.recorded;
        final cur = await RecStore(h.db).get('*gc', 0, 'cursor');
        final k = cur?['key'] as String?;
        if (recorded == 0 && k != null) {
          expect(lastKey == null || k.compareTo(lastKey) > 0, isTrue,
              reason: '매 호출 cursor가 전진해야 한다: $lastKey → $k');
          lastKey = k;
        }
        calls++;
        now = now.add(const Duration(seconds: 2));
      }
      expect(calls, lessThan(40));
      expect(recorded, 1, reason: '유한 호출 안에 21번째 후보의 gcres가 기록돼야 한다');
      expect(await has(myScope, 'gcres:Z'), isTrue);
      await g.recordReopen();
      now = now.add(const Duration(days: 15));
      var deleted = 0;
      for (var i = 0; i < 40 && deleted == 0; i++) {
        deleted += (await g.gcStep()).deleted;
      }
      expect(deleted, 1);
      expect(await has(myScope, 'qbatch:Z'), isFalse);
      // 선두 20건은 그대로 보존
      for (var i = 0; i < 20; i++) {
        expect(await has(myScope, 'qbatch:A${i.toString().padLeft(2, '0')}'), isTrue);
      }
    });
    test('순회를 끝내면 위치를 비우고 다음 due는 24h, 새 신호가 오면 처음부터', () async {
      await put(myScope, 'quarantined:K', {'r': 1});
      await put(myScope, 'qbatch:K', body(sid: 'none'));
      final g = gc();
      final r = await g.gcStep();
      expect(r.remaining, isFalse);
      final cur = await RecStore(h.db).get('*gc', 0, 'cursor');
      expect(cur!['scope'], isNull);
    });
  });

  group('P2-D: Retry-After는 run 단위 하한', () {
    test('a1의 Retry-After 1h가 roll 뒤 a2 Step에서도 HTTP 0 (Step==owner due)', () async {
      final h2 = await Harness.create();
      final fixA = await h2.start(items: gitems);
      h2.transport.handler = (b) async => throw const V3Failure('service_unavailable',
          retryable: true, retryAfter: Duration(hours: 1), httpStatus: 503);
      final r1 = await h2.step();
      expect(r1, isA<StepWait>());
      final until = (r1 as StepWait).until;
      expect(until.difference(h2.clock), const Duration(hours: 1));
      expect(h2.transport.calls, 1);
      // 같은 run의 a2: content_change roll → 동결·commit
      await h2.store.rollAttempt(keyOf(), reason: 'content_change', expectedSeq: 1, now: h2.clock);
      await h2.freezeAndCommit(gitems, version: '77777777-7777-4777-8777-77777777aaaa');
      h2.clock = h2.clock.add(const Duration(seconds: 1));
      final r2 = await h2.step();
      expect(r2, isA<StepWait>(), reason: 'a2도 서버 하한을 지킨다');
      expect((r2 as StepWait).until, until);
      expect(h2.transport.calls, 1); // HTTP 증가 0
      final owner = await nextReconcileDue(h2.store, keyOf(), now: h2.clock, uploadPause: false);
      expect((owner as RunnableAt).at, until);
      // 하한이 지나면 재개
      h2.clock = until;
      final fx2 = fixFromCp((await h2.store.loadRun(keyOf()))!.checkpoint);
      h2.transport.handler = (b) async => h2.accountPending(fx2, missing: [3], next: null, unresolved: 1, target: 1);
      final r3 = await h2.step();
      expect(r3, isNot(isA<StepWait>()));
      expect(h2.transport.calls, 2);
      await h2.dispose();
      expect(fixA.totalItems, 1);
    });
    test('연결 실패(HTTP 응답 없음)는 attempt 단위 wait:any만 (run backoff 없음)', () async {
      final h2 = await Harness.create();
      await h2.start(items: gitems);
      h2.transport.handler = (b) async => throw Exception('net');
      await h2.step();
      expect(await RecStore(h2.db).get(keyOf().stableId, 0, 'backoff'), isNull);
      expect(await RecStore(h2.db).get(keyOf().stableId, 1, 'wait:any'), isNotNull);
      await h2.dispose();
    });
  });

  group('P2-E: 필수 certificate 필드', () {
    Future<Harness> fresh() async {
      final h2 = await Harness.create();
      await h2.start(items: gitems);
      return h2;
    }

    for (final field in [
      'issued_at',
      'not_public_count',
      'recovery_epoch',
      'dataset_revision',
      'eligibility_revision',
    ]) {
      test('account certificate에서 $field 누락 → 완료 0, account Anomaly(cert)', () async {
        final h2 = await fresh();
        final f2 = (await h2.store.loadRun(keyOf()))!;
        expect(f2.state, isNot(CampaignStates.complete));
        final fx = fixFromCp(f2.checkpoint);
        h2.transport.handler = (b) async {
          final c = h2.cert(fx, 'account', target: 1);
          c.remove(field);
          return h2.accountComplete(fx, target: 1,
              device: h2.deviceComplete(fx, gitems), certOverride: c);
        };
        await h2.step();
        expect((await h2.store.loadRun(keyOf()))!.state, isNot(CampaignStates.complete));
        expect(ScopeState.fromJson(await h2.rec('scope:account')).failCount, 1);
        expect(ScopeState.fromJson(await h2.rec('scope:account')).done, isFalse);
        // 정상 device는 독립으로 정착하되 terminal은 아니다
        expect(ScopeState.fromJson(await h2.rec('scope:device')).done, isTrue);
        await h2.dispose();
      });
    }
    test('타입 위반(issued_at 형식, 빈 revision, 음수 not_public)은 검증 실패, 계약 유효 fixture는 통과', () async {
      final base = {
        'protocol': 3,
        'certificate_id': '88888888-8888-4888-8888-888888888888',
        'purpose': 'campaign',
        'account_id': accountId,
        'dataset_key': 'd' * 64,
        'campaign_generation': 1,
        'manifest_version': fix.manifestVersion,
        'run_id': runId,
        'writer_epoch': 1,
        'target_sha256': 'c' * 64,
        'manifest_sha256': fix.manifestSha256,
        'status': 'complete',
        'scope': 'account',
        'target_count': 1,
        'covered_count': 1,
        'approved_exclusion_count': 0,
        'unresolved_count': 0,
        'not_public_count': 0,
        'issued_at': '2026-11-02T12:00:00Z',
        'recovery_epoch': null,
        'dataset_revision': 'dr',
        'eligibility_revision': 'er',
      };
      final ctx = CertContext(
        accountId: accountId, datasetKey: 'd' * 64, generation: 1,
        manifestVersion: fix.manifestVersion, runId: runId,
        manifestSha256: fix.manifestSha256, totalItems: 1, writerEpoch: 1,
        deviceTargetSha256: null, now: t0);
      CertVerdict v(Map<String, Object?> c) => verifyCertificate(c, scope: 'account', block: base, ctx: ctx);
      expect(v(base).ok, isTrue);
      expect(v({...base, 'recovery_epoch': '2026-10-01T00:00:00Z'}).ok, isTrue);
      expect(v({...base, 'issued_at': 'yesterday'}).ok, isFalse);
      expect(v({...base, 'issued_at': null}).ok, isFalse);
      expect(v({...base, 'dataset_revision': ''}).ok, isFalse);
      expect(v({...base, 'eligibility_revision': 1}).ok, isFalse);
      expect(v({...base, 'not_public_count': -1}).ok, isFalse);
      expect(v({...base, 'not_public_count': 2}).ok, isFalse); // > covered
      expect(v({...base, 'recovery_epoch': 5}).ok, isFalse);
      expect(v({...base, 'writer_epoch': 0}).ok, isFalse);
      expect(v({...base, 'issued_at': '2099-01-01T00:00:00Z'}).ok, isFalse);
    });
  });

  group('같은 유형 전수', sameTypeAudit);

  group('P3-A: late 요약은 2KiB 이하', () {
    test('늦은 응답의 비정상 필드(4096자 문자열)를 복사하지 않는다', () async {
      final h2 = await Harness.create();
      final fx = await h2.start(items: gitems);
      h2.transport.handler = (b) async {
        await h2.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: 1, now: h2.clock);
        final big = 'x' * 4096;
        return {
          ...h2.accountComplete(fx, target: 1),
          'target_count': big,
          'state': big,
          'device': {'state': big},
          'certificate': {'certificate_id': big, 'manifest_version': big},
        };
      };
      await h2.step();
      final rid = h2.transport.bodies.single['request_id'] as String;
      final late = await RecStore(h2.db).get(keyOf().stableId, 1, 'late:$rid');
      expect(late, isNotNull);
      expect(utf8.encode(jsonEncode(late)).length, lessThanOrEqualTo(reconcileLateMaxBytes));
      expect(late!['target'], isNull);
      expect(late['state'], isNull);
      // 늦은 응답을 현재 attempt의 완료/Anomaly로 승격하지 않는다
      expect(await RecStore(h2.db).keys(keyOf().stableId, 2), isEmpty);
      await h2.dispose();
    });
  });
}

CampaignManifestFix fixFromCp(Map<String, Object?> cp) => CampaignManifestFix(
      manifestVersion: cp['manifest_version'] as String,
      totalPages: cp['total_pages'] as int,
      totalItems: cp['total_items'] as int,
      manifestSha256: cp['manifest_sha256'] as String,
      pageShas: [for (final e in cp['page_shas'] as List) '$e'],
    );

// 같은 유형 전수: 응답 유래 값을 저장하는 다른 경로와 삭제 경로.
void sameTypeAudit() {
  late Harness h;
  late List<CampaignItem> gitems;
  setUp(() async {
    h = await Harness.create();
    gitems = [item(1)];
    await h.start(items: gitems);
    await SqlV3State(h.db, myScope).initialize();
  });
  tearDown(() => h.dispose());

  test('shape 오류 응답의 비정상 값은 cov/ev 어디에도 복사되지 않는다', () async {
    final big = 'x' * 8192;
    h.transport.handler = (b) async => {
          'protocol': 3,
          'campaign_generation': 1,
          'manifest_version': b['manifest_version'],
          'run_id': runId,
          'state': big,
          'scope': big,
          'target_count': 5,
          'covered_count': big,
          'approved_exclusion_count': 0,
          'unresolved_count': 0,
          'next_cursor': null,
          'missing': <Object?>[],
          'certificate': null,
        };
    await h.step();
    final rows = await h.db.query('campaign_reconcile_rec', where: 'run_key=?', whereArgs: [keyOf().stableId]);
    for (final r in rows) {
      expect((r['value_json'] as String).contains(big), isFalse, reason: r['rec_key'] as String);
    }
    expect(await RecStore(h.db).get(keyOf().stableId, 1, 'cov'), isNull);
  });

  test('qack만 남은(qbatch 없음) 격리는 gcres가 없어 영구 보존', () async {
    await h.db.insert('v3_client_state', {'scope': myScope, 'key': 'quarantined:Q', 'value': '{}'});
    await h.db.insert('v3_client_state', {'scope': myScope, 'key': 'qack:Q', 'value': '{"x":1}'});
    final g = ReconcileGc(store: h.store, clock: () => DateTime.now().toUtc().add(const Duration(days: 40)));
    await g.recordReopen();
    await g.gcStep();
    await g.recordReopen();
    expect((await g.gcStep()).deleted, 0);
    expect((await h.db.query('v3_client_state', where: "key='qack:Q'")).length, 1);
  });

  test('U 해제는 현재 attempt의 검증된 account certificate(status complete)로만, 부분 해제 없음', () async {
    // 이미 별도 시험(reconcile_step_test)에서 해제 조건을 확인한다. 여기서는 gaps 상태 유지.
    final fx = fixFromCp((await h.store.loadRun(keyOf()))!.checkpoint);
    await RecStore(h.db).put(keyOf().stableId, 0, 'unmet', {
      'tuples': [
        {'source_report_key': h.key64(9), 'content_revision': 1, 'raw_sha256': null, 'supplement_sha256': null}
      ],
      'released': const []
    }, DateTime.now());
    h.transport.handler = (b) async => h.accountComplete(fx, target: 2,
        certOverride: h.cert(fx, 'account', target: 2, approved: 1), device: h.deviceComplete(fx, gitems));
    await h.step();
    final u = await RecStore(h.db).get(keyOf().stableId, 0, 'unmet');
    expect((u!['tuples'] as List).length, 1); // completed_with_gaps → U 유지
  });
}

