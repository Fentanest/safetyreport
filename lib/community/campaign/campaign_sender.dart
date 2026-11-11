// Campaign 전송 (M1c): manifest 고정·서명·재전송 + campaign ingest envelope.
//
// coordinator(스케줄)와 v3 runtime·HTTP를 잇는 전송기. reconcile·certificate
// 판정(M1d)과 challenge 결합(M1e)은 하지 않고, 그 경계에서 멈춘다.
//
// 공유·분리 결정 (P2-A):
// - upload session·native sequence allocator는 normal lane과 공유한다.
//   campaign envelope도 같은 `prepareV3UploadSession` 세션과 세션 해시 키의
//   native 단조 sequence를 쓴다. 세션이 같으면 순서가 엇갈리지 않는다.
// - lease는 분리한다. sender는 실행별 token으로 CampaignStore run lease만
//   잡고, 일반 uploader의 `upload` lease는 건드리지 않는다.
// - v3 client state(SqlV3State)는 공유한다. run_identity 행은 generation별
//   key로 분리돼 있고, batch/ack head는 content-derived event_id라서
//   겹치지 않는다. envelope 재전송 멱등은 일반 lane과 같은 ACK 행을 쓴다.
//
// 전송 순서:
// 1. 시작 gate: 서버 권한·상태 훅(`evaluateCampaignStatus` == allowed,
//    key 세대에 결합) + 서버 광고에 campaign 계약(3) 포함(공통 형식 검증).
//    `[2]`/null/오형식·미활성·불허는 시작하지 않는다 (staging D24 통과).
// 2. run_id는 W4 adapter(`resolveSnapshot`)에서만 받는다. ID·snapshot·
//    최초 owner/login epoch·검증된 session binding을 함께 보존한다.
// 3. 목록판 고정 + write-ahead 확정: 버전·수·digest, key ASCII 정렬.
//    버전·페이지별 request_id·sequence·서명 대상 canonical payload를
//    ACK 전에 durable checkpoint에 먼저 쓴다.
// 4. campaign ingest envelope 전송 (V3Upload, 같은 lane).
// 5. 페이지·commit 서명·전송. 매 전송(서명 await 뒤 HTTP 직전 포함) 직전
//    고정 snapshot·epoch·binding·lease·run state를 재대조한다.
//    고정 뒤 바뀐 scope에서는 보내지 않고, 새 live를 기대값으로
//    재구성하지 않는다.
// 6. 예산(시간·요청)을 넘기면 checkpoint + next_retry 뒤 중단하고,
//    재시작하면 다음 페이지부터 이어 간다. 세션 갱신 땐 남은 요청을
//    새 session/request_id/sequence로 만든다.
// 7. 완료 판정·certificate 검증은 M1d가 맡는다. 여기서 complete 종결은 안 한다.
library;

import '../gate/status_read_cache.dart';

import '../challenge/challenge_join.dart';
import '../challenge/challenge_errors.dart' show rethrowSqlAuthorityFailure;
import '../auth/authorized_sql.dart' as auth;
import '../auth/product_auth_fence.dart' show authorizedV3StateRoot;
import '../challenge/challenge_store.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart'
    show AndroidAttestationProvider;
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart' show DatabaseFactory, Transaction;

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../attestation/session_contract.dart' show IssuedUploadSession;
import '../attestation/upload_session_cache.dart';
import '../capture/raw_capture_source.dart'
    show RawSnapshotLoad, loadStoredRawSnapshot;
import '../community_store.dart'
    show CommunityStore, isoUtc, newUuidV4;
import '../v3/canonical.dart';
import '../v3/capability.dart' show requireV3Capability;
import '../ownership/applied_view.dart' show AppliedPin;
import '../ownership/send_coordinator.dart' show SendBudget, SliceSendBudget;
import '../v3/client.dart'
    show OwnershipRulesV3Api, V3Api, V3Failure, V3Http;
import '../v3/persistence.dart' show v3StateScope, v3JournalEvidence;
import '../v3/run_identity.dart'
    show UploadRunSnapshot, scopeSnapshotMatchesLive;
import '../v3/upload.dart' show V3Upload;
import '../v3/upload_gate.dart' show prepareV3UploadSession;
import '../v3/wire.dart' show p1363FromDer, v3Hash;
import 'campaign_codec.dart';
import 'campaign_raw_inputs.dart'
    show campaignHeadNamespace, resolveCampaignRawInputs;
import 'campaign_coordinator.dart'
    show
        CampaignSliceBudget,
        CampaignStatusInput,
        CampaignCoordinator;
import 'campaign_run_adapter.dart';
import 'campaign_store.dart';
import 'manifest.dart';
import 'run_key.dart';

/// Campaign HTTP 전송기. 서명 전 본문을 받는다.
// sign 콜백의 계약: device 서명 DER 바이트를 돌려준다. ingest와 campaign
// 모두 같은 DER→P1363 변환·검증을 쓴다 (단일 서명 계약).
abstract class CampaignTransport {
  /// `POST /campaign/manifest` — manifest-ack 모양을 돌려준다.
  Future<Map<String, Object?>> postManifestPage(Map<String, Object?> body);

  /// `POST /campaign/manifest/commit` — reconcile 모양을 돌려준다 (M1d 해석).
  Future<Map<String, Object?>> postCommit(Map<String, Object?> body);
}

/// 실제 V3 HTTP 전송기 (P2-A): route·JWT·timeout·응답 검증은 [V3Api]가 맡는다.
class V3HttpCampaignTransport implements CampaignTransport {
  V3HttpCampaignTransport(this.api);

  final V3Api api;

  @override
  Future<Map<String, Object?>> postManifestPage(
          Map<String, Object?> body) =>
      api.post('community-ingest-v3/campaign/manifest', body);

  @override
  Future<Map<String, Object?>> postCommit(Map<String, Object?> body) =>
      api.post('community-ingest-v3/campaign/manifest/commit', body);
}

enum CampaignSendDecision {
  /// 전송할 것 없음 (권한·광고·scope·lease·저장 실패).
  notReady,

  /// 이번 실행에서 전송할 페이지를 모두 보내고 commit까지 받았다.
  /// 완료 판정은 M1d다.
  sent,

  /// 고정 snapshot 뒤 live가 바뀌어 전송을 멈췄다. 보내지 않았다.
  stoppedStaleScope,

  /// 예산 소진. checkpoint + next_retry 뒤 중단 (재시작 이어 가기).
  budgetExhausted,

  /// 서버가 거절했거나 판이 바뀌었다. slice 재발급 없이 중단한다.
  rejected,
}

class CampaignSendResult {
  const CampaignSendResult({
    required this.decision,
    required this.pagesSent,
    required this.committed,
    this.fault,
  });

  final CampaignSendDecision decision;
  final int pagesSent;
  final bool committed;
  final String? fault;
}

/// 세션 고정 필드 키 (manifest/commit 본문에 그대로 싣는다).
const _sessionKeys = [
  'session_id',
  'key_id',
  'account_id',
  'dataset_key',
  'connection_id',
  'consent_grant_id',
  'consent_epoch',
  'writer_epoch',
];

/// Campaign ingest envelope 배치 전송 1회분.
/// V3 lane(V3Upload)과 같은 공유 session·sequence·state를 쓴다.
typedef CampaignEnvelopeSender = Future<Map<String, int>> Function({
  required List<Map<String, Object?>> inputs,
  required CampaignManifestFix fix,
  required UploadRunSnapshot snapshot,
  required Map<String, int> revisionOverrides,
  required Future<bool> Function() current,
});

/// 제품 HTTP 경계와 sender 실행 fence를 잇는 셀 (P2-C).
///
/// V3Http의 current는 이 셀을 보고, sender는 snapshot·epoch·실행 token을
/// 확정하고 두 lease를 획득한 뒤 같은 규칙의 fence로 갈아끼운다. 고정
/// 전에는 호출자 fence + run 상태 fence이며, 고정 뒤에는 sender 실행 fence가
/// JWT 발급·갱신을 포함한 모든 HTTP를 같은 규칙으로 검사한다.
class CampaignTransportFence {
  CampaignTransportFence(Future<bool> Function() initial)
      : _caller = initial;

  final Future<bool> Function() _caller;
  Future<bool> Function()? _rule;

  /// caller fence와 sender 실행 fence를 함께 검사한다 (P2-C).
  /// 고정 이후에도 caller current가 버려지지 않는다.
  Future<bool> check() async {
    if (!await _caller()) return false;
    final rule = _rule;
    if (rule != null && !await rule()) return false;
    return true;
  }

  /// sender 실행 fence를 덧붙인다. caller fence를 대체하지 않는다.
  void update(Future<bool> Function() next) => _rule = next;
}

class CampaignSender {
  CampaignSender({
    required this.store,
    required this.writeRunner,
    required this.resolver,
    required this.transport,
    required this.sign,
    required this.envelopeSender,
    this.budget = const CampaignSliceBudget(),
    this.pageSize = 100,
    this.leaseDuration = const Duration(minutes: 2),
    this.retryDelay = const Duration(minutes: 15),
    this.sessionOwner,
    this.sequenceAllocator,
    this.loadRaw,
    this.transportFence,
    this.callerCurrent,
    this.accountControlPin,
    this.notePreparation,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// D90: the own account_upload.revision signed into every NEW manifest page
  /// and commit body (null provider = the explicit fresh-account value '0').
  /// A provider returning null = hold (no applied complete snapshot).
  final Future<AppliedPin?> Function()? accountControlPin;

  /// Binds the pin of the view a body came from to its request id (EM-P2-F).
  final void Function(String requestId, String stamp)? notePreparation;
  Future<AppliedPin?> _pin() async => accountControlPin == null
      ? const AppliedPin('0', '')
      : await accountControlPin!();

  final CampaignStore store;
  final auth.UnitSqlRunner writeRunner;

  Future<T> _sql<T>(Future<T> Function(Transaction) action) async {
    try {
      return await writeRunner<T>((tx, wc) async {
        final unit = auth.UnitAuthSession.current;
        if (unit == null) {
          auth.AuthSqlInvocation.deny(const auth.AuthStale('unit_execution_required'));
        }
        await unit.requireInTx(tx, wc);
        return action(tx);
      });
    } on auth.AuthBusinessWriteDeclined {
      if (T == bool) return false as T;
      rethrow;
    }
  }
  final W4CampaignRunIdAdapter resolver;
  final CampaignTransport transport;

  /// Device-key 서명: device 서명 DER 바이트를 돌려준다.
  /// ingest와 같은 DER→P1363 계약을 쓴다 (단일 서명 계약).
  final Future<List<int>> Function(List<int>) sign;

  /// campaign ingest envelope 전송 (같은 lane 공유 session·sequence).
  /// 제품 배선은 V3 lane 콜백을 넘긴다. 반환 map의 `requests` 키는
  /// 이번 호출이 실제 HTTP로 보낸 요청 수다 (예산 집계용).
  final CampaignEnvelopeSender envelopeSender;
  final CampaignSliceBudget budget;
  final int pageSize;
  final Duration leaseDuration;
  final Duration retryDelay;

  /// 현재 세션 owner 조회. null이면 auth 서비스에서 읽는다.
  /// 시험에서는 가짜를 주입한다.
  final Future<String?> Function()? sessionOwner;

  /// manifest/commit sequence 예약기. null이면 native allocator를
  /// 같은 session id 키로 쓴다 (envelope lane과 공유).
  /// 시험에서는 가짜를 주입한다.
  final Future<int> Function()? sequenceAllocator;

  /// 저장 원문 조회. null이면 실제 저장소에서 읽는다.
  /// 시험에서는 가짜를 주입한다.
  final Future<RawSnapshotLoad> Function(String)? loadRaw;

  /// 호출자 취소·유효성 조건 (P2-C). [_envelopeCurrent]가 sender 실행 조건과
  /// 함께 검사하므로, 고정 이후에도 caller current가 유지된다.
  /// null이면 검사하지 않는다.
  final Future<bool> Function()? callerCurrent;

  /// 제품 HTTP 경계(V3Http current)와 실행 fence를 잇는 셀 (P2-C).
  /// runCampaignLane이 기본 HTTP 경로를 쓸 때 넘긴다. sender는 snapshot·
  /// epoch·실행 token을 확정하고 두 lease를 획득한 뒤 같은 규칙의 fence로
  /// 갈아끼우므로, JWT 발급·갱신을 포함한 모든 HTTP가 고정 뒤에는 sender
  /// 실행 fence로 검사된다. 외부 callback에 lease 책임을 맡기지 않는다.
  /// 주입 V3Api 경로·단위 시험에서는 null이다.
  final CampaignTransportFence? transportFence;
  final DateTime Function() _clock;

  /// 한 번의 전송 실행. [leaseToken]은 coordinator가 claim한 실행 token을
  /// 넘길 때 쓰고, 비우면 sender가 실행별로 발급한다. [sessionLoginEpoch]는
  /// 고정 시점의 로그인 세대를 제공하고, 비우면 auth 서비스에서 읽는다.
  ///
  /// [onSnapshotFixedForTest]는 snapshot 고정 직후·첫 전송 전에 호출된다.
  /// 시험에서 live 회전·grant 교체를 끼워 넣어 결합 fence를 검증한다.
  Future<CampaignSendResult> send({
    required CampaignRunKey key,
    required String owner,
    required CampaignStatusInput status,
    required Map<String, Object?>? liveAdvertisement,
    required bool isStaging,
    required Map<String, Object?> sessionScope,
    required List<CampaignItem> Function() listItems,
    required DateTime now,
    String? leaseToken,
    Future<String?> Function()? sessionLoginEpoch,
    Future<void> Function()? onSnapshotFixedForTest,
  }) async {
    final unit = auth.UnitAuthSession.current;
    if (unit != null) {
      authorizedV3StateRoot(database: store.db, ticket: unit.ticket,
          write: writeRunner, scope: '__campaign_binding');
    }
    // 1. 서버 권한·상태 훅 (현재 key 세대에 결합) + 광고 gate (공통 형식 검증).
    if (CampaignCoordinator.evaluateCampaignStatus(status) != 'allowed' ||
        status.generation != key.generation) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    if (!isStaging) {
      try {
        requireV3Capability(liveAdvertisement);
      } on V3Failure {
        return const CampaignSendResult(
            decision: CampaignSendDecision.notReady,
            pagesSent: 0,
            committed: false);
      }
    }
    for (final k in _sessionKeys) {
      if (!sessionScope.containsKey(k)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.rejected,
            pagesSent: 0,
            committed: false,
            fault: 'session_missing:$k');
      }
    }
    // 2. ID + snapshot 고정 (W4 adapter에서만) + 최초 epoch/binding 보존.
    final snapshot = await resolver.resolveSnapshot(key);
    if (snapshot == null) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    final loginEpoch = await _readLoginEpoch(sessionLoginEpoch);
    if (!_bindingMatches(sessionScope, key, snapshot)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: 'session_binding_mismatch');
    }
    final fixed = _FixedScope(
      snapshot: snapshot,
      loginEpoch: loginEpoch,
      sessionScope: Map<String, Object?>.from(sessionScope),
    );
    await onSnapshotFixedForTest?.call();
    // 3. run 행 보장 + 실행별 lease token 선점 (중복 진입 배제).
    // 공유 V3State를 쓰는 동안 일반 lane과 겹치지 않도록 `upload` lease에도
    // 같은 token으로 참여한다 (해제는 역순). 어느 한쪽이라도 잡지 못하면
    // 시작하지 않는다.
    await store.observeSignal(key, now: now, binding: {
      'connection_id': snapshot.connectionId,
      'consent_grant_id': snapshot.consentGrantId,
      'writer_epoch': snapshot.writerEpoch,
      'contributor_fingerprint': snapshot.contributorFingerprint,
    });
    final record = await store.loadRun(key);
    if (record == null ||
        (record.state != CampaignStates.scheduled &&
            record.state != CampaignStates.active)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    if (record.nextRetryAt != null &&
        record.nextRetryAt!.isAfter(now.toUtc())) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    final token = leaseToken ?? 'campaign-run:${newUuidV4()}';
    // sequence 예약기는 같은 session id 키의 native allocator를 공유한다
    // (envelope lane과 같은 단조 수열). 세션 갱신 땐 그 세션의 allocator로
    // 다시 예약한다.
    final sessionIdForSeq = sessionScope['session_id'];
    final alloc = sequenceAllocator ??
        () => const AndroidAttestationProvider()
            .nextSequence(v3Hash('$sessionIdForSeq'));
    if (!await store.acquireLease(key, token, leaseDuration, now: now)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    var uploadLeaseHeld = false;
    try {
      uploadLeaseHeld = await _sql((tx) => resolver.store.acquireLease(
          'upload', 'campaign:$token', leaseDuration, executor: tx));
      if (!uploadLeaseHeld) {
        return const CampaignSendResult(
            decision: CampaignSendDecision.notReady,
            pagesSent: 0,
            committed: false);
      }
      // 고정 snapshot·epoch·실행 token + 두 lease 확보: 같은 실행 fence를
      // 제품 HTTP 경계(V3Http current)에도 연결한다 (P2-C). 이후 JWT
      // 발급·갱신을 포함한 모든 HTTP는 이 fence로 검사된다.
      transportFence?.update(
          () => _envelopeCurrent(key, token, fixed, sessionLoginEpoch));
      return await _sendLocked(
        key: key,
        owner: owner,
        token: token,
        alloc: alloc,
        sessionScope: sessionScope,
        listItems: listItems,
        now: now,
        fixed: fixed,
        sessionLoginEpoch: sessionLoginEpoch,
        attemptSeq: record.attemptSeq,
      );
    } finally {
      _attemptCtx.remove(token);
      try {
        await store.releaseLease(key, token, now: _clock().toUtc());
      } finally {
        if (uploadLeaseHeld) {
          try {
            await _sql<void>((tx) => resolver.store.releaseLease('upload', 'campaign:$token', tx));
          } catch (error, stack) {
            rethrowSqlAuthorityFailure(error, stack);
          }
        }
      }
    }
  }

  Future<bool> _settleFrozen(CampaignRunKey key, String token, int attemptSeq,
      List<CampaignPage> pages) async {
    try {
      return await _sql((tx) async {
        final rows = await tx.query('campaign_runs',
            where: 'run_key=?', whereArgs: [key.stableId]);
        if (rows.isEmpty) return false;
        final r = rows.single;
        final until = r['lease_until_ms'];
        if (r['lease_owner'] != token ||
            until is! num ||
            until <= _clock().toUtc().millisecondsSinceEpoch ||
            (r['attempt_seq'] as num?)?.toInt() != attemptSeq) {
          return false;
        }
        final out = await store.freezeAttemptBoard(
          key,
          attemptSeq,
          pages: [
            for (final page in pages)
              [for (final item in page.items) item.toJson()],
          ],
          executor: tx,
        );
        return out == FreezeOutcome.frozen || out == FreezeOutcome.replayed;
      });
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
  }

  /// 실행 token별 현재 attempt와 동결 후보 판 (lease가 token을 독점한다).
  final Map<String, ({int attemptSeq, List<CampaignPage> pages})> _attemptCtx =
      {};

  Future<CampaignSendResult> _sendLocked({
    required CampaignRunKey key,
    required String owner,
    required String token,
    required Future<int> Function() alloc,
    required Map<String, Object?> sessionScope,
    required List<CampaignItem> Function() listItems,
    required DateTime now,
    required _FixedScope fixed,
    required Future<String?> Function()? sessionLoginEpoch,
    required int attemptSeq,
  }) async {
    final snapshot = fixed.snapshot;
    // 4. 목록판 고정 (버전·수·digest, key ASCII 정렬).
    final List<CampaignItem> sorted;
    try {
      sorted = sortCampaignItemsAscii(listItems());
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return const CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: 'board_invalid');
    }
    final loaded = await _loadBoard(key, snapshot, sorted, sessionScope);
    if (loaded != null) {
      _attemptCtx[token] = (attemptSeq: attemptSeq, pages: loaded.pages);
    }
    if (loaded == null) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: 'checkpoint_unreadable');
    }
    if (loaded.boardChangedReason != null) {
      final reason = loaded.boardChangedReason!;
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: reason == 'board_invalid' ? 'board_invalid' : 'board_changed:$reason');
    }
    if (loaded.runChanged) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: 0,
          committed: false);
    }
    if (loaded.commitAcked) {
      // M1c-A 업그레이드: 이전 버전이 끝낸 committed 판은 동결 행이 없다.
      // 저장 digest와 이번 board digest가 같음은 _loadBoard가 이미 확인했으므로
      // 같은 pages를 원 manifest_version 그대로 동결 저장소에 정착한다(새 요청 0).
      if (!await _settleFrozen(key, token, attemptSeq, loaded.pages)) {
        return const CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: 0,
            committed: false,
            fault: 'freeze_fence');
      }
      // commit ACK까지 확인된 실행: 재전송하지 않는다 (P2-B).
      return const CampaignSendResult(
          decision: CampaignSendDecision.sent,
          pagesSent: 0,
          committed: true);
    }
    final fix = loaded.fix;
    final pages = loaded.pages;
    // write-ahead 확정: 버전·request_id·예약 sequence·canonical payload를
    // 첫 전송 전에 durable checkpoint에 먼저 쓴다. sequence는 같은 session의
    // 공유 allocator에서 미리 예약하고 재사용한다 (재예약 금지).
    var nextPage = loaded.nextPage;
    var sequences = List<int>.from(loaded.reservedSequences);
    if (sequences.length != fix.totalPages + 1) {
      sequences = [
        for (var i = 0; i < fix.totalPages + 1; i++) await alloc(),
      ];
    }
    final pageRequestIds = Map<int, String>.from(loaded.pageRequestIds);
    var commitRequestId = loaded.commitRequestId;
    var pendingKind = loaded.pendingKind;
    var pendingPage = loaded.pendingPage;
    String? pendingBody = loaded.pendingBody;
    for (var i = nextPage; i < fix.totalPages; i++) {
      pageRequestIds.putIfAbsent(i, () => newUuidV4());
    }
    commitRequestId ??= newUuidV4();
    if (!await _saveFenced(
        key, owner, token, snapshot, fix, nextPage, sequences,
        pageRequestIds, commitRequestId, pendingKind, pendingPage, pendingBody,
        sessionScope['session_id'],
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: 0,
          committed: false,
          fault: 'checkpoint_fence');
    }
    var sent = 0;
    var requests = 0;
    final startedAt = _clock();
    Future<bool> overBudget() async =>
        _clock().difference(startedAt) >= budget.timeBudget ||
        requests >= budget.maxRequests;
    Future<CampaignSendResult?> stopOnBudget() async {
      if (!await _saveFenced(
          key, owner, token, snapshot, fix, nextPage, sequences,
          pageRequestIds, commitRequestId, pendingKind, pendingPage,
          pendingBody, sessionScope['session_id'],
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
        return const CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: 0,
            committed: false,
            fault: 'checkpoint_fence');
      }
      if (!await store.setNextRetry(key, now.toUtc().add(retryDelay),
          owner: token, now: now, expectedAttemptSeq: attemptSeq)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false,
            fault: 'retry_fence');
      }
      return CampaignSendResult(
          decision: CampaignSendDecision.budgetExhausted,
          pagesSent: sent,
          committed: false);
    }

    // 5. campaign ingest envelope 전송 (같은 lane 공유 session·sequence).
    // 입력은 실제 저장 원문에서만 만들고, 부재·불일치는 unresolved로 둔다.
    {
      if (await overBudget()) {
        return (await stopOnBudget()) ??
            const CampaignSendResult(
                decision: CampaignSendDecision.budgetExhausted,
                pagesSent: 0,
                committed: false);
      }
      if (!await _stillCurrent(key, fixed, sessionLoginEpoch)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false);
      }
      try {
        final resolved = await resolveCampaignRawInputs(
          journalDb: store.db,
          loadRaw: loadRaw ?? loadStoredRawSnapshot,
          snapshot: snapshot,
          sorted: sorted,
          now: _clock,
          headNamespace: campaignHeadNamespace(key.generation, attemptSeq),
        );
        for (var i = 0; i < resolved.inputs.length; i += 20) {
          // chunk마다 예산을 다시 검사한다 (P2-D: 내부 재시작도 budget 대상).
          if (await overBudget()) {
            final stopped = await stopOnBudget();
            if (stopped != null) return stopped;
            return CampaignSendResult(
                decision: CampaignSendDecision.budgetExhausted,
                pagesSent: sent,
                committed: false);
          }
          final result = await envelopeSender(
            inputs: resolved.inputs.sublist(i, (i + 20).clamp(0, resolved.inputs.length)),
            fix: fix,
            snapshot: snapshot,
            revisionOverrides: {
              for (final input in resolved.inputs.sublist(
                  i, (i + 20).clamp(0, resolved.inputs.length)))
                input['source_report_id'] as String:
                    resolved.revisions[input['source_report_id']] ?? 1,
            },
            current: () => _envelopeCurrent(key, token, fixed, sessionLoginEpoch),
          );
          requests += result['requests'] ?? 0;
        }
      } on V3Failure catch (e) {
        if (uploadSessionRejected(e.code, status: e.httpStatus, mode: e.mode)) {
          return CampaignSendResult(decision: CampaignSendDecision.notReady,
            pagesSent: sent, committed: false, fault: 'session_renewal:${e.code}');
        }
        if (e.code == 'budget_exhausted') {
          return (await stopOnBudget()) ??
              CampaignSendResult(
                  decision: CampaignSendDecision.budgetExhausted,
                  pagesSent: sent,
                  committed: false);
        }
        return CampaignSendResult(
            decision: (e.retryable || e.queueHold)
                ? CampaignSendDecision.notReady
                : CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: 'envelope:${e.code}');
      } catch (e, stack) {
        rethrowSqlAuthorityFailure(e, stack);
        return CampaignSendResult(
            decision: CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: 'envelope:$e');
      }
    }
    // 6. 페이지 전송 (매 전송·ACK checkpoint 직전 재대조).
    while (nextPage < fix.totalPages) {
      if (await overBudget()) {
        final stopped = await stopOnBudget();
        if (stopped != null) return stopped;
        return CampaignSendResult(
            decision: CampaignSendDecision.budgetExhausted,
            pagesSent: sent,
            committed: false);
      }
      if (!await _stillCurrent(key, fixed, sessionLoginEpoch)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false);
      }
      final page = pages[nextPage];
      final requestId = pageRequestIds[nextPage]!;
      // 미확인 pending payload가 있으면 같은 canonical 요청으로 재전송한다.
      final Map<String, Object?> body;
      if (pendingKind == 'manifest' &&
          pendingPage == nextPage &&
          pendingBody != null &&
          _pendingRequestId(pendingBody) == requestId) {
        body = (jsonDecode(pendingBody) as Map).cast<String, Object?>();
      } else {
        final pin = await _pin();
        final acr = pin?.acr;
        if (pin == null || acr == null) {
          return CampaignSendResult(
              decision: CampaignSendDecision.notReady,
              pagesSent: sent,
              committed: false,
              fault: 'ownership_snapshot_pending');
        }
        body = _manifestPageBody(
          sessionScope: sessionScope,
          key: key,
          snapshot: snapshot,
          fix: fix,
          page: page,
          sequence: sequences[nextPage],
          requestId: requestId,
          acr: acr,
        );
        notePreparation?.call(requestId, pin.stamp);
      }
      pendingKind = 'manifest';
      pendingPage = nextPage;
      pendingBody = canonicalV3(body);
      if (!await _saveFenced(key, owner, token, snapshot, fix, nextPage,
          sequences, pageRequestIds, commitRequestId, pendingKind, pendingPage,
          pendingBody, sessionScope['session_id'],
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false,
            fault: 'checkpoint_fence');
      }
      // 서명 await 뒤 HTTP 직전 재검증 (P2-C): 고정 snapshot·epoch·실행
      // token·두 lease를 같은 실행 fence 하나로 확인한다.
      final signed = await _signBody(campaignManifestRoute, body);
      if (!await _envelopeCurrent(key, token, fixed, sessionLoginEpoch)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false,
            fault: 'checkpoint_fence');
      }
      final Map<String, Object?> ack;
      try {
        ack = await transport.postManifestPage(signed);
      } on V3Failure catch (e) {
        if (uploadSessionRejected(e.code, status: e.httpStatus, mode: e.mode)) {
          return CampaignSendResult(decision: CampaignSendDecision.notReady,
            pagesSent: sent, committed: false, fault: 'session_renewal:${e.code}');
        }
        if (e.code == 'budget_exhausted') {
          return (await stopOnBudget()) ??
              CampaignSendResult(
                  decision: CampaignSendDecision.budgetExhausted,
                  pagesSent: sent,
                  committed: false);
        }
        if (e.code == 'ownership_refresh_required' ||
            e.code == 'ownership_rebuild_required') {
          // Refused before any write: the changed ACR makes a NEW transport —
          // new request ID, new reserved sequences (this unit onward keeps the
          // order), so the next slice builds/digests/signs a fresh body. A
          // stored exact replay (pending bytes) is never edited, only dropped.
          pendingKind = null;
          pendingPage = -1;
          pendingBody = null;
          pageRequestIds[nextPage] = newUuidV4();
          for (var i = nextPage; i <= fix.totalPages; i++) {
            sequences[i] = await alloc();
          }
          await _saveFenced(key, owner, token, snapshot, fix, nextPage,
              sequences, pageRequestIds, commitRequestId, pendingKind,
              pendingPage, pendingBody, sessionScope['session_id'],
              expectedLoginEpoch: fixed.loginEpoch,
              sessionLoginEpoch: sessionLoginEpoch);
        }
        return CampaignSendResult(
            decision: (e.retryable || e.queueHold)
                ? CampaignSendDecision.notReady
                : CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: 'transport:${e.code}');
      } catch (e, stack) {
        rethrowSqlAuthorityFailure(e, stack);
        return CampaignSendResult(
            decision: CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: 'transport:$e');
      }
      requests++;
      final fault = _checkPageAck(fix, page, ack,
          requestId: requestId, generation: key.generation);
      if (fault != null) {
        return CampaignSendResult(
            decision: CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: fault);
      }
      sent++;
      nextPage++;
      pendingKind = null;
      pendingPage = -1;
      pendingBody = null;
      if (!await _saveFenced(key, owner, token, snapshot, fix, nextPage,
          sequences, pageRequestIds, commitRequestId, pendingKind, pendingPage,
          pendingBody, sessionScope['session_id'],
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false,
            fault: 'checkpoint_fence');
      }
    }
    // 7. commit (매 전송·ACK checkpoint 직전 재대조).
    if (await overBudget()) {
      final stopped = await stopOnBudget();
      if (stopped != null) return stopped;
      return CampaignSendResult(
          decision: CampaignSendDecision.budgetExhausted,
          pagesSent: sent,
          committed: false);
    }
    if (!await _stillCurrent(key, fixed, sessionLoginEpoch)) {
      return CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: sent,
          committed: false);
    }
    Map<String, Object?> commitBody;
    if (pendingKind == 'commit' &&
        pendingBody != null &&
        _pendingRequestId(pendingBody) == commitRequestId) {
      commitBody = (jsonDecode(pendingBody) as Map).cast<String, Object?>();
    } else {
      final pin = await _pin();
      final acr = pin?.acr;
      if (pin == null || acr == null) {
        return CampaignSendResult(
            decision: CampaignSendDecision.notReady,
            pagesSent: sent,
            committed: false,
            fault: 'ownership_snapshot_pending');
      }
      commitBody = _commitBody(
        sessionScope: sessionScope,
        key: key,
        snapshot: snapshot,
        fix: fix,
        sequence: sequences[fix.totalPages],
        requestId: commitRequestId,
        acr: acr,
      );
      notePreparation?.call(commitRequestId, pin.stamp);
    }
    pendingKind = 'commit';
    pendingPage = nextPage;
    pendingBody = canonicalV3(commitBody);
    if (!await _saveFenced(key, owner, token, snapshot, fix, nextPage,
        sequences, pageRequestIds, commitRequestId, pendingKind, pendingPage,
        pendingBody, sessionScope['session_id'],
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
      return CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: sent,
          committed: false,
          fault: 'checkpoint_fence');
    }
    // 서명 await 뒤 HTTP 직전 재검증 (P2-C): 고정 snapshot·epoch·실행
    // token·두 lease를 같은 실행 fence 하나로 확인한다.
    final signedCommit = await _signBody(campaignCommitRoute, commitBody);
    if (!await _envelopeCurrent(key, token, fixed, sessionLoginEpoch)) {
      return CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: sent,
          committed: false,
          fault: 'checkpoint_fence');
    }
    Map<String, Object?> commitAck;
    try {
      commitAck = await transport.postCommit(signedCommit);
    } on V3Failure catch (e) {
        if (uploadSessionRejected(e.code, status: e.httpStatus, mode: e.mode)) {
          return CampaignSendResult(decision: CampaignSendDecision.notReady,
            pagesSent: sent, committed: false, fault: 'session_renewal:${e.code}');
        }
      if (e.code == 'budget_exhausted') {
        return (await stopOnBudget()) ??
            CampaignSendResult(
                decision: CampaignSendDecision.budgetExhausted,
                pagesSent: sent,
                committed: false);
      }
      if (e.code == 'ownership_refresh_required' ||
            e.code == 'ownership_rebuild_required') {
        // Refused before any write: new commit request ID + sequence for the
        // changed ACR (see the manifest page branch).
        pendingKind = null;
        pendingPage = -1;
        pendingBody = null;
        commitRequestId = newUuidV4();
        sequences[fix.totalPages] = await alloc();
        await _saveFenced(key, owner, token, snapshot, fix, nextPage,
            sequences, pageRequestIds, commitRequestId, pendingKind,
            pendingPage, pendingBody, sessionScope['session_id'],
            expectedLoginEpoch: fixed.loginEpoch,
            sessionLoginEpoch: sessionLoginEpoch);
      }
      return CampaignSendResult(
          decision: (e.retryable || e.queueHold)
              ? CampaignSendDecision.notReady
              : CampaignSendDecision.rejected,
          pagesSent: sent,
          committed: false,
          fault: 'transport:${e.code}');
    } catch (e, stack) {
        rethrowSqlAuthorityFailure(e, stack);
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: sent,
          committed: false,
          fault: 'transport:$e');
    }
    requests++;
    final commitFault = _checkCommitAck(commitAck, key, snapshot, fix,
        requestId: commitRequestId);
    if (commitFault != null) {
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: sent,
          committed: false,
          fault: commitFault);
    }
    pendingKind = null;
    pendingPage = -1;
    pendingBody = null;
    // commit ACK 확인 저장이 실패하면 중단 상태로 전파한다 (P2-D).
    // 서버는 이미 받았으므로 재시작은 같은 request_id로 멱등 재전송한다.
    if (!await _saveFenced(key, owner, token, snapshot, fix, nextPage,
        sequences, pageRequestIds, commitRequestId, pendingKind, pendingPage,
        pendingBody, sessionScope['session_id'],
        commitAcked: true,
        expectedLoginEpoch: fixed.loginEpoch,
        sessionLoginEpoch: sessionLoginEpoch)) {
      return CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: sent,
          committed: true,
          fault: 'commit_checkpoint_fence');
    }
    await store.setNextRetry(key, null,
        owner: token, now: now, expectedAttemptSeq: attemptSeq);
    return CampaignSendResult(
        decision: CampaignSendDecision.sent, pagesSent: sent, committed: true);
  }

  /// 전송 직전 재대조: 고정 snapshot·epoch·binding과 현재 live가 같은지.
  /// 고정 뒤 바뀐 scope에서는 보내지 않고, 새 live를 기대값으로
  /// 재구성하지 않는다.
  Future<bool> _stillCurrent(CampaignRunKey key, _FixedScope fixed,
      Future<String?> Function()? sessionLoginEpoch) async {
    final loginEpoch = await _readLoginEpoch(sessionLoginEpoch);
    if (loginEpoch != fixed.loginEpoch) return false;
    final fresh = await resolver.resolveSnapshot(key);
    if (fresh == null || fresh.runId != fixed.snapshot.runId) return false;
    final s = fixed.snapshot;
    return fresh.owner == s.owner &&
        fresh.datasetKey == s.datasetKey &&
        fresh.localDatasetId == s.localDatasetId &&
        fresh.campaignGeneration == s.campaignGeneration &&
        fresh.connectionId == s.connectionId &&
        fresh.consentGrantId == s.consentGrantId &&
        fresh.writerEpoch == s.writerEpoch &&
        fresh.contributorFingerprint == s.contributorFingerprint;
  }

  /// 전송·ACK checkpoint fence (읽기 전용): lease 소유·만료 + run 비종결·
  /// 세대 일치 + 고정 snapshot live 동등 + upload lease 보유.
  /// 서명·HTTP 대기 뒤 호출한다. 실제 저장은 [_saveFenced]가 같은 조건을
  /// 하나의 transaction으로 확인하며 수행한다.
  ///
  /// ingest envelope 진행 fence: 서명·HTTP·ingest 대기점마다 owner/epoch/
  /// snapshot + campaign run lease/state + upload lease를 함께 확인한다
  /// (P2-C). lease 상실·superseded·epoch 변경 중 하나라도 걸리면 ingest
  /// HTTP를 더 보내지 않고 중단한다.
  /// manifest/commit HTTP 직전 재검증과 ACK 쓰기 fence도 이 하나로 통일한다:
  /// HTTP 직전·401 재시도·ACK 쓰기 모두 같은 실행 유효성 규칙을 쓴다.
  /// 고정 이후에도 호출자 current를 함께 검사하므로, fence 교체가 caller
  /// 조건을 버리지 않는다.
  Future<bool> _envelopeCurrent(CampaignRunKey key, String token,
      _FixedScope fixed, Future<String?> Function()? sessionLoginEpoch) async {
    final caller = callerCurrent;
    if (caller != null && !await caller()) return false;
    if (!await _stillCurrent(key, fixed, sessionLoginEpoch)) return false;
    return _checkpointFenced(key, token, fixed.snapshot);
  }
  Future<bool> _checkpointFenced(CampaignRunKey key, String token,
      UploadRunSnapshot snapshot) async {
    CampaignRunRecord record;
    try {
      final loaded = await store.loadRun(key);
      if (loaded == null) return false;
      record = loaded;
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
    if (record.state != CampaignStates.scheduled &&
        record.state != CampaignStates.active) {
      return false;
    }
    if (record.key.generation != key.generation) return false;
    if (record.leaseOwner != token) return false;
    // M1c-A: 서명·HTTP 대기 중 roll이 확정됐으면 옛 attempt는 더 보내지 않는다.
    final pinned = _attemptCtx[token];
    if (pinned != null && pinned.attemptSeq != record.attemptSeq) return false;
    if (record.leaseUntil == null ||
        !record.leaseUntil!.isAfter(_clock().toUtc())) {
      return false;
    }
    Map<String, Object?>? lease;
    try {
      lease = await resolver.store.leaseRow('upload');
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
    if (lease == null ||
        lease['owner'] != 'campaign:$token' ||
        (lease['until'] as String?)?.compareTo(isoUtc(_clock().toUtc())) !=
            1) {
      return false;
    }
    final liveOwner = await _readSessionOwner();
    Map<String, Object?>? live;
    String local;
    try {
      live = await resolver.store.activeContext();
      local = await resolver.store.localDatasetId();
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
    // live 컨텍스트에는 campaign_generation이 없으므로 key 세대로 보정한다.
    final liveScope = {...?live, 'campaign_generation': key.generation};
    return scopeSnapshotMatchesLive(
      expected: snapshot,
      liveOwner: liveOwner,
      liveContext: liveScope,
      liveLocal: local,
    );
  }

  Future<String?> _readSessionOwner() async {
    if (sessionOwner != null) {
      try {
        return await sessionOwner!();
      } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
        return null;
      }
    }
    try {
      return await CommunityAuthService.instance.sessionUserId();
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return null;
    }
  }

  Future<String?> _readLoginEpoch(
      Future<String?> Function()? sessionLoginEpoch) async {
    if (sessionLoginEpoch != null) {
      try {
        return await sessionLoginEpoch();
      } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
        return null;
      }
    }
    try {
      final id =
          await CommunityAuthService.instance.workLogIdentity();
      return id?.loginEpoch;
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return null;
    }
  }

  // -- 보드 고정 · checkpoint ------------------------------------------

  /// 저장된 checkpoint와 이번 판을 합쳐 전송 기준을 고정한다.
  /// 첫 실행은 새 manifest_version을 발급하고, 재시작은 저장값을 재사용한다.
  /// 저장 판과 이번 판의 digest가 다르면 boardChanged, 저장 run_id와 이번
  /// snapshot run_id가 다르면 runChanged다. 세션이 바뀌면 남은 요청의
  /// request_id·sequence를 새로 만든다 (README: 새 session/request/sequence).
  Future<_LoadedBoard?> _loadBoard(
      CampaignRunKey key,
      UploadRunSnapshot snapshot,
      List<CampaignItem> sorted,
      Map<String, Object?> sessionScope) async {
    CampaignRunRecord? record;
    try {
      record = await store.loadRun(key);
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return null;
    }
    final cp = record?.checkpoint ?? const <String, Object?>{};
    final storedVersion = cp['manifest_version'];
    final manifestVersion =
        storedVersion is String && storedVersion.isNotEmpty
            ? storedVersion
            : newUuidV4();
    CampaignManifestFix fix;
    List<CampaignPage> pages;
    try {
      final built = buildCampaignManifest(
        sortedItems: sorted,
        pageSize: pageSize,
        manifestVersion: manifestVersion,
      );
      fix = built.fix;
      pages = built.pages;
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return _LoadedBoard.invalid();
    }
    if (record == null) {
      return _LoadedBoard.fresh(fix: fix, pages: pages);
    }
    final storedSha = cp['manifest_sha256'];
    if (storedSha is String) {
      if (storedSha != fix.manifestSha256) {
        return _LoadedBoard.changed('manifest_sha256');
      }
      if (cp['total_pages'] != fix.totalPages ||
          cp['total_items'] != fix.totalItems) {
        return _LoadedBoard.changed('counts');
      }
      final storedRun = cp['run_id'];
      if (storedRun is String && storedRun != snapshot.runId) {
        return _LoadedBoard.runChanged();
      }
    }
    // 세션 갱신: 남은 요청을 새 session/request_id/sequence로 만든다.
    final sessionChanged = cp['session_id'] is String &&
        sessionScope['session_id'] is String &&
        cp['session_id'] != sessionScope['session_id'];
    int asInt(Object? v, int fallback) =>
        v is num ? v.toInt() : fallback;
    final rawIds = cp['page_request_ids'];
    final pageRequestIds = <int, String>{
      if (rawIds is Map && !sessionChanged)
        for (final e in rawIds.entries)
          asInt(int.tryParse('${e.key}'), -1): '${e.value}',
    }..remove(-1);
    final storedSequences = cp['reserved_sequences'];
    final reservedSequences = (storedSequences is List &&
            !sessionChanged &&
            storedSequences.length == fix.totalPages + 1 &&
            storedSequences.every((e) => e is int))
        ? storedSequences.cast<int>().toList()
        : <int>[];
    return _LoadedBoard.resume(
      fix: fix,
      pages: pages,
      nextPage: asInt(cp['next_page'], 0),
      reservedSequences: reservedSequences,
      pageRequestIds: pageRequestIds,
      commitRequestId:
          sessionChanged ? null : cp['commit_request_id'] as String?,
      pendingKind: sessionChanged ? null : cp['pending_kind'] as String?,
      pendingPage: asInt(cp['pending_page'], -1),
      pendingBody:
          sessionChanged ? null : cp['pending_body'] as String?,
      commitAcked: cp['commit_acked'] == true,
    );
  }

  /// 원자 checkpoint 저장 (P2-C): 같은 transaction 안에서 live scope
  /// 동등 + run lease 소유·만료·비종결·세대 + upload lease 보유 +
  /// 고정 login epoch 유효성을 확인하고 조건부로 1행만 쓴다.
  /// 검증 전 쓰기 금지: stale ACK 뒤에도 checkpoint가 전진하지 않는다.
  /// 0-row면 false (즉시 중단).
  Future<bool> _saveCheckpoint(
    CampaignRunKey key,
    String owner,
    String token,
    UploadRunSnapshot snapshot,
    CampaignManifestFix fix,
    int nextPage,
    List<int> reservedSequences,
    Map<int, String> pageRequestIds,
    String? commitRequestId,
    String? pendingKind,
    int pendingPage,
    String? pendingBody,
    Object? sessionId, {
    bool commitAcked = false,
    String? expectedLoginEpoch,
    Future<String?> Function()? sessionLoginEpoch,
  }) async {
    try {
      final liveOwner = await _readSessionOwner();
      // epoch는 tx 직전에 읽고 tx 안에서 fixed 값과 대조한다.
      final loginEpoch = await _readLoginEpoch(sessionLoginEpoch);
      final now = _clock().toUtc();
      final values = {
        'manifest_version': fix.manifestVersion,
        'manifest_sha256': fix.manifestSha256,
        'total_pages': fix.totalPages,
        'total_items': fix.totalItems,
        'page_shas': fix.pageShas,
        'next_page': nextPage,
        'reserved_sequences': reservedSequences,
        'page_request_ids':
            {for (final e in pageRequestIds.entries) '${e.key}': e.value},
        'commit_request_id': ?commitRequestId,
        'pending_kind': ?pendingKind,
        'pending_page': pendingPage,
        'pending_body': ?pendingBody,
        'run_id': snapshot.runId,
        'session_id': ?sessionId,
        if (commitAcked) 'commit_acked': true,
      };
      final changed = await _sql((tx) async {
        // 0. 고정 login epoch 유효성 (auth epoch 변경과 저장 사이 경쟁 처리).
        if (expectedLoginEpoch != null && loginEpoch != expectedLoginEpoch) {
          return 0;
        }
        // 1. live scope가 고정 snapshot과 같은지 (같은 tx 안에서 읽기).
        final ctxRows = await tx.query('context', where: 'id=1');
        if (ctxRows.isEmpty || ctxRows.single['state'] != 'active') {
          return 0;
        }
        final localRows = await tx.query('meta',
            columns: ['value'], where: 'key=?', whereArgs: ['local_dataset_id']);
        final local = localRows.isEmpty
            ? ''
            : '${localRows.single['value']}';
        if (!_snapshotMatchesRow(snapshot, ctxRows.single, local, liveOwner,
            key)) {
          return 0;
        }
        // 2. campaign run lease 소유·만료·비종결·세대.
        final runRows = await tx.query('campaign_runs',
            where: 'run_key=?', whereArgs: [key.stableId]);
        if (runRows.isEmpty) return 0;
        final r = runRows.single;
        if (r['lease_owner'] != token) return 0;
        final until = r['lease_until_ms'];
        if (until is! num || until <= now.millisecondsSinceEpoch) return 0;
        final state = r['state'];
        if (state != CampaignStates.scheduled &&
            state != CampaignStates.active) {
          return 0;
        }
        if ((r['generation'] as num?)?.toInt() != key.generation) return 0;
        // 3. upload lease 보유 (공유 V3State 원자성).
        final leaseRows = await tx.query('leases',
            columns: ['owner', 'until'], where: 'name=?',
            whereArgs: ['upload']);
        if (leaseRows.isEmpty) return 0;
        final l = leaseRows.single;
        if (l['owner'] != 'campaign:$token') return 0;
        if ((l['until'] as String?)?.compareTo(isoUtc(now)) != 1) {
          return 0;
        }
        // 4. 조건부 쓰기 (같은 tx). attempt_seq CAS: 옛 attempt의 늦은
        // 쓰기는 0행이다 (M1c-A). 동결 판(items+색인)은 같은 tx에서 먼저
        // 확인·저장하고, 달라진 집합·닫힌 attempt는 거절해 checkpoint도 쓰지 않는다.
        final ctxAttempt = _attemptCtx[token];
        if (ctxAttempt != null) {
          final frozen = await store.freezeAttemptBoard(
            key,
            ctxAttempt.attemptSeq,
            pages: [
              for (final page in ctxAttempt.pages)
                [for (final item in page.items) item.toJson()],
            ],
            executor: tx,
          );
          if (frozen == FreezeOutcome.changedRejected ||
              frozen == FreezeOutcome.notOpenRejected) {
            return 0;
          }
        }
        final updated = await tx.update(
          'campaign_runs',
          {
            'checkpoint_json': jsonEncode(values),
            'updated_at_ms': now.millisecondsSinceEpoch,
          },
          where: ctxAttempt != null
              ? 'run_key=? AND lease_owner=? AND attempt_seq=?'
              : 'run_key=? AND lease_owner=?',
          whereArgs: [key.stableId, token, ?ctxAttempt?.attemptSeq],
        );
        // 동결 행만 남는 부분 상태를 만들지 않는다: 0행이면 tx 전체를 되돌린다.
        if (updated != 1) throw StateError('checkpoint_cas_rollback');
        return updated;
      });
      return changed == 1;
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
  }

  /// 고정 snapshot이 DB 행(scope·local·binding)과 같은지 (tx 안에서 대조용).
  /// login epoch는 auth 세션에서 대조하므로 여기서 다루지 않는다.
  bool _snapshotMatchesRow(
    UploadRunSnapshot s,
    Map<String, Object?> ctx,
    String local,
    String? liveOwner,
    CampaignRunKey key,
  ) {
    if (liveOwner == null || liveOwner != s.owner) return false;
    if (key.accountId != s.owner) return false;
    if (local != s.localDatasetId) return false;
    if (ctx['dataset_key'] != s.datasetKey) return false;
    if (key.generation != s.campaignGeneration) return false;
    if (ctx['connection_id'] != s.connectionId) return false;
    if (ctx['consent_grant_id'] != s.consentGrantId) return false;
    if (ctx['writer_epoch'] != s.writerEpoch) return false;
    if (ctx['contributor_fingerprint'] != s.contributorFingerprint) {
      return false;
    }
    return true;
  }

  /// checkpoint 저장 + fence. 저장 0-row이거나 fence가 깨지면 false다.
  /// 서명·HTTP 대기 뒤에 호출한다. [expectedLoginEpoch]가 있으면 tx 안에서
  /// fixed epoch 유효성까지 확인한다.
  Future<bool> _saveFenced(
    CampaignRunKey key,
    String owner,
    String token,
    UploadRunSnapshot snapshot,
    CampaignManifestFix fix,
    int nextPage,
    List<int> reservedSequences,
    Map<int, String> pageRequestIds,
    String? commitRequestId,
    String? pendingKind,
    int pendingPage,
    String? pendingBody,
    Object? sessionId, {
    bool commitAcked = false,
    String? expectedLoginEpoch,
    Future<String?> Function()? sessionLoginEpoch,
  }) async {
    if (!await _saveCheckpoint(
      key,
      owner,
      token,
      snapshot,
      fix,
      nextPage,
      reservedSequences,
      pageRequestIds,
      commitRequestId,
      pendingKind,
      pendingPage,
      pendingBody,
      sessionId,
      commitAcked: commitAcked,
      expectedLoginEpoch: expectedLoginEpoch,
      sessionLoginEpoch: sessionLoginEpoch,
    )) {
      return false;
    }
    return _checkpointFenced(key, token, snapshot);
  }

  // -- 본문 · 서명 · ACK 검증 -------------------------------------------

  Map<String, Object?> _baseBody({
    required Map<String, Object?> sessionScope,
    required CampaignRunKey key,
    required UploadRunSnapshot snapshot,
    required CampaignManifestFix fix,
    required int sequence,
    required String requestId,
    required String acr,
  }) =>
      {
        'protocol': 3,
        'contract': 'community-ingest-v3',
        'request_id': requestId,
        'account_control_revision': acr,
        'purpose': 'campaign',
        'session_id': sessionScope['session_id'],
        'key_id': sessionScope['key_id'],
        'account_id': key.accountId,
        'dataset_key': key.datasetKey,
        'connection_id': sessionScope['connection_id'],
        'consent_grant_id': sessionScope['consent_grant_id'],
        'consent_epoch': sessionScope['consent_epoch'],
        'writer_epoch': sessionScope['writer_epoch'],
        'sequence': sequence,
        'campaign_generation': key.generation,
        'manifest_version': fix.manifestVersion,
        'run_id': snapshot.runId,
      };

  Map<String, Object?> _manifestPageBody({
    required Map<String, Object?> sessionScope,
    required CampaignRunKey key,
    required UploadRunSnapshot snapshot,
    required CampaignManifestFix fix,
    required CampaignPage page,
    required int sequence,
    required String requestId,
    required String acr,
  }) =>
      {
        ..._baseBody(
          sessionScope: sessionScope,
          key: key,
          snapshot: snapshot,
          fix: fix,
          sequence: sequence,
          requestId: requestId,
          acr: acr,
        ),
        'total_pages': fix.totalPages,
        'total_items': fix.totalItems,
        'manifest_sha256': fix.manifestSha256,
        'page': page.index,
        'page_sha256': page.pageSha256,
        'items': [for (final item in page.items) item.toJson()],
      };

  Map<String, Object?> _commitBody({
    required Map<String, Object?> sessionScope,
    required CampaignRunKey key,
    required UploadRunSnapshot snapshot,
    required CampaignManifestFix fix,
    required int sequence,
    required String requestId,
    required String acr,
  }) =>
      {
        ..._baseBody(
          sessionScope: sessionScope,
          key: key,
          snapshot: snapshot,
          fix: fix,
          sequence: sequence,
          requestId: requestId,
          acr: acr,
        ),
        'total_pages': fix.totalPages,
        'total_items': fix.totalItems,
        'manifest_sha256': fix.manifestSha256,
      };

  /// Device-key 서명: DER 바이트를 받아 P1363으로 변환한다.
  /// ingest와 같은 DER→P1363 계약을 쓴다 (단일 서명 계약).
  Future<Map<String, Object?>> _signBody(
      String route, Map<String, Object?> body) async {
    final sig = p1363FromDer(await sign(campaignSigningBytes(route, body)));
    final encoded = base64Url.encode(sig).replaceAll('=', '');
    return {...body, 'signature': encoded};
  }

  /// manifest-ack 검증: request·generation·version·page·digest·stored 상관.
  /// 누락·중복·다른 판·digest 불일치는 거절한다.
  String? _checkPageAck(CampaignManifestFix fix, CampaignPage page,
      Map<String, Object?> ack,
      {required String requestId,
      required int generation}) {
    if (ack['protocol'] != 3) return 'ack_protocol';
    if (ack['request_id'] != requestId) return 'ack_request_mismatch';
    if (ack['campaign_generation'] != generation) {
      return 'ack_generation_mismatch';
    }
    if (ack['manifest_version'] != fix.manifestVersion) {
      return 'ack_board_mismatch';
    }
    if (ack['page'] != page.index) return 'ack_page_mismatch';
    if (ack['page_sha256'] != page.pageSha256 ||
        ack['page_sha256'] != fix.pageShas[page.index]) {
      return 'ack_digest_mismatch';
    }
    if (ack['stored'] != true) return 'ack_not_stored';
    return null;
  }

  /// commit 응답 검증: echo·필수 형식 상관 (certificate 판정은 M1d).
  String? _checkCommitAck(Map<String, Object?> ack, CampaignRunKey key,
      UploadRunSnapshot snapshot, CampaignManifestFix fix,
      {required String requestId}) {
    if (ack['protocol'] != 3) return 'commit_protocol';
    if (ack['request_id'] != requestId) return 'commit_request_mismatch';
    if (ack['campaign_generation'] is! int ||
        ack['campaign_generation'] != key.generation) {
      return 'commit_generation_mismatch';
    }
    if (ack['manifest_version'] != fix.manifestVersion) {
      return 'commit_board_mismatch';
    }
    final runId = ack['run_id'];
    if (runId != null && runId != snapshot.runId) {
      return 'commit_run_mismatch';
    }
    return null;
  }
}

/// 고정 시점 값 묶음: ID·snapshot·로그인 epoch·검증된 session binding.
class _FixedScope {
  const _FixedScope({
    required this.snapshot,
    required this.loginEpoch,
    required this.sessionScope,
  });

  final UploadRunSnapshot snapshot;
  final String? loginEpoch;
  final Map<String, Object?> sessionScope;
}

/// session binding이 snapshot과 같은 scope인지 (P2-C).
/// body에 fixed ID와 다른 binding을 섞지 않는다.
bool _bindingMatches(Map<String, Object?> sessionScope, CampaignRunKey key,
    UploadRunSnapshot snapshot) {
  return sessionScope['account_id'] == key.accountId &&
      sessionScope['dataset_key'] == key.datasetKey &&
      sessionScope['connection_id'] == snapshot.connectionId &&
      sessionScope['consent_grant_id'] == snapshot.consentGrantId &&
      sessionScope['writer_epoch'] == snapshot.writerEpoch;
}

class _LoadedBoard {
  const _LoadedBoard._({
    required this.fix,
    required this.pages,
    required this.nextPage,
    required this.reservedSequences,
    required this.pageRequestIds,
    required this.commitRequestId,
    required this.pendingKind,
    required this.pendingPage,
    required this.pendingBody,
    required this.boardChangedReason,
    required this.runChanged,
    required this.commitAcked,
  });

  factory _LoadedBoard.fresh({
    required CampaignManifestFix fix,
    required List<CampaignPage> pages,
  }) =>
      _LoadedBoard._(
        fix: fix,
        pages: pages,
        nextPage: 0,
        reservedSequences: const [],
        pageRequestIds: const {},
        commitRequestId: null,
        pendingKind: null,
        pendingPage: -1,
        pendingBody: null,
        boardChangedReason: null,
        runChanged: false,
        commitAcked: false,
      );

  factory _LoadedBoard.resume({
    required CampaignManifestFix fix,
    required List<CampaignPage> pages,
    required int nextPage,
    required List<int> reservedSequences,
    required Map<int, String> pageRequestIds,
    required String? commitRequestId,
    required String? pendingKind,
    required int pendingPage,
    required String? pendingBody,
    required bool commitAcked,
  }) =>
      _LoadedBoard._(
        fix: fix,
        pages: pages,
        nextPage: nextPage,
        reservedSequences: reservedSequences,
        pageRequestIds: pageRequestIds,
        commitRequestId: commitRequestId,
        pendingKind: pendingKind,
        pendingPage: pendingPage,
        pendingBody: pendingBody,
        boardChangedReason: null,
        runChanged: false,
        commitAcked: commitAcked,
      );

  factory _LoadedBoard.invalid() => _LoadedBoard._(
        fix: const CampaignManifestFix(
          manifestVersion: '',
          totalPages: 0,
          totalItems: 0,
          manifestSha256: '',
          pageShas: [],
        ),
        pages: const [],
        nextPage: 0,
        reservedSequences: const [],
        pageRequestIds: const {},
        commitRequestId: null,
        pendingKind: null,
        pendingPage: -1,
        pendingBody: null,
        boardChangedReason: 'board_invalid',
        runChanged: false,
        commitAcked: false,
      );

  factory _LoadedBoard.changed(String reason) => _LoadedBoard._(
        fix: const CampaignManifestFix(
          manifestVersion: '',
          totalPages: 0,
          totalItems: 0,
          manifestSha256: '',
          pageShas: [],
        ),
        pages: const [],
        nextPage: 0,
        reservedSequences: const [],
        pageRequestIds: const {},
        commitRequestId: null,
        pendingKind: null,
        pendingPage: -1,
        pendingBody: null,
        boardChangedReason: reason,
        runChanged: false,
        commitAcked: false,
      );

  factory _LoadedBoard.runChanged() => _LoadedBoard._(
        fix: const CampaignManifestFix(
          manifestVersion: '',
          totalPages: 0,
          totalItems: 0,
          manifestSha256: '',
          pageShas: [],
        ),
        pages: const [],
        nextPage: 0,
        reservedSequences: const [],
        pageRequestIds: const {},
        commitRequestId: null,
        pendingKind: null,
        pendingPage: -1,
        pendingBody: null,
        boardChangedReason: null,
        runChanged: true,
        commitAcked: false,
      );

  final CampaignManifestFix fix;
  final List<CampaignPage> pages;
  final int nextPage;
  final List<int> reservedSequences;
  final Map<int, String> pageRequestIds;
  final String? commitRequestId;
  final String? pendingKind;
  final int pendingPage;
  final String? pendingBody;
  final String? boardChangedReason;
  final bool runChanged;
  final bool commitAcked;

  bool get boardChanged => boardChangedReason != null;
}

/// 저장된 pending canonical payload의 request_id (미확인 재전송 동등 비교용).
String? _pendingRequestId(String pendingBody) {
  try {
    final decoded = jsonDecode(pendingBody);
    if (decoded is Map) {
      final id = decoded['request_id'];
      return id is String ? id : null;
    }
    return null;
  } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
    return null;
  }
}

/// 실제 app/runtime campaign 실행 진입점 (P2-A).
///
/// coordinator 스케줄 뒤에 실제 session·서명·HTTP를 엮어 sender를 돌린다.
/// [sessionFactory]/[sign]은 제품 배선에서 V3 runtime 증명·기기 키를 넘기고,
/// 시험에서는 가짜를 주입한다. [api]를 비우면 환경 설정으로 실제 [V3Http]를
/// 만든다. reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
class CountingHttpClient extends http.BaseClient {
  CountingHttpClient(this.inner, this.onSend);

  final http.Client inner;
  final void Function() onSend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    onSend();
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

/// 제품 배선용 session 공급자: 실제 [prepareV3UploadSession]을 잇는다.
/// JWT·세션 발급·scope 바인딩 검증까지 실제 코드를 탄다.
Future<IssuedUploadSession> Function() campaignSessionFactory({
  required V3Api api,
  required Map<String, Object?> context,
  required String owner,
  required Future<Map<String, Object?>> Function() prove,
  required Future<bool> Function() current,
}) =>
    () => prepareV3UploadSession(
          api: api,
          context: context,
          owner: owner,
          prove: prove,
          current: current,
        );

/// 제품 배선용 device 서명: native provider DER 계약 그대로 전달한다.
/// ingest·manifest·commit 모두 같은 DER→P1363 변환을 쓴다 (단일 서명 계약).
Future<Uint8List> Function(Uint8List) campaignDeviceSign() =>
    const AndroidAttestationProvider().sign;

/// 실제 campaign lane 실행 진입점 (P2-B/D30: 호출자 대역 시험 대상).
///
/// coordinator 산출물(key/status/listItems)을 받아 session·서명·HTTP를 이어
/// sender로 돌린다. 앱 실행 주기→coordinator→lane 제품 배선은 M1f로
/// 분리됐으므로(D30), 이 함수는 lane 진입점까지가 범위다.
///
/// 예산 모델 (P2-D): [budget]의 남은 요청 수·deadline을 기본 HTTP 경로의
/// 실제 send 직전에 소비·검사한다(chunk 내부·401 재시도·receipt·manifest/
/// commit 공통 카운터). [api]를 직접 주입한 경로에는 send-time 게이트를
/// 걸지 않는다(시험용; 단계 게이트만 적용). 세션 발급·nonce는 호출자 영역
/// 이라 합산하지 않는다.
Future<CampaignSendResult> runCampaignLane({
  required CampaignRunKey key,
  required CampaignStatusInput status,
  required Map<String, Object?>? liveAdvertisement,
  required bool isStaging,
  required List<CampaignItem> Function() listItems,
  required DateTime now,
  required Future<IssuedUploadSession> Function() sessionFactory,
  required Future<Uint8List> Function(Uint8List) sign,
  required CommunityStore store,
  required auth.UnitSqlRunner writeRunner,
  DatabaseFactory? dbFactory,
  V3Api? api,
  http.Client? httpClient,
  Future<String?> Function()? sessionOwner,
  Future<String?> Function()? sessionLoginEpoch,
  Future<int> Function()? sequenceAllocator,
  Future<RawSnapshotLoad> Function(String)? loadRaw,
  required Future<bool> Function() current,
  Future<String?> Function({String? rejected})? token,
  String? leaseToken,
  CampaignSliceBudget? budget,
  int pageSize = 100,
  String clientVersion = '2.7.0',
}) async {
  try {
  final owned = store;
  final adapter = W4CampaignRunIdAdapter(
    store: owned,
    writeRunner: writeRunner,
    owner: key.accountId,
    sessionOwner: sessionOwner,
    sessionLoginEpoch: sessionLoginEpoch,
  );
  final campaignStore = CampaignStore(owned.db, writeRunner: writeRunner);
  await campaignStore.init();
  // P2-B: 시작 거부·지연·완료·실행권 판정을 증명/발급보다 먼저 적용한다.
  // 최종 판정은 아래 sender.send가 고정 snapshot·lease 기준으로 다시
  // 내리므로, 여기는 부수 작업(sessionFactory) 생략용 사전 판정이다.
  if (CampaignCoordinator.evaluateCampaignStatus(status) != 'allowed' ||
      status.generation != key.generation) {
    return const CampaignSendResult(
        decision: CampaignSendDecision.notReady,
        pagesSent: 0,
        committed: false);
  }
  if (!isStaging) {
    try {
      requireV3Capability(liveAdvertisement);
    } on V3Failure {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
  }
  final preRecord = await campaignStore.loadRun(key);
  if (preRecord != null) {
    if (preRecord.state == CampaignStates.complete ||
        preRecord.state == CampaignStates.superseded) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    if (preRecord.nextRetryAt != null &&
        preRecord.nextRetryAt!.isAfter(now.toUtc())) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    if (preRecord.leaseOwner != null &&
        preRecord.leaseUntil != null &&
        preRecord.leaseUntil!.isAfter(now.toUtc())) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
  }
  // 실제 와이어 전송을 센다 (401 재시도 같은 내부 재전송 포함, P2-D).
  final baseHttp = httpClient ?? http.Client();
  final laneBudget = budget ?? const CampaignSliceBudget();
  // P2-D: 남은 요청 수·deadline을 실제 HTTP send 직전에 소비/검사한다.
  // chunk 내부·401 재시도·receipt·manifest/commit 모두 같은 카운터를 쓴다.
  // 주입 V3Api 경로(api != null)에는 걸지 않는다: send-time 예산은 기본
  // HTTP 경로의 계약이며, 주입 경로는 시험용으로 단계 게이트만 적용한다.
  // D95 §4: reservation/consumption budget. Business requests AND the
  // own-snapshot/status reads reserve here; only a request that reaches the raw
  // sink consumes. The slice limits themselves are unchanged.
  final gateDeadline = now.toUtc().add(laneBudget.timeBudget);
  // D100-2: maxRequests (business) is unchanged; own-snapshot reads have their
  // own cap (default 8: a snapshot of more pages than that is NOT applied —
  // never a partial); business + control never exceed their sum, and ONE
  // deadline (timeBudget) bounds both.
  final laneSendBudget = SliceSendBudget(
    maxRequests: laneBudget.maxRequests,
    deadline: gateDeadline,
  );
  // P2-C: V3Http(JWT 발급·갱신 포함)의 current를 sender 실행 fence와 같은
  // 셀에 연결한다. 고정 snapshot 이전에는 run 상태·지연 기준으로 검사하고,
  // sender가 snapshot·epoch·실행 token을 확정하고 두 lease를 획득하면 같은
  // 규칙의 실행 fence로 갈아끼운다. 호출자 current는 필수이며, 생략 시
  // true로 열리는 fallback은 없다.
  Future<bool> laneCurrent() async {
    if (!await current()) return false;
    CampaignRunRecord? rec;
    try {
      rec = await campaignStore.loadRun(key);
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return false;
    }
    if (rec == null) return true;
    if (rec.state == CampaignStates.complete ||
        rec.state == CampaignStates.superseded) {
      return false;
    }
    if (rec.nextRetryAt != null &&
        rec.nextRetryAt!.isAfter(now.toUtc())) {
      return false;
    }
    return true;
  }
  final fence = CampaignTransportFence(laneCurrent);
  final v3api = api ??
      _defaultCampaignApi(baseHttp, () => fence.check(),
          token: token, sendBudget: laneSendBudget);
  final transport = V3HttpCampaignTransport(v3api);
  final session = await sessionFactory();
  Future<CampaignSendResult> sendWith(IssuedUploadSession session) async {
  final sessionScope = Map<String, Object?>.from(session.signingScope);
  // envelope·manifest·commit이 같은 session allocator를 공유한다 (P2-B).
  var alloc = sequenceAllocator;
  alloc ??= () => const AndroidAttestationProvider()
      .nextSequence(v3Hash(session.sessionId));
  final sender = CampaignSender(
    store: campaignStore,
    writeRunner: writeRunner,
    resolver: adapter,
    transport: transport,
    sign: (bytes) async => (await sign(Uint8List.fromList(bytes))).toList(),
    sequenceAllocator: alloc,
    accountControlPin: v3api is OwnershipRulesV3Api
        ? (v3api as OwnershipRulesV3Api).signingPin
        : null,
    notePreparation: v3api is OwnershipRulesV3Api
        ? (v3api as OwnershipRulesV3Api).notePreparation
        : null,
    envelopeSender: ({
      required List<Map<String, Object?>> inputs,
      required CampaignManifestFix fix,
      required UploadRunSnapshot snapshot,
      required Map<String, int> revisionOverrides,
      required Future<bool> Function() current,
    }) async {
      final scope = v3StateScope(
        owner: key.accountId,
        dataset: key.datasetKey,
        local: snapshot.localDatasetId,
      );
      final pinnedLease = await owned.leaseRow('upload');
      final pinnedRun = await campaignStore.loadRun(key);
      final pinnedAttempt = pinnedRun?.attemptSeq ?? 1; // null은 아래에서 거절
      if (pinnedRun == null ||
          pinnedRun.checkpoint['manifest_version'] != fix.manifestVersion) {
        // 동결된 판이 현재 open attempt의 것이 아니다(roll 뒤 늦은 호출).
        throw StateError('stale_attempt');
      }
      final sessionAuth = auth.UnitAuthSession.current;
      if (sessionAuth == null) {
        auth.AuthSqlInvocation.deny(const auth.AuthStale('unit_execution_required'));
      }
      final state = authorizedV3StateRoot(
        database: owned.db,
        ticket: sessionAuth.ticket,
        write: writeRunner,
        scope: scope,
        transactionCurrent: (tx) async {
          final ctx = await owned.activeContext(tx);
          if (ctx == null ||
              await owned.localDatasetId(tx) != snapshot.localDatasetId ||
              ctx['dataset_key'] != snapshot.datasetKey ||
              ctx['connection_id'] != snapshot.connectionId ||
              ctx['consent_grant_id'] != snapshot.consentGrantId ||
              ctx['writer_epoch'] != snapshot.writerEpoch ||
              ctx['contributor_fingerprint'] !=
                  snapshot.contributorFingerprint) {
            return false;
          }
          final lease = await owned.leaseRow('upload', tx);
          if (lease == null ||
              lease['owner'] != pinnedLease?['owner'] ||
              (lease['until'] as String).compareTo(
                    isoUtc(DateTime.now().toUtc()),
                  ) <=
                  0) {
            return false;
          }
          final run = await tx.query(
            'campaign_runs',
            where: 'run_key=?',
            whereArgs: [key.stableId],
          );
          return run.length == 1 &&
              (run.single['attempt_seq'] as num?)?.toInt() == pinnedAttempt &&
              run.single['lease_owner'] != null &&
              run.single['lease_owner'] == pinnedRun.leaseOwner &&
              (run.single['lease_until_ms'] as int? ?? 0) >
                  DateTime.now().millisecondsSinceEpoch;
        },
      );
      await state.initialize();
      await writeRunner<void>((tx, wc) => ChallengeStore.initialize(tx));
      final before = laneSendBudget.committed;
      final result = await V3Upload(
        api: v3api,
        state: state,
        journalEvidence: (input) => v3JournalEvidence(
          owned.db,
          local: snapshot.localDatasetId,
          dataset: snapshot.datasetKey,
          contributor: snapshot.contributorFingerprint as String,
          binding: {
            'connection_id': snapshot.connectionId,
            'consent_grant_id': snapshot.consentGrantId,
            'writer_epoch': snapshot.writerEpoch,
          },
          input: input,
        ),
        session: () async => session,
        sequence: (_) => alloc!(),
        sign: (bytes) => sign(Uint8List.fromList(bytes)),
        current: current,
        runId: () async => snapshot.runId,
        challenge: V3ChallengeJoin(
          owner: key.accountId,
          liveContext: (ex) => owned.activeContext(ex),
        ),
        headNamespace: campaignHeadNamespace(key.generation, pinnedAttempt),
      ).run(
        inputs: inputs,
        accountId: key.accountId,
        version: clientVersion,
        trigger: 'manual',
        datasetKey: key.datasetKey,
        binding: {
          'connection_id': snapshot.connectionId,
          'consent_grant_id': snapshot.consentGrantId,
          'writer_epoch': snapshot.writerEpoch,
        },
        // I10: no queue observations are fabricated here. V3Upload binds the
        // fixed manifest/run/scope/binding/revision target independently.
        purpose: 'campaign',
        campaignGeneration: key.generation,
        manifestVersion: fix.manifestVersion,
        revisionOverrides: revisionOverrides,
        // campaign slice는 receipt를 최초 1회만 조회한다 (P2-D):
        // 미완료 재조회가 slice 예산을 독점해 manifest로 전진하지 못하는
        // 정체를 막는다. outcome 학습은 일반 lane·due 스케줄에 맡긴다.
        pollStoredReceipts: false,
      );
      // delta만 합산한다 (P2-D: 누적값 재합산 금지).
      return {...result, 'requests': laneSendBudget.committed - before};
    },
    sessionOwner: sessionOwner,
    loadRaw: loadRaw,
    transportFence: api == null ? fence : null,
    callerCurrent: current,
    budget: laneBudget,
    pageSize: pageSize,
  );
  return await sender.send(
    key: key,
    owner: key.accountId,
    status: status,
    liveAdvertisement: liveAdvertisement,
    isStaging: isStaging,
    sessionScope: sessionScope,
    listItems: listItems,
    now: now,
    leaseToken: leaseToken,
    sessionLoginEpoch: sessionLoginEpoch,
  );
  }
  final result = await sendWith(session);
  if (result.fault?.startsWith('session_renewal:') == true && await current()) {
    fence.update(laneCurrent);
    final renewed = await sessionFactory();
    if (renewed.sessionId != session.sessionId) return await sendWith(renewed);
  }
  return result;
  } on auth.AuthStale {
    // Normalize only after every original SQL/Close and lease cleanup Future
    // settled. Never compensate with an unguarded retry or lease mutation.
    return const CampaignSendResult(decision: CampaignSendDecision.stoppedStaleScope,
        pagesSent: 0, committed: false, fault: 'stale_auth');
  }
}

/// 제품 배선용 실제 V3 HTTP 경계. JWT·30초 timeout·응답 검증은 [V3Http]가 맡고,
/// scope 안전은 sender fence가 매 전송마다 보증한다. [current]는 토큰 갱신
/// 전후에 호출되는 같은 실행 fence다 (P2-C: JWT 대기 중 scope 변경 차단).
/// 의도적 필수 인자다: 생략 시 true로 열리는 fallback을 두지 않는다 (P2-C).
V3Api _defaultCampaignApi(http.Client? httpClient,
    Future<bool> Function() current,
    {Future<String?> Function({String? rejected})? token,
    SendBudget? sendBudget}) {
  final config = CommunityAuthConfig.fromEnvironment;
  final auth = CommunityAuthService.instance;
  return V3Http(
    statusReads: StatusReadCache.shared,
    origin: config.supabaseUrl,
    publicKey: config.publishableKey,
    client: httpClient ?? http.Client(),
    token: token ??
        ({String? rejected}) async =>
            (await auth.getAccessTokenResult(rejected: rejected)).accessToken,
    current: current,
    sendBudget: sendBudget,
  );


}
