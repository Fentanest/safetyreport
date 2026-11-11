// M1d 통합 시험: 실제 SQLite + CampaignReconcileSender + ReconcileSettler.
import '../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_decide.dart';
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_finalize.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_test_support.dart';

void main() {
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];

  setUp(() async {
    h = await Harness.create();
    fix = await h.start(items: items);
  });
  tearDown(() => h.dispose());

  Future<int> state() async => (await h.store.loadRun(keyOf()))!.state == CampaignStates.complete ? 1 : 0;

  test('account+device complete 한 응답 → terminal, GC 신호가 같은 tx', () async {
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
    final r = await h.step();
    expect(r, isA<StepSettled>());
    expect((r as StepSettled).terminal, isTrue);
    expect(await state(), 1);
    final gc = await RecStore(h.db).readGc();
    expect(gc.reqGen, 1);
    expect(gc.nextMs, isNotNull);
    // K는 settled, req_cur 비움
    final rid = h.transport.bodies.single['request_id'] as String;
    final k = await RecStore(h.db).readRequest(keyOf().stableId, 1, rid);
    expect(k!.phase, KPhase.settled);
    expect(await RecStore(h.db).currentRequestId(keyOf().stableId, 1), isNull);
    // 요청 본문 필드 (reconcile-request 21필드)
    final body = h.transport.bodies.single;
    for (final f in ['protocol','contract','request_id','purpose','session_id','key_id','account_id','dataset_key','connection_id','consent_grant_id','consent_epoch','writer_epoch','sequence','signature','campaign_generation','manifest_version','run_id','total_pages','total_items','manifest_sha256','cursor']) {
      expect(body.containsKey(f), isTrue, reason: f);
    }
    expect(body['cursor'], isNull);
    expect(body['purpose'], 'campaign');
  });

  test('upload_session_required abandons only refused K and permits new request', () async {
    h.transport.handler=(b)async=>throw const V3Failure('upload_session_required',retryable:false,httpStatus:401);
    final first=await h.step();
    expect(first,isA<StepWait>());
    expect((first as StepWait).reason,'server_retry_after');
    final rejected=Map<String,Object?>.from(h.transport.bodies.single);
    final oldK=await RecStore(h.db).readRequest(keyOf().stableId,1,rejected['request_id'] as String);
    expect(oldK!.phase,KPhase.abandoned);
    h.transport.handler=(b)async=>h.accountComplete(fix,device:h.deviceComplete(fix,items));
    h.clock=h.clock.add(const Duration(minutes:1));
    final second=await h.step();
    expect(second,isA<StepSettled>());
    expect(h.transport.bodies.last['request_id'],isNot(rejected['request_id']));
    expect(h.transport.bodies.first,rejected);
  });

  test('D54: UploadPause 중 HTTP 0·쓰기 0·WaitExternal', () async {
    final before = await RecStore(h.db).projection(keyOf().stableId, 1);
    final r = await h.step(pause: true);
    expect(r, isA<StepWaitExternal>());
    expect(h.transport.calls, 0);
    expect(await RecStore(h.db).projection(keyOf().stableId, 1), before);
    final due = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: true);
    expect(due, isA<WaitExternalDue>());
  });

  test('서버 ingest_paused 503: Anomaly·카운터 0, WaitExternal, K는 열린 채', () async {
    h.transport.handler = (b) async => throw const V3Failure('ingest_paused', retryable: true);
    final r = await h.step();
    expect(r, isA<StepWaitExternal>());
    final sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.failCount, 0);
    final rid = h.transport.bodies.single['request_id'] as String;
    expect((await RecStore(h.db).readRequest(keyOf().stableId, 1, rid))!.phase, KPhase.sent);
    // 보류: 즉시 재호출해도 같은 요청을 되풀이하지 않는다 (HTTP 0)
    expect(await h.step(), isA<StepWait>());
    expect(h.transport.calls, 1);
  });

  test('전송 실패 → wait:any → 다음 Step은 같은 rid·같은 바이트로 ResendExact', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n == 1) throw Exception('net');
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    final r1 = await h.step();
    expect(r1, isA<StepWait>());
    // 하한 전에는 호출해도 HTTP 0 (Step의 Wait == owner due)
    final r1b = await h.step();
    expect(r1b, isA<StepWait>());
    expect(h.transport.calls, 1);
    final due = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false);
    expect(due, isA<RunnableAt>());
    expect((due as RunnableAt).at, (r1 as StepWait).until);
    h.clock = h.clock.add(const Duration(minutes: 6));
    final r2 = await h.step();
    expect(r2, isA<StepSettled>());
    expect(h.transport.bodies.length, 2);
    expect(h.transport.bodies[1], h.transport.bodies[0]); // 바이트 동일
  });

  test('kill/reopen: sent 영속 뒤 재오픈하면 같은 rid로 재전송', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n == 1) throw const V3Failure('ingest_paused', retryable: true);
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    await h.step();
    final rid = h.transport.bodies.single['request_id'];
    await h.reopen();
    h.clock = h.clock.add(const Duration(minutes: 6));
    final r = await h.step();
    expect(r, isA<StepSettled>());
    expect(h.transport.bodies.last['request_id'], rid);
  });

  test('terminal run: Idle, 요청 0', () async {
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
    await h.step();
    final c = h.transport.calls;
    final r = await h.step();
    expect(r, isA<StepIdle>());
    expect(h.transport.calls, c);
  });

  test('NotReady: commit_acked 없음 / 잘못된 expected attempt / 다른 lease owner', () async {
    final h2 = await Harness.create();
    await h2.start(items: items, commit: false);
    expect(await h2.step(), isA<StepNotReady>());
    expect(h2.transport.calls, 0);
    await h2.dispose();
    expect(await h.step(expected: 7), isA<StepStaleAttempt>());
    expect(await h.step(token: 'other'), isA<StepLostOwner>());
    expect(h.transport.calls, 0);
  });

  test('account 완료 후 device Absent×3 → 면제 terminal (같은 tx), 계수는 완료 뒤만', () async {
    h.transport.handler = (b) async => h.accountComplete(fix);
    // 1번째: account 완료(응답 자신의 Absent는 세지 않음)
    var r = await h.step();
    expect(r, isA<StepSettled>());
    expect((r as StepSettled).terminal, isFalse);
    var dev = DevState.fromJson(await h.rec('dev'));
    expect(dev.absentCount, 0);
    expect(dev.absentPre, 1);
    for (var i = 1; i <= 3; i++) {
      h.clock = h.clock.add(const Duration(hours: 2));
      r = await h.step();
      final body = h.transport.bodies.last;
      expect(body['cursor'], isNull); // account done 뒤: cursor=null 단일 페이지
      dev = DevState.fromJson(await h.rec('dev'));
      expect(dev.absentCount, i);
    }
    expect((r as StepSettled).terminal, isTrue);
    expect(await state(), 1);
    expect(dev.exempted, isTrue);
    expect(dev.exempt!['attempt_seq'], 1);
  });

  test('Pending 관측 뒤 Absent는 면제 불가 (device_block_dropped)', () async {
    var phase = 0;
    h.transport.handler = (b) async {
      phase++;
      if (phase == 1) {
        return h.accountComplete(fix, device: h.devicePending(2));
      }
      return h.accountComplete(fix);
    };
    await h.step();
    for (var i = 0; i < 4; i++) {
      h.clock = h.clock.add(const Duration(hours: 2));
      await h.step();
    }
    expect(await state(), 0);
    final dev = DevState.fromJson(await h.rec('dev'));
    expect(dev.exempted, isFalse);
    expect(dev.state, 'anomaly_seen');
  });

  test('늦은 응답 (roll 뒤 도착): StaleSettle — 현재 attempt 불변, late 1행, 재응답 NoOp', () async {
    h.transport.handler = (b) async {
      await h.store.rollAttempt(keyOf(),
          reason: 'rollover', expectedSeq: 1, now: h.clock);
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    final r = await h.step();
    expect(r, isA<StepStaleAttempt>());
    expect(await state(), 0);
    final run = keyOf().stableId;
    final rec = RecStore(h.db);
    final rid = h.transport.bodies.single['request_id'] as String;
    expect((await rec.readRequest(run, 1, rid))!.phase, KPhase.settledStale);
    expect(await rec.keys(run, 1, 'late:'), ['late:$rid']);
    expect(await rec.keys(run, 2), isEmpty); // 현재 attempt 행 0
    // 같은 응답 재도착 → AT11 NoOp
    final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store, key: keyOf(), leaseToken: owner,
        guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => h.clock);
    final again = await settler.settle(ResponseCtx(attempt: 1, requestId: rid),
        h.accountComplete(fix, device: h.deviceComplete(fix, items)));
    expect(again.kind, SettleKind.ignored);
    expect(await rec.keys(run, 1, 'late:'), ['late:$rid']);
    await h.reopen();
    final settler2 = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store, key: keyOf(), leaseToken: owner,
        guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => h.clock);
    final third = await settler2.settle(ResponseCtx(attempt: 1, requestId: rid), h.accountComplete(fix));
    expect(third.kind, SettleKind.ignored);
    expect(h.transport.calls, 1);
  });

  test('옛 attempt K는 roll 뒤 재전송하지 않고 abandon, 새 요청은 새 rid', () async {
    h.transport.handler = (b) async => throw const V3Failure('ingest_paused', retryable: true);
    await h.step();
    final oldRid = h.transport.bodies.single['request_id'] as String;
    await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: 1, now: h.clock);
    final fix2 = await h.freezeAndCommit([item(1)], version: '77777777-7777-4777-8777-777777777778');
    h.transport.handler = (b) async => h.accountComplete(fix2, target: 1, device: h.deviceComplete(fix2, [item(1)]));
    final r = await h.step();
    expect(r, isA<StepSettled>());
    expect(h.transport.bodies.last['request_id'], isNot(oldRid));
    expect(h.transport.bodies.last['manifest_version'], fix2.manifestVersion);
    final k = await RecStore(h.db).readRequest(keyOf().stableId, 1, oldRid);
    expect(k!.phase, KPhase.abandoned);
  });

  test('a1 account 완료는 a2 완료로 소비되지 않는다 (terminal 0)', () async {
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.devicePending(2));
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:account')).done, isTrue);
    await h.store.rollAttempt(keyOf(), reason: 'content_change', expectedSeq: 1, now: h.clock);
    // a2: manifest 미commit → 요청 0
    expect(await h.step(), isA<StepNotReady>());
    final fix2 = await h.freezeAndCommit([item(1), item(3)], version: '77777777-7777-4777-8777-777777777779');
    expect(ScopeState.fromJson(await h.rec('scope:account')).done, isFalse); // a2 새 시작
    expect(await state(), 0);
    h.clock = h.clock.add(const Duration(hours: 1));
    h.transport.handler = (b) async => h.accountComplete(fix2, device: h.deviceComplete(fix2, [item(1), item(3)]));
    final r = await h.step();
    expect((r as StepSettled).terminal, isTrue);
  });

  test('다른 manifest_version certificate는 완료 0, attempt별 fail+1 (Q-A2 exact)', () async {
    h.transport.handler = (b) async => h.accountComplete(fix,
        certOverride: h.cert(fix, 'account', target: 5, manifestVersion: '77777777-7777-4777-8777-77777777ffff'));
    await h.step();
    final sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.done, isFalse);
    expect(sc.failCount, 1);
    expect(await state(), 0);
  });

  test('device target_sha256 불일치는 device 완료 0', () async {
    h.transport.handler = (b) async {
      final dc = h.deviceComplete(fix, items);
      (dc['certificate'] as Map<String, Object?>)['target_sha256'] = 'e' * 64;
      return h.accountComplete(fix, device: dc);
    };
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:device')).done, isFalse);
    expect(ScopeState.fromJson(await h.rec('scope:device')).failCount, 1);
    expect(ScopeState.fromJson(await h.rec('scope:account')).done, isTrue); // 독립
  });

  test('scope 정지 독립: account Anomaly×3 → account만 정지, device는 계속 조회·완료', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n <= 3) {
        return h.accountComplete(fix, certOverride: h.cert(fix, 'account', target: 5, manifestVersion: 'bad'),
            device: h.devicePending(2));
      }
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    for (var i = 0; i < 3; i++) {
      await h.step();
      h.clock = h.clock.add(const Duration(hours: 2));
    }
    var sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.stopped, isTrue);
    expect(sc.failCount, 3);
    final due = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false);
    expect(due, isA<RunnableAt>()); // device는 아직 runnable
    final r = await h.step();
    expect(h.transport.bodies.last['cursor'], isNull);
    expect(r, isA<StepSettled>());
    expect((r as StepSettled).done, {ReconcileScope.device});
    sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.failCount, 3); // 정지 scope 재증가 0
    expect(await state(), 0); // account 미완 → terminal 0
    final due2 = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false);
    expect(due2, isA<BlockedDue>()); // 둘 다 소진
  });

  test('UnitFence revoked: HTTP 전 Fenced, 정착 중 revoke면 쓰기 0', () async {
    final g = RevokedGuard()..valid_ = false;
    expect(await h.step(guard: g), isA<StepFenced>());
    expect(h.transport.calls, 0);
    final g2 = RevokedGuard();
    h.transport.handler = (b) async {
      g2.valid_ = false; // 응답 도착 전에 참가 철회
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    final r = await h.step(guard: g2);
    expect(r, isA<StepFenced>());
    expect(await state(), 0);
    expect(ScopeState.fromJson(await h.rec('scope:account')).done, isFalse);
  });

  test('EmptyTail: 후속 페이지 빈 꼬리는 Anomaly가 아니다 (카운터 0, 순회 재시작)', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n == 1) return h.accountPending(fix, missing: [1], next: h.key64(1), unresolved: 3);
      return h.accountPending(fix, missing: [], next: null, unresolved: 3); // 빈 꼬리
    };
    await h.step();
    h.clock = h.clock.add(const Duration(hours: 2));
    final r = await h.step();
    expect(r, isA<StepProgress>());
    expect(h.transport.bodies.last['cursor'], h.key64(1));
    final sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.failCount, 0);
    expect(sc.stopped, isFalse);
    final cur = await h.rec('cursor');
    expect(cur!['restarts'], 1);
    expect(cur['open'], false);
    expect(ScopeState.fromJson(await h.rec('scope:account')).done, isFalse);
  });

  test('첫 페이지 empty_missing은 Anomaly (대조군)', () async {
    h.transport.handler = (b) async => h.accountPending(fix, missing: [], next: null, unresolved: 3);
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:account')).failCount, 1);
  });

  test('실제 cursor 역행은 Anomaly(cursor)', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n == 1) return h.accountPending(fix, missing: [5], next: h.key64(5), unresolved: 3);
      return h.accountPending(fix, missing: [5], next: h.key64(5), unresolved: 3); // 같은 cursor 반복
    };
    await h.step();
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:account')).failCount, 1);
  });

  test('addendum v3: EmptyTail restarts≥3 의 Wait가 일반 poll에 가려지지 않는다', () async {
    var n = 0;
    h.transport.handler = (b) async {
      n++;
      if (n % 2 == 1) return h.accountPending(fix, missing: [1], next: h.key64(1), unresolved: 3);
      return h.accountPending(fix, missing: [], next: null, unresolved: 3);
    };
    for (var i = 0; i < 6; i++) {
      h.clock = h.clock.add(const Duration(days: 1));
      await h.step();
    }
    final cur = await h.rec('cursor');
    expect(cur!['restarts'], 3);
    // 서로 다른 하한을 주입: 일반 poll(+1분) < EmptyTail Wait(+20분) < 서버 Retry-After 없음.
    final recS = RecStore(h.db);
    final runK = keyOf().stableId;
    final pollMs = h.clock.add(const Duration(minutes: 1)).millisecondsSinceEpoch;
    final wait = h.clock.add(const Duration(minutes: 20)).millisecondsSinceEpoch;
    await recS.put(runK, 1, 'poll', {'k': 1, 'next_ms': pollMs}, h.clock);
    await recS.put(runK, 1, 'wait:account', {'until_ms': wait}, h.clock);
    final poll = pollMs;
    expect(wait, greaterThan(poll));
    final due = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt;
    expect(due.at.millisecondsSinceEpoch, wait);
    // reopen 뒤 owner due 재조회도 같다 (반환 유실)
    await h.reopen();
    final due2 = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt;
    expect(due2.at.millisecondsSinceEpoch, wait);
    // Step도 같은 값으로 Wait
    final w = await h.step();
    expect(w, isA<StepWait>());
    expect((w as StepWait).until.millisecondsSinceEpoch, wait);
    // Wait 만료 후 새 trav 재개
    h.clock = DateTime.fromMillisecondsSinceEpoch(wait, isUtc: true).add(const Duration(seconds: 1));
    final calls = h.transport.calls;
    await h.step();
    expect(h.transport.calls, calls + 1);
    // Anomaly로 세지 않는다
    expect(ScopeState.fromJson(await h.rec('scope:account')).failCount, 0);
  });

  test('wait_account는 device-only 요청에 전파되지 않는다', () async {
    // account 정지 + wait_account 설정, device는 runnable → due는 wait_account를 무시.
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    await rec.put(run, 1, 'scope:account', const ScopeState(stopped: true).toJson(), h.clock);
    await rec.put(run, 1, 'wait:account',
        {'until_ms': h.clock.add(const Duration(hours: 5)).millisecondsSinceEpoch}, h.clock);
    final due = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: false) as RunnableAt;
    expect(due.at, h.clock);
  });

  test('board edge: 중간 reconcile 없이 연속 roll 해도 dropped X가 U에 들어간다', () async {
    // a1: {1,2} 이미 start. roll → a2 {2}, roll → a3 {2}
    await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: 1, now: h.clock);
    await h.freezeAndCommit([item(2)], version: '77777777-7777-4777-8777-777777777771');
    await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: 2, now: h.clock);
    final fix3 = await h.freezeAndCommit([item(2)], version: '77777777-7777-4777-8777-777777777772');
    h.transport.handler = (b) async => h.accountPending(fix3, missing: [9], next: null, unresolved: 1);
    await h.step();
    final unmet = await RecStore(h.db).get(keyOf().stableId, 0, 'unmet');
    final keys = [for (final t in unmet!['tuples'] as List) (t as Map)['source_report_key']];
    expect(keys, [h.key64(1)]);
    final anchor = await RecStore(h.db).get(keyOf().stableId, 0, 'u_anchor');
    expect(anchor!['consumed_board_attempt'], 3);
  });

  test('board edge: 같은 key content 교체는 dropped 아님, 해제는 현재 account cert로만', () async {
    await h.store.rollAttempt(keyOf(), reason: 'content_change', expectedSeq: 1, now: h.clock);
    final fix2 = await h.freezeAndCommit([item(1, rev: 2)], version: '77777777-7777-4777-8777-777777777773');
    h.transport.handler = (b) async => h.accountPending(fix2, missing: [9], next: null, unresolved: 1);
    await h.step();
    final u1 = await RecStore(h.db).get(keyOf().stableId, 0, 'unmet');
    final keys = [for (final t in (u1?['tuples'] as List? ?? const [])) (t as Map)['source_report_key']];
    expect(keys, [h.key64(2)]);
    // 현재 account cert 정착(status complete) → U 해제
    h.clock = h.clock.add(const Duration(hours: 1));
    h.transport.handler = (b) async => h.accountComplete(fix2, target: 1,
        device: h.deviceComplete(fix2, [item(1, rev: 2)]));
    await h.step();
    final u2 = await RecStore(h.db).get(keyOf().stableId, 0, 'unmet');
    expect(u2!['tuples'], isEmpty);
    expect((u2['released'] as List).length, 1);
  });

  test('shape 오류 응답: runnable scope 모두 +1, mismatch는 카운터 0', () async {
    h.transport.handler = (b) async => {'protocol': 3};
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:account')).failCount, 1);
    expect(ScopeState.fromJson(await h.rec('scope:device')).failCount, 1);
    h.clock = h.clock.add(const Duration(hours: 2));
    h.transport.handler = (b) async => {...h.accountComplete(fix), 'run_id': '00000000-0000-4000-8000-000000000000'};
    await h.step();
    expect(ScopeState.fromJson(await h.rec('scope:account')).failCount, 1); // 불변
  });

  test('clearScopeStop: 기대 attempt CAS, 카운터 0', () async {
    h.transport.handler = (b) async => {'protocol': 3};
    for (var i = 0; i < 3; i++) {
      await h.step();
      h.clock = h.clock.add(const Duration(hours: 2));
    }
    expect(ScopeState.fromJson(await h.rec('scope:account')).stopped, isTrue);
    expect(await h.sender().clearScopeStop(
        key: keyOf(), expectedAttemptSeq: 9, leaseToken: owner, scope: ReconcileScope.account), isFalse);
    expect(await h.sender().clearScopeStop(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, scope: ReconcileScope.account), isTrue);
    final sc = ScopeState.fromJson(await h.rec('scope:account'));
    expect(sc.stopped, isFalse);
    expect(sc.failCount, 0);
  });
}
