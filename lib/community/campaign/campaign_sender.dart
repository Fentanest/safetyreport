// Campaign 전송 (M1c): manifest 고정·서명·재전송 + commit.
//
// coordinator(스케줄)와 v3 runtime·HTTP를 잇는 전송기. reconcile·certificate
// 판정(M1d)과 challenge 결합(M1e)은 하지 않고, 그 경계에서 멈춘다.
//
// 전송 순서:
// 1. 시작 gate: 서버 권한·상태 훅(`evaluateCampaignStatus` == allowed) +
//    서버 광고에 campaign 계약(3)이 있을 때만. `[2]`/advertise_v3=false·
//    미활성 scope·형식 오류 광고에서는 시작하지 않는다 (staging은 D24로 통과).
// 2. run_id는 W4 adapter(`W4CampaignRunIdAdapter.resolveSnapshot`)에서만
//    받는다. ID와 그 ID를 확정한 snapshot을 함께 보존한다.
// 3. 목록판 고정: 버전·항목 수·페이지 수·전체 digest, source key ASCII 정렬
//    (`buildCampaignManifest`). 재시작해도 같은 판을 쓴다.
// 4. 페이지·commit 서명 후 전송. 같은 판의 재전송은 같은 request_id로
//    멱등하게 보낸다 (checkpoint에 보관).
// 5. 매 전송 직전 고정 snapshot을 재대조한다. snapshot 핀 뒤 live가 바뀌면
//    (회전·grant/epoch 교체) 보내지 않고 중단한다. String run ID만 받아 새
//    live scope를 기대값으로 재구성하지 않는다.
// 6. 예산(시간·요청)을 넘기면 checkpoint + next_retry 뒤 중단하고,
//    재시작하면 다음 페이지부터 이어 간다.
// 7. 완료 판정·certificate 검증은 M1d가 맡는다. 여기서 complete로 종결하지
//    않는다.
library;

import 'dart:convert';

import '../community_store.dart' show newUuidV4;
import '../v3/run_identity.dart' show UploadRunSnapshot;
import 'campaign_codec.dart';
import 'campaign_coordinator.dart' show CampaignSliceBudget, CampaignStatusInput, CampaignCoordinator;
import 'campaign_run_adapter.dart';
import 'campaign_store.dart';
import 'manifest.dart';
import 'run_key.dart';

/// Campaign HTTP 전송기 (mock 가능). 서명 전 본문을 받는다.
abstract class CampaignTransport {
  /// `POST /campaign/manifest` — manifest-ack 모양을 돌려준다.
  Future<Map<String, Object?>> postManifestPage(Map<String, Object?> body);

  /// `POST /campaign/manifest/commit` — reconcile 모양을 돌려준다 (M1d 해석).
  Future<Map<String, Object?>> postCommit(Map<String, Object?> body);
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

class CampaignSender {
  CampaignSender({
    required this.store,
    required this.resolver,
    required this.transport,
    required this.sign,
    this.budget = const CampaignSliceBudget(),
    this.pageSize = 100,
    this.leaseDuration = const Duration(minutes: 5),
    this.retryDelay = const Duration(minutes: 15),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final CampaignStore store;
  final W4CampaignRunIdAdapter resolver;
  final CampaignTransport transport;

  /// Device-key 서명: canonical signing bytes -> raw 서명 바이트.
  final Future<List<int>> Function(List<int>) sign;
  final CampaignSliceBudget budget;
  final int pageSize;
  final Duration leaseDuration;
  final Duration retryDelay;
  final DateTime Function() _clock;

  /// 한 번의 전송 실행. `listItems`는 이번 실행의 목록판 원천이다.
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
    Future<void> Function()? onSnapshotFixedForTest,
  }) async {
    // 1. 서버 권한·상태 훅 (M1b 판정 그대로).
    if (CampaignCoordinator.evaluateCampaignStatus(status) != 'allowed') {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    // 2. 광고 gate: campaign 계약(3) 활성일 때만 시작한다.
    if (!isStaging && !_advertisesCampaign(liveAdvertisement)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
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
    // 3. ID + snapshot 고정 (W4 adapter에서만).
    final snapshot = await resolver.resolveSnapshot(key);
    if (snapshot == null) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    await onSnapshotFixedForTest?.call();
    // run 행 보장 (checkpoint·lease·retry 쓰기의 대상). 멱등이다.
    await store.observeSignal(key, now: now);
    // 4. lease 선점 (같은 run 동시 실행 직렬화).
    if (!await store.acquireLease(key, owner, leaseDuration, now: now)) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.notReady,
          pagesSent: 0,
          committed: false);
    }
    try {
      return await _sendLocked(
        key: key,
        owner: owner,
        sessionScope: sessionScope,
        listItems: listItems,
        now: now,
        snapshot: snapshot,
      );
    } finally {
      await store.releaseLease(key, owner, now: _clock().toUtc());
    }
  }

  Future<CampaignSendResult> _sendLocked({
    required CampaignRunKey key,
    required String owner,
    required Map<String, Object?> sessionScope,
    required List<CampaignItem> Function() listItems,
    required DateTime now,
    required UploadRunSnapshot snapshot,
  }) async {
    // 5. 목록판 고정 (버전·수·digest, key ASCII 정렬).
    final List<CampaignItem> sorted;
    try {
      sorted = sortCampaignItemsAscii(listItems());
    } catch (e) {
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: 'board_invalid:$e');
    }
    final loaded = await _loadBoard(key, snapshot, sorted);
    if (loaded == null) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: 'checkpoint_unreadable');
    }
    if (loaded.boardChanged) {
      final reason = loaded.boardChangedReason ?? 'board_changed';
      final fault =
          reason == 'board_invalid' ? 'board_invalid' : 'board_changed:$reason';
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: 0,
          committed: false,
          fault: fault);
    }
    if (loaded.runChanged) {
      return const CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: 0,
          committed: false);
    }
    final fix = loaded.fix;
    final pages = loaded.pages;
    var nextPage = loaded.nextPage;
    var sequence = loaded.nextSequence;
    final pageRequestIds = Map<int, String>.from(loaded.pageRequestIds);
    var commitRequestId = loaded.commitRequestId;

    var sent = 0;
    var requests = 0;
    final startedAt = _clock();
    Future<bool> overBudget() async =>
        _clock().difference(startedAt) > budget.timeBudget ||
        requests >= budget.maxRequests;

    // 6. 페이지 전송 (매 전송 직전 snapshot 재대조).
    while (nextPage < fix.totalPages) {
      if (await overBudget()) {
        await _saveCheckpoint(
            key, owner, snapshot, fix, pages, nextPage, sequence,
            pageRequestIds, commitRequestId);
        await store.setNextRetry(key,
            now.toUtc().add(retryDelay), owner: owner, now: now);
        return CampaignSendResult(
            decision: CampaignSendDecision.budgetExhausted,
            pagesSent: sent,
            committed: false);
      }
      if (!await _stillCurrent(key, snapshot)) {
        return CampaignSendResult(
            decision: CampaignSendDecision.stoppedStaleScope,
            pagesSent: sent,
            committed: false);
      }
      final page = pages[nextPage];
      final requestId =
          pageRequestIds[nextPage] ??= newUuidV4();
      final body = _manifestPageBody(
        sessionScope: sessionScope,
        key: key,
        snapshot: snapshot,
        fix: fix,
        page: page,
        sequence: sequence,
        requestId: requestId,
      );
      final ack = await transport.postManifestPage(
          await _signBody(campaignManifestRoute, body));
      requests++;
      sequence++;
      final fault = _checkPageAck(ack, fix, page);
      if (fault != null) {
        return CampaignSendResult(
            decision: CampaignSendDecision.rejected,
            pagesSent: sent,
            committed: false,
            fault: fault);
      }
      sent++;
      nextPage++;
      await _saveCheckpoint(key, owner, snapshot, fix, pages, nextPage,
          sequence, pageRequestIds, commitRequestId);
    }
    // 7. commit (매 전송 직전 재대조).
    if (await overBudget()) {
      await _saveCheckpoint(key, owner, snapshot, fix, pages, nextPage,
          sequence, pageRequestIds, commitRequestId);
      await store.setNextRetry(key,
          now.toUtc().add(retryDelay), owner: owner, now: now);
      return CampaignSendResult(
          decision: CampaignSendDecision.budgetExhausted,
          pagesSent: sent,
          committed: false);
    }
    if (!await _stillCurrent(key, snapshot)) {
      return CampaignSendResult(
          decision: CampaignSendDecision.stoppedStaleScope,
          pagesSent: sent,
          committed: false);
    }
    commitRequestId ??= newUuidV4();
    final commitBody = _commitBody(
      sessionScope: sessionScope,
      key: key,
      snapshot: snapshot,
      fix: fix,
      sequence: sequence,
      requestId: commitRequestId,
    );
    final commitAck = await transport.postCommit(
        await _signBody(campaignCommitRoute, commitBody));
    requests++;
    final commitFault = _checkCommitAck(commitAck, key, snapshot, fix);
    if (commitFault != null) {
      return CampaignSendResult(
          decision: CampaignSendDecision.rejected,
          pagesSent: sent,
          committed: false,
          fault: commitFault);
    }
    await _saveCheckpoint(key, owner, snapshot, fix, pages, nextPage,
        sequence + 1, pageRequestIds, commitRequestId);
    await store.setNextRetry(key, null, owner: owner, now: now);
    return CampaignSendResult(
        decision: CampaignSendDecision.sent, pagesSent: sent, committed: true);
  }

  /// 전송 직전 재대조: 고정 snapshot과 현재 live가 같은 scope인지.
  /// 고정 뒤 바뀐 scope에서는 보내지 않는다 (새 live를 기대값으로
  /// 재구성하지 않는다).
  Future<bool> _stillCurrent(
      CampaignRunKey key, UploadRunSnapshot fixed) async {
    final fresh = await resolver.resolveSnapshot(key);
    if (fresh == null || fresh.runId != fixed.runId) return false;
    return fresh.owner == fixed.owner &&
        fresh.datasetKey == fixed.datasetKey &&
        fresh.localDatasetId == fixed.localDatasetId &&
        fresh.campaignGeneration == fixed.campaignGeneration &&
        fresh.connectionId == fixed.connectionId &&
        fresh.consentGrantId == fixed.consentGrantId &&
        fresh.writerEpoch == fixed.writerEpoch &&
        fresh.contributorFingerprint == fixed.contributorFingerprint;
  }

  // -- 보드 고정 · checkpoint ------------------------------------------

  /// 저장된 checkpoint와 이번 판을 합쳐 전송 기준을 고정한다.
  /// 첫 실행은 새 manifest_version을 발급하고, 재시작은 저장값을 재사용한다.
  /// 저장 판과 이번 판의 digest가 다르면 boardChanged, 저장 run_id와 이번
  /// snapshot run_id가 다르면 runChanged다.
  /// TODO(M1d): reconcile이 내려준 board와 합칠 때 여기서 merge한다.
  /// 지금은 listItems()가 곧 board다.
  Future<_LoadedBoard?> _loadBoard(
      CampaignRunKey key,
      UploadRunSnapshot snapshot,
      List<CampaignItem> sorted) async {
    CampaignRunRecord? record;
    try {
      record = await store.loadRun(key);
    } catch (_) {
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
    } catch (_) {
      return _LoadedBoard.invalid();
    }
    if (record == null) {
      return _LoadedBoard.fresh(fix: fix, pages: pages);
    }
    // 저장 판과 이번 판 대조 (서로 다른 판 혼용 금지).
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
    int asInt(Object? v, int fallback) =>
        v is num ? v.toInt() : fallback;
    final rawIds = cp['page_request_ids'];
    final pageRequestIds = <int, String>{
      if (rawIds is Map)
        for (final e in rawIds.entries)
          asInt(int.tryParse('${e.key}'), -1): '${e.value}',
    }..remove(-1);
    return _LoadedBoard.resume(
      fix: fix,
      pages: pages,
      nextPage: asInt(cp['next_page'], 0),
      nextSequence: asInt(cp['next_sequence'], 1),
      pageRequestIds: pageRequestIds,
      commitRequestId: cp['commit_request_id'] as String?,
    );
  }

  Future<void> _saveCheckpoint(
    CampaignRunKey key,
    String owner,
    UploadRunSnapshot snapshot,
    CampaignManifestFix fix,
    List<CampaignPage> pages,
    int nextPage,
    int nextSequence,
    Map<int, String> pageRequestIds,
    String? commitRequestId,
  ) async {
    await store.writeCheckpoint(
      key,
      {
        'manifest_version': fix.manifestVersion,
        'manifest_sha256': fix.manifestSha256,
        'total_pages': fix.totalPages,
        'total_items': fix.totalItems,
        'page_shas': fix.pageShas,
        'next_page': nextPage,
        'next_sequence': nextSequence,
        'page_request_ids':
            {for (final e in pageRequestIds.entries) '${e.key}': e.value},
        'commit_request_id': ?commitRequestId,
        'run_id': snapshot.runId,
      },
      owner: owner,
      now: _clock().toUtc(),
    );
  }

  // -- 본문 · 서명 · ACK 검증 -------------------------------------------

  Map<String, Object?> _baseBody({
    required Map<String, Object?> sessionScope,
    required CampaignRunKey key,
    required UploadRunSnapshot snapshot,
    required CampaignManifestFix fix,
    required int sequence,
    required String requestId,
  }) =>
      {
        'protocol': 3,
        'contract': 'community-ingest-v3',
        'request_id': requestId,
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
  }) =>
      {
        ..._baseBody(
          sessionScope: sessionScope,
          key: key,
          snapshot: snapshot,
          fix: fix,
          sequence: sequence,
          requestId: requestId,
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
  }) =>
      {
        ..._baseBody(
          sessionScope: sessionScope,
          key: key,
          snapshot: snapshot,
          fix: fix,
          sequence: sequence,
          requestId: requestId,
        ),
        'total_pages': fix.totalPages,
        'total_items': fix.totalItems,
        'manifest_sha256': fix.manifestSha256,
      };

  Future<Map<String, Object?>> _signBody(
      String route, Map<String, Object?> body) async {
    final sig = await sign(campaignSigningBytes(route, body));
    final encoded =
        base64Url.encode(sig).replaceAll('=', '');
    return {...body, 'signature': encoded};
  }

  /// manifest-ack 검증: 페이지 에코·digest·stored.
  /// 누락·중복·다른 판·digest 불일치는 거절한다.
  String? _checkPageAck(
      Map<String, Object?> ack, CampaignManifestFix fix, CampaignPage page) {
    if (ack['protocol'] != 3) return 'ack_protocol';
    if (ack['campaign_generation'] == null ||
        ack['manifest_version'] != fix.manifestVersion) {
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

  /// commit 응답 검증 (M1d가 reconcile 내용을 해석한다).
  /// 여기서는 echo·일치만 보고, 판정(complete 등)은 내리지 않는다.
  String? _checkCommitAck(Map<String, Object?> ack, CampaignRunKey key,
      UploadRunSnapshot snapshot, CampaignManifestFix fix) {
    if (ack['protocol'] != 3) return 'commit_protocol';
    if (ack['campaign_generation'] != key.generation) {
      return 'commit_generation_mismatch';
    }
    if (ack['manifest_version'] != fix.manifestVersion) {
      return 'commit_board_mismatch';
    }
    if (ack['run_id'] != null && ack['run_id'] != snapshot.runId) {
      return 'commit_run_mismatch';
    }
    return null;
  }

  bool _advertisesCampaign(Map<String, Object?>? live) {
    final ingest = live?['ingest'];
    final contracts = ingest is Map ? ingest['contracts'] : null;
    return contracts is List &&
        contracts.any((e) => e is int && e == 3);
  }
}

class _LoadedBoard {
  const _LoadedBoard._({
    required this.fix,
    required this.pages,
    required this.nextPage,
    required this.nextSequence,
    required this.pageRequestIds,
    required this.commitRequestId,
    required this.boardChangedReason,
    required this.runChanged,
  });

  factory _LoadedBoard.fresh({
    required CampaignManifestFix fix,
    required List<CampaignPage> pages,
  }) =>
      _LoadedBoard._(
        fix: fix,
        pages: pages,
        nextPage: 0,
        nextSequence: 1,
        pageRequestIds: const {},
        commitRequestId: null,
        boardChangedReason: null,
        runChanged: false,
      );

  factory _LoadedBoard.resume({
    required CampaignManifestFix fix,
    required List<CampaignPage> pages,
    required int nextPage,
    required int nextSequence,
    required Map<int, String> pageRequestIds,
    required String? commitRequestId,
  }) =>
      _LoadedBoard._(
        fix: fix,
        pages: pages,
        nextPage: nextPage,
        nextSequence: nextSequence,
        pageRequestIds: pageRequestIds,
        commitRequestId: commitRequestId,
        boardChangedReason: null,
        runChanged: false,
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
        nextSequence: 1,
        pageRequestIds: const {},
        commitRequestId: null,
        boardChangedReason: 'board_invalid',
        runChanged: false,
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
        nextSequence: 1,
        pageRequestIds: const {},
        commitRequestId: null,
        boardChangedReason: reason,
        runChanged: false,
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
        nextSequence: 1,
        pageRequestIds: const {},
        commitRequestId: null,
        boardChangedReason: null,
        runChanged: true,
      );

  final CampaignManifestFix fix;
  final List<CampaignPage> pages;
  final int nextPage;
  final int nextSequence;
  final Map<int, String> pageRequestIds;
  final String? commitRequestId;
  final String? boardChangedReason;
  final bool runChanged;

  bool get boardChanged => boardChangedReason != null;
}
