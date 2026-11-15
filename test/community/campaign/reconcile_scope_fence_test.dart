// M1d 제품 ScopeFence (소비 쪽, Astra 공통 세대 fence 계약): run key↔ticket.scopeSnapshot 결합,
// 공통 requireAuthInTx(SQL only), exact scope, upload lease, 사후 재검사.
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart' as unit_sql;
import '../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/campaign/reconcile_scope_fence.dart';
import 'package:safetyreport/community/campaign/reconcile_sender.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/run_identity.dart' show UploadRunSnapshot;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'reconcile_test_support.dart';

const _local = 'local-1';
UploadRunSnapshot snap({String local = _local, String dataset = 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd', int gen = 1, String owner0 = accountId}) =>
    UploadRunSnapshot(
      runId: runId,
      owner: owner0,
      datasetKey: dataset,
      localDatasetId: local,
      campaignGeneration: gen,
      connectionId: 'conn',
      consentGrantId: 'grant',
      writerEpoch: 3,
      contributorFingerprint: 'fp',
    );

class FakeTicket implements AuthTicketView {
  FakeTicket(this.scopeSnapshot, {this.ownerId = accountId});
  @override
  final UploadRunSnapshot scopeSnapshot;
  @override
  final String ownerId;
  @override
  String get dbUuid => 'db-1';
  @override
  int get authGeneration => 7;
  @override
  String get loginInstance => 'login-1';
}

/// 공통 서비스의 requireAuthInTx 대역: 상태만 바꿀 수 있고 **SQL 외 호출이 없다**.
class FakeAuth implements AuthTxVerifier {
  bool stable = true;
  int calls = 0;
  @override
  Future<void> requireAuthInTx(DatabaseExecutor tx, AuthTicketView ticket, core.AuthWriteContext wc) async {
    calls++;
    if (!stable) throw const unit_sql.AuthStale('stale_auth');
  }
}

void main() {
  late Harness h;
  late CommunityStore cs;
  late FakeAuth auth;

  Future<void> setCtx({
    String state = 'active',
    String conn = 'conn',
    String grant = 'grant',
    int epoch = 3,
    String dataset = 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
    String fp = 'fp',
  }) async {
    await h.db.insert(
        'context',
        {
          'id': 1,
          'state': state,
          'connection_id': conn,
          'consent_grant_id': grant,
          'writer_epoch': epoch,
          'dataset_key': dataset,
          'contributor_fingerprint': fp,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> setLease({String token = owner, Duration ttl = const Duration(hours: 1)}) =>
      h.db.insert('leases',
          {'name': 'upload', 'owner': 'campaign:$token', 'until': isoUtc(DateTime.now().add(ttl))},
          conflictAlgorithm: ConflictAlgorithm.replace);

  Future<bool> fence({CampaignRunKey? key, FakeTicket? ticket}) async {
    try { return await algorithmSqlRunner(h.db)<bool>((tx, wc) async =>
      campaignProductScopeFence(
        key: key ?? keyOf(),
        ticket: ticket ?? FakeTicket(snap()),
        auth: auth,
        leaseToken: owner,
      )(tx, wc)); } on unit_sql.AuthBusinessWriteDeclined { return false; }
  }

  setUp(() async {
    sqfliteFfiInit();
    auth = FakeAuth();
    final dir = await newTempDir();
    cs = await CommunityStore.open(scopeRoot: '${'${dir.path}/c.db'}.scope', path: '${dir.path}/c.db', factory: databaseFactoryFfi);
    h = Harness.fromDb(dir, cs.db);
    await h.initTables();
    await cs.setMeta('local_dataset_id', _local);
    await setCtx();
    await setLease();
  });
  tearDown(() async {
    testLocalId = 'local-1';
    testDatasetKey = 'd' * 64;
    await h.dispose();
  });

  test('모든 조건이 맞으면 통과', () async => expect(await fence(), isTrue));

  test('R2-P2-C: run key의 dataset/local/account/generation이 snapshot과 다르면 닫힌다', () async {
    // live context·snapshot·upload lease·owner는 모두 A에 유효하다. key만 B.
    expect(await fence(key: CampaignRunKey(accountId: accountId, datasetKey: 'e' * 64, localDatasetId: _local, generation: 1)), isFalse);
    expect(await fence(key: CampaignRunKey(accountId: accountId, datasetKey: 'd' * 64, localDatasetId: 'local-B', generation: 1)), isFalse);
    expect(await fence(key: CampaignRunKey(accountId: 'other-acct', datasetKey: 'd' * 64, localDatasetId: _local, generation: 1)), isFalse);
    expect(await fence(key: CampaignRunKey(accountId: accountId, datasetKey: 'd' * 64, localDatasetId: _local, generation: 2)), isFalse);
    expect(await fence(), isTrue); // 완전히 같은 key 대조군
  });

  test('ticket owner가 key.account와 다르면 닫힌다 (owner 귀속)', () async {
    expect(await fence(ticket: FakeTicket(snap(), ownerId: 'someone-else')), isFalse);
  });

  test('공통 requireAuthInTx가 false(transitioning/세대 변경/행 없음)면 닫힌다, 호출은 tx 안 SQL뿐', () async {
    auth.stable = false;
    await expectLater(fence(),throwsA(isA<unit_sql.AuthStale>()));
    expect(auth.calls, 1);
    auth.stable = true;
    expect(await fence(), isTrue);
  });

  test('live context 필드 하나씩 바뀌면 닫힌다', () async {
    await setCtx(grant: 'g2');
    expect(await fence(), isFalse);
    await setCtx(epoch: 4);
    expect(await fence(), isFalse);
    await setCtx(conn: 'c2');
    expect(await fence(), isFalse);
    await setCtx(fp: 'other');
    expect(await fence(), isFalse);
    await setCtx(dataset: 'e' * 64);
    expect(await fence(), isFalse);
    await setCtx(state: 'inactive');
    expect(await fence(), isFalse);
    await setCtx();
    expect(await fence(), isTrue);
    await cs.setMeta('local_dataset_id', 'rotated');
    expect(await fence(), isFalse);
  });

  test('upload lease(소유자/만료/없음)가 바뀌면 닫힌다', () async {
    await setLease(token: 'other');
    expect(await fence(), isFalse);
    await setLease(ttl: const Duration(seconds: -5));
    expect(await fence(), isFalse);
    await h.db.delete('leases');
    expect(await fence(), isFalse);
  });

  test('통합(reviewer scope_write): local A 현재성으로 local B run을 동결·commit해도 Step은 HTTP 0', () async {
    // local B의 run을 만든다 (같은 account·dataset, 다른 물리 local).
    testLocalId = 'local-B';
    final fix = await h.start(items: [item(1), item(2)]);
    final keyB = keyOf();
    expect(keyB.localDatasetId, 'local-B');
    final s = CampaignReconcileSender(
      writeRunner: algorithmSqlRunner((h.store).db),
      store: h.store,
      transport: h.transport,
      sign: (b) async => fakeDer(b),
      sequenceAllocator: () async => ++h.seq,
      scopeFence: campaignProductScopeFence(
          key: keyB, ticket: FakeTicket(snap()), auth: auth, leaseToken: owner),
      scopeCurrent: () async => true,
      clock: () => h.clock,
    );
    h.transport.handler = (b) async =>
        h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    final r = await s.step(
        key: keyB, expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect(r, isA<StepLostScope>());
    expect(h.transport.calls, 0, reason: '다른 물리 범위 run에는 HTTP도 나가지 않는다');
    expect((await h.store.loadRun(keyB))!.state, isNot(CampaignStates.complete));
  });

  test('통합: 응답 도착 전에 auth 세대가 닫히면(전환) 정착 0, 복구하면 같은 요청이 정착', () async {
    final fix = await h.start(items: [item(1), item(2)]);
    final s = CampaignReconcileSender(
      writeRunner: algorithmSqlRunner((h.store).db),
      store: h.store,
      transport: h.transport,
      sign: (b) async => fakeDer(b),
      sequenceAllocator: () async => ++h.seq,
      scopeFence: campaignProductScopeFence(
          key: keyOf(), ticket: FakeTicket(snap()), auth: auth, leaseToken: owner),
      scopeCurrent: () async => true,
      clock: () => h.clock,
    );
    h.transport.handler = (b) async {
      auth.stable = false; // T_begin: 응답 대기 중 인증 전환 시작
      return h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    };
    final r = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect(r, isA<StepLostScope>());
    expect(await RecStore(h.db).get(keyOf().stableId, 1, 'scope:account'), isNull);
    auth.stable = true;
    h.transport.handler = (b) async =>
        h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    final r2 = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect((r2 as StepSettled).terminal, isTrue);
  });

  test('사후 재검사: 정착 중(action 뒤·commit 직전) fence가 닫히면 모든 쓰기 롤백', () async {
    final fix = await h.start(items: [item(1), item(2)]);
    var inSettle = false;
    var calls = 0;
    final s = CampaignReconcileSender(
      writeRunner: algorithmSqlRunner((h.store).db),
      store: h.store,
      transport: h.transport,
      sign: (b) async => fakeDer(b),
      sequenceAllocator: () async => ++h.seq,
      // 정착 tx 안에서 첫 호출(사전)은 통과, 두 번째(사후)는 닫는다.
      scopeFence: (tx, wc) async {
        if (!inSettle) return true;
        calls++;
        return calls < 2;
      },
      scopeCurrent: () async => true,
      clock: () => h.clock,
    );
    h.transport.handler = (b) async {
      inSettle = true;
      return h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    };
    final r = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect(r, isA<StepLostScope>());
    expect(calls, 2);
    final rec = RecStore(h.db);
    expect(await rec.get(keyOf().stableId, 1, 'cert:account'), isNull);
    expect((await h.store.loadRun(keyOf()))!.state, isNot(CampaignStates.complete));
    expect((await rec.readGc()).reqGen, 0);
  });

  test('사후 재검사: K 생성 tx에서 action 뒤 fence가 닫히면 K·trav 쓰기 전부 롤백, HTTP 0', () async {
    await h.start(items: [item(1), item(2)]);
    var n = 0;
    final s = CampaignReconcileSender(
      writeRunner: algorithmSqlRunner((h.store).db),
      store: h.store,
      transport: h.transport,
      sign: (b) async => fakeDer(b),
      sequenceAllocator: () async => ++h.seq,
      scopeFence: (tx, wc) async {
        n++;
        return n < 2; // 사전(1)은 통과, 사후(2)에서 닫힘
      },
      scopeCurrent: () async => true,
      clock: () => h.clock,
    );
    final r = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect(r, isA<StepLostScope>());
    expect(h.transport.calls, 0);
    expect(await RecStore(h.db).keys(keyOf().stableId, 1, 'req:'), isEmpty);
    expect(await RecStore(h.db).get(keyOf().stableId, 1, 'cursor'), isNull);
  });
}

