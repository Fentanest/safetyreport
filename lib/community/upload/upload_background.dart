import '../auth/shared_scope_assessment.dart' show SharingWorkAdmission;
import '../auth/auth_commit_fence.dart' show AuthCommitFence, AuthFenceWait, AuthPhase, ExternalAuthSession;
import '../sharing/sharing_status.dart';
import '../gate/status_read_cache.dart';
import '../gate/access_evidence.dart';
import '../gate/status_verification.dart';
import '../reconfirmation/cloud_writer_recovery.dart';
import '../notify/user_action_notifier.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../../services/app_storage_scope.dart';
import '../cloud_availability.dart';
import '../consent_history.dart';
import '../soft_reset.dart';
import '../client_notice.dart';
import '../client_server_consent.dart';
import '../../services/local_db_service.dart';
import '../lease_liveness.dart';
// 백그라운드 isolate 용 업로드 조립 (background_login_check.dart 에서 호출).
//
// 포그라운드 T5 gate(위젯 바인딩·화면 상태)에 의존하지 않는다. 일반 업로드는 범위가 같은 실제 정상 확인의 24시간 증거를 검사하고,
// 상태 확인은 [refreshGateHeadless] 로 중앙 상태를 제한적으로 다시 확인한다(설정·보안 저장소 세션·토큰 갱신·status 1회).
// 연결 등록·rebind·takeover 같은 쓰기는 하지 않는다 — 그런 조치가 필요하면 앱이 열릴 때 포그라운드 게이트가 한다.
import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/app_mode.dart';
import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_config.dart';
import '../../services/community_server_link_service.dart';
import '../../services/community_auth_service.dart';
import '../ingest_status.dart';
import '../update_requirement.dart';
import '../upload_pause.dart';
import '../ownership/upload_gate.dart';
import '../community_store.dart';
import '../gate/community_account_client.dart';
import '../client_server_policy.dart';
import '../gate/gate_policy.dart';
import '../gate/gate_state.dart';
import 'community_schedule.dart';
import 'community_uploader.dart';

Future<CommunityStore?> openCommunityStoreForBackground() async {
  try {
    return await CommunityStore.open();
  } catch (_) {
    return null;
  }
}

/// Worker entry, before sharing selection or status checks. Authentication
/// opens the store separately because replay itself may need auth setup.
Future<CommunityStore?> openCommunityStoreAtBackgroundStartup({
  Future<CommunityStore?> Function()? openStore,
}) async {
  final store = await (openStore ?? openCommunityStoreForBackground)();
  if (store != null) {
    await CommunityReset.resumeCleanupAtStartup(() async => store);
  }
  return store;
}

class _BackgroundTokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) =>
      CommunityAuthService.instance.getAccessTokenResult(rejected: rejected);
}

Future<UploadRunResult> uploadFromBackground(
  CommunityStore store,
  String trigger, {
  SharingStatusService? sharing,
  Future<UploadRunResult> Function(Future<UploadRunResult> Function())?
  runSegment,
}) async {
  if (sharing == null) throw StateError('공유 상태를 확인하지 못했어요.');
  final config = CommunityAuthConfig.fromEnvironment;
  var version = '';
  try {
    version = (await PackageInfo.fromPlatform()).version;
  } catch (_) {}
  final gate = CacheGateCheck(store: store, background: true);
  final uploader = CommunityUploader(
    sharing: sharing,
    gate: gate,
    tokens: _BackgroundTokens(),
    appMode: () async => AppMode.standalone,
    supabaseUrl: config.supabaseUrl,
    publishableKey: config.publishableKey,
    clientVersion: version,
    openStore: () async => store,
  );
  try {
    return await uploader.drainFreshUpload(trigger, runSegment: runSegment);
  } finally {
    await gate.flush(); // 403 무효화 기록을 끝낸 뒤 작업을 마친다(다음 작업·앱이 오래된 ok 캐시를 믿지 않게)
  }
}

/// 재시도 시각이 된 대기 행(또는 cooldown 끝)이 있는가 — 주기 작업의 복구 실행 판단.
Future<bool> recoveryDue(
  CommunityStore store, {
  DateTime? now,
  SharingStatusService? sharing,
}) async {
  if (sharing == null) throw StateError('공유 상태를 확인하지 못했어요.');
  if (!await sharing.mayQueryServer()) return false;
  final config = CommunityAuthConfig.fromEnvironment;
  final uploader = CommunityUploader(
    sharing: sharing,
    gate: CacheGateCheck(store: store, background: true),
    tokens: _BackgroundTokens(),
    appMode: () async => AppMode.standalone,
    supabaseUrl: config.supabaseUrl,
    publishableKey: config.publishableKey,
    clientVersion: '',
    openStore: () async => store,
  );
  final due = await uploader.nextDueAt();
  return due != null && !due.isAfter((now ?? DateTime.now()).toUtc());
}

/// 헤드리스 게이트 재확인 결과.
enum HeadlessGate {
  /// 캐시를 갱신했다 — 업로드해도 된다.
  ok,

  /// 네트워크·5xx·잠금 대기 등 일시 장애 — 상태를 바꾸지 않고 끝낸다(다음 기회).
  transient,

  /// 명시적 거절(로그인 필요·동의 없음·정지) — 캐시에 기록하고 context 를 끈다. 업로드하지 않는다.
  blocked,

  /// 연결 등록·rebind 등 포그라운드 조치가 필요하다 — 범위는 보존하고 캐시 재허용을 막는다.
  needsForeground,
}

class HeadlessObservation {
  const HeadlessObservation(
    this.result,
    this.reason,
    this.actualHttp,
    this.httpStatus,
  );
  final HeadlessGate result;
  final String reason;
  final bool actualHttp;
  final int? httpStatus;
}

/// A live `upload` lease row: when it ends and where its owner lives.
/// Only the closed [UploadLeaseScope] leaves this object; the owner text does
/// not.
class ActiveUploadLease {
  const ActiveUploadLease({required this.until, required this.scope});

  final DateTime until;
  final UploadLeaseScope scope;
}

/// Classify a lease owner's `p1:<pid>:<start>:<uuid>` form against this
/// process. Any unreadable marker (`x`) stays [UploadLeaseScope.unknown]
/// because "not mine" cannot be proven from it.
UploadLeaseScope classifyUploadLeaseScope(
  String owner, {
  LeaseLiveness? liveness,
}) {
  final parts = owner.split(':');
  if (parts.length != 4 || parts[0] != 'p1') {
    return UploadLeaseScope.unknown;
  }
  final ownerPid = int.tryParse(parts[1]);
  final ownerStart = parts[2];
  if (ownerPid == null || ownerPid <= 0 || ownerStart.isEmpty) {
    return UploadLeaseScope.unknown;
  }
  final live = liveness ?? LeaseLiveness.system;
  final ownStart = live.ownStart;
  if (ownerStart == 'x' || ownStart == 'x') {
    return UploadLeaseScope.unknown;
  }
  if (ownerPid == live.ownPid && ownerStart == ownStart) {
    return UploadLeaseScope.sameProcess;
  }
  return UploadLeaseScope.otherProcess;
}

/// The live `upload` lease row, if any. A proven-dead owner or an expired
/// `until` reads as null, exactly like [activeUploadLeaseUntil].
Future<ActiveUploadLease?> activeUploadLeaseInfo(
  CommunityStore store,
  DateTime now, {
  DatabaseExecutor? executor,
  LeaseLiveness? liveness,
}) async {
  final lease = await store.leaseRow('upload', executor);
  if (lease == null) return null;
  final owner = lease['owner'] as String;
  if (store.isLeaseOwnerDead(owner)) return null;
  final until = DateTime.tryParse(lease['until'] as String);
  if (until == null || !until.isAfter(now)) return null;
  return ActiveUploadLease(
    until: until,
    scope: classifyUploadLeaseScope(owner, liveness: liveness),
  );
}

Future<DateTime?> activeUploadLeaseUntil(
  CommunityStore store,
  DateTime now, {
  DatabaseExecutor? executor,
}) async =>
    (await activeUploadLeaseInfo(store, now, executor: executor))?.until;

final class HeadlessUploadBusy extends AuthFenceWait {
  const HeadlessUploadBusy(
    this.until, {
    this.scope = UploadLeaseScope.unknown,
  }) : super('busy_other_run');
  final DateTime until;
  final UploadLeaseScope scope;
}

/// 게이트 캐시가 오래됐을 때 백그라운드에서 중앙 상태를 한 번 다시 확인한다.
/// ok 는 포그라운드 게이트와 같은 판정([evaluateGate])을 따른다.
/// Standalone은 활성 writer·현재 세션·community.db context도 일치해야 한다.
/// Client는 폰의 세션·동의를 확인하며, PC의 수집 게이트는 PC가 따로 검사한다.
Future<HeadlessGate> refreshGateHeadless(
  CommunityStore store, {
  SharingStatusService? sharing,
  CommunityAuthConfig? config,
  CommunityTokenSource? tokens,
  CommunityAccountClient? client,
  FlutterSecureStorage? secureStorage,
  SharedPreferences? prefs,
  DateTime Function()? now,
  bool clientMode = false,
  bool avoidActiveUpload = false,
  Future<CommunityGateLinkResult> Function()? serverGate,
  String? expectedOwner,
  Future<void> Function()? validateScope,
  Future<void> Function(String cache)? persistVerifiedCache,
  Future<String?> Function()? sessionMember,
  Future<AccessBinding?> Function()? readBinding,
  Future<void> Function(String identity)? persistIdentity,
  void Function(HeadlessObservation observation)? observe,
}) async {
  if (sharing == null) throw StateError('공유 상태를 확인하지 못했어요.');
  if (!await sharing.mayQueryServer()) return HeadlessGate.blocked;
  final cfg = config ?? CommunityAuthConfig.fromEnvironment;
  final clock = now ?? DateTime.now;
  Future<void> requireUploadIdle([DatabaseExecutor? tx]) async {
    if (!avoidActiveUpload) return;
    final lease = await activeUploadLeaseInfo(store, clock(), executor: tx);
    if (lease != null) {
      throw HeadlessUploadBusy(lease.until, scope: lease.scope);
    }
  }
  await requireUploadIdle();
  final p = prefs ?? await SharedPreferences.getInstance();
  final admission = await SharingWorkAdmission.read(store);
  final recoverable = admission == null &&
      !clientMode &&
      await mayRecoverRetainedCloudWriter(store);
  final cloud = CloudAvailability.shared;
  if (tokens == null &&
      (admission != null || recoverable) &&
      cfg.isConfigured &&
      (cloud == null ||
          !identical(cloud.store, store) ||
          projectNamespace(cloud.url) != projectNamespace(cfg.supabaseUrl))) {
    CloudAvailability.shared = CloudAvailability(
      store, cfg.supabaseUrl, now: clock,
    );
  }
  final evidence = AccessEvidence(store, p);
  var accessAttempt = await evidence.begin();
  Future<AccessAttempt?> markStatusUnknown({bool probeWait = false}) =>
      evidence.markStatusUnknown(
        accessAttempt,
        probeWait: probeWait,
        verifySql: avoidActiveUpload ? requireUploadIdle : null,
      );
  var actualHttp = false;
  int? httpStatus;
  String? failureReason;
  Future<HeadlessGate> finish(HeadlessGate result) async {
    if (!clientMode && result == HeadlessGate.transient) {
      await validateScope?.call();
      await markStatusUnknown(probeWait: failureReason == 'server_wait');
    }
    final reason =
        (result == HeadlessGate.transient ? failureReason : null) ??
        switch (result) {
          HeadlessGate.ok => 'normal',
          HeadlessGate.transient => 'retry',
          HeadlessGate.blocked => 'blocked',
          HeadlessGate.needsForeground => 'needs_foreground',
        };
    observe?.call(HeadlessObservation(result, reason, actualHttp, httpStatus));
    RuntimeDiagnostics.backgroundCheck(
      reason,
      actualHttp: actualHttp,
      httpStatus: httpStatus,
    );
    return result;
  }

  if (admission == null) {
    RuntimeDiagnostics.backgroundCheck('status_admission_wait', actualHttp: false);
    if (recoverable) {
      final auth = CommunityAuthService.instance;
      final revision = auth.accountIdentityRevision;
      final recovered = await recoverRetainedCloudWriter(
        store, auth: auth,
        live: () => revision == auth.accountIdentityRevision,
      );
      if (recovered?.status != null) {
        actualHttp = true;
        httpStatus = 200;
        RuntimeDiagnostics.backgroundCheck('status_published');
        return finish(HeadlessGate.ok);
      }
      if (recovered?.retry == true) return finish(HeadlessGate.transient);
    }
    final reason = await evidence.rejection();
    return finish(reason != null && unconfirmedAccessDenial(reason)
        ? HeadlessGate.needsForeground
        : HeadlessGate.blocked);
  }

  Future<HeadlessGate> foreground({bool bindingChanged = false}) async {
    if (bindingChanged) {
      await evidence.reject('needs_foreground', currentSql: (tx) async {
        await requireUploadIdle(tx);
        return admission.current(tx);
      });
    } else {
      await markStatusUnknown();
    }
    return finish(HeadlessGate.needsForeground);
  }

  final ownership = await OwnershipUploadGate.forStore(
    store,
    current: () async {
      await validateScope?.call();
      return true;
    },
  );
  final workGeneration = await store.meta('work_generation') ?? '0';
  final localDataset = await store.localDatasetId();
  Future<void> guardTx(DatabaseExecutor tx) async {
    await requireUploadIdle(tx);
    if (!await admission.current(tx) ||
        !statusVerificationMatches(
          accessAttempt.statusGeneration, await store.meta(statusVerificationKey, tx),
        ) ||
        (await store.meta('access_denial_revision_v1', tx) ?? '0') !=
            accessAttempt.denial ||
        (await store.meta('work_generation', tx) ?? '0') != workGeneration ||
        await store.meta('revoke_pending', tx) != null ||
        await store.meta('local_dataset_id', tx) != localDataset) {
      throw StateError('headless_scope_changed');
    }
  }

  Future<void> guard() async {
    await validateScope?.call();
    await guardTx(store.db);
  }

  Future<HeadlessGate> staleStatus() async {
    await validateScope?.call();
    await markStatusUnknown();
    return finish(HeadlessGate.blocked);
  }

  if (await CommunityReset.pending(store) != null) {
    return finish(HeadlessGate.blocked);
  }
  Future<void> verified(String value) async {
    await guard();
    await store.transaction((tx) async {
      await guardTx(tx);
      if (persistVerifiedCache != null) {
        await persistVerifiedCache(value);
      } else {
        await p.setString('community_gate_cache_v1', value);
      }
    });
  }

  Future<HeadlessGate> block(
    String state, {
    bool record = true,
    String? owner,
  }) async {
    await guard();
    final result = await _block(
      store,
      p,
      state,
      clock(),
      record: record,
      admission: admission,
      expectedWorkGeneration: workGeneration,
      owner: owner,
    );
    return finish(result);
  }

  if (!cfg.isConfigured) return foreground();
  if (await CloudAvailability.shared?.coolingDown() ?? false) {
    failureReason = 'server_wait';
    RuntimeDiagnostics.backgroundCheck('status_cooldown', actualHttp: false);
    return finish(HeadlessGate.transient);
  }
  final CommunityTokenResult token;
  try {
    token = await (tokens ?? _BackgroundTokens()).getAccessTokenResult();
  } catch (_) {
    return finish(HeadlessGate.transient);
  }
  switch (token.status) {
    case CommunityTokenStatus.ok:
      break;
    case CommunityTokenStatus.temporarilyUnavailable:
      return finish(HeadlessGate.transient);
    case CommunityTokenStatus.notConfigured:
      return foreground();
    case CommunityTokenStatus.notConnected:
      if (tokens == null) {
        try {
          if (await CommunityAuthService.instance.externalAuthSession() != null) {
            return await finish(HeadlessGate.transient);
          }
          final db = accessAttempt.database;
          if (db != null &&
              (await AuthCommitFence(store: store, dbUuid: db).readAuthority())
                  ?.phase == AuthPhase.transitioning) {
            return await finish(HeadlessGate.transient);
          }
        } on AuthFenceWait {
          return finish(HeadlessGate.transient);
        }
      }
      await guard();
      return block('kakao_required');
    case CommunityTokenStatus.reauthRequired:
      await guard();
      return block('kakao_reauth_required');
  }
  final writerStorage = secureStorage ??
      const FlutterSecureStorage(
        aOptions: appSecureStorageOptions,
        iOptions: appIosSecureStorageOptions,
      );
  const connectionStorageKey = 'community_connection_v1';
  final String? storedRaw;
  Map<String, Object?>? stored;
  try {
    storedRaw = await writerStorage.read(key: connectionStorageKey);
    final decoded = storedRaw == null || storedRaw.isEmpty
        ? null
        : jsonDecode(storedRaw);
    stored = decoded is Map ? decoded.cast<String, Object?>() : null;
  } catch (_) {
    return finish(HeadlessGate.transient);
  }
  final accounts =
      client ??
      CommunityAccountClient(
        statusReads: StatusReadCache.shared,
        supabaseUrl: cfg.supabaseUrl,
        publishableKey: cfg.publishableKey,
      );
  final connectionId = stored?['connection_id'];
  final liveConnectionProof = !clientMode &&
      connectionId is String && connectionId.isNotEmpty;
  final statusAuth = CommunityAuthService.instance;
  final statusAuthRevision = statusAuth.accountIdentityRevision;
  final ExternalAuthSession? statusSession;
  try {
    statusSession = tokens == null ? await statusAuth.externalAuthSession() : null;
  } on AuthFenceWait {
    return finish(HeadlessGate.transient);
  }
  Future<bool> requestRevisionCurrent() async =>
      await writerStorage.read(key: connectionStorageKey) == storedRaw &&
      (tokens != null ||
          (identical(CommunityAuthService.instance, statusAuth) &&
              statusAuth.accountIdentityRevision == statusAuthRevision));
  Future<bool> requestCurrent() async {
    if (!await requestRevisionCurrent()) return false;
    if (tokens != null) return true;
    if (!identical(CommunityAuthService.instance, statusAuth)) return false;
    try {
      final stored = await statusAuth.externalAuthSession();
      return statusAuth.accountIdentityRevision == statusAuthRevision &&
          statusSession != null &&
          statusSession.usable &&
          stored?.usable == true &&
          stored?.ownerId == statusSession.ownerId &&
          stored?.loginInstance == statusSession.loginInstance;
    } on AuthFenceWait {
      return false;
    }
  }

  await requireUploadIdle();
  late DateTime statusReceivedAt;
  final CommunityAccountStatus status;
  try {
    status = await accounts.status(
      accessToken: token.accessToken!,
      connectionId: stored?['connection_id'] as String?,
      onSubmitted: () => actualHttp = true,
      now: clock,
      onReceived: (at) => statusReceivedAt = at,
      liveConnectionProof: liveConnectionProof,
    );
    httpStatus = actualHttp ? 200 : null;
  } on CommunityAccountError catch (e) {
    httpStatus = actualHttp ? e.httpStatus : null;
    failureReason = e.code == 'cloud_cooldown'
        ? 'server_wait'
        : (e.httpStatus != null
              ? 'http_error'
              : (e.code.contains('timeout') ? 'timeout' : 'net'));
    if (e.serviceUnavailable) {
      if (e.code != 'cloud_cooldown' &&
          !(await CloudAvailability.shared?.coolingDown() ?? false)) {
        await CloudAvailability.shared?.failed(
          retryAfterSeconds: e.retryAfterSeconds,
          statusCode: e.httpStatus,
        );
      }
      return finish(HeadlessGate.transient);
    }
    if (e.isAuth) {
      if (!await requestCurrent()) return finish(HeadlessGate.blocked);
      await guard();
      return block('kakao_reauth_required');
    }
    if (e.httpStatus == 403) {
      if (!await requestCurrent()) return finish(HeadlessGate.blocked);
      await guard();
      return block(e.code == 'contributor_suspended' ? 'suspended' : e.code);
    }
    return finish(HeadlessGate.transient);
  } catch (_) {
    return finish(HeadlessGate.transient);
  }
  if (!await admission.current(store.db)) return finish(HeadlessGate.blocked);
  if (!await requestCurrent()) return staleStatus();
  await guard();
  final next = evaluateGate(
    config: 'ok',
    session: 'valid',
    status: status.toGateInput(),
    ageSeconds: 0,
  );
  final account = status.fingerprint;
  if (account == null) return foreground();
  if (expectedOwner != null && account != expectedOwner) {
    return block('db_owner_mismatch');
  }
  await store.transaction((tx) async {
    await guardTx(tx);
    await saveIngestStatus(store, status.raw, tx);
  });
  await guard();
  await ClientNotice.save(store, status.raw['client_notice']);
  // 정상 status: 업로드 일시 중지(5절)와 필수 버전 판정(6절)을 반영한다(키가 없으면 저장값 유지).
  try {
    await ownership?.acceptStatus(
      status.raw,
      () => accounts.ownershipSnapshot(accessToken: token.accessToken!),
    );
  } on FormatException {
    /* Upload transport waits separately; local/auth gates are unchanged. */
  }
  await UploadPause.applyStatus(store, status.raw, now: clock());
  await UpdateRequirement.applyStatus(status.raw, prefs: p, now: clock());
  if ((await UpdateRequirement.load(p)).locked) return block('update_required');
  if (ClientNotice.current.value?['level'] == 'required') {
    return block('client_upgrade_required');
  }
  final previous = await ConsentHistory(store).latest(account);
  final member = sessionMember != null
      ? await sessionMember()
      : (tokens == null
            ? await CommunityAuthService.instance.sessionKakaoId()
            : null);
  final last = previous?['last_g1'];
  final had = last is Map && member != null && last['member'] == member;
  // Same decision table as the foreground gate: suspension first, and a reset only
  // for a G1 this device saw (a reset consumes that evidence, so a later revoked/none
  // answer is a plain consent request).
  if (gatePolicy(gateVector(status.raw, had)) == 'soft_reset') {
    // Same as the foreground gate: a login newer than the one that confirmed G1 is kept
    // (the unlink webhook already ended the old session), so the next screen is consent (G4).
    var keepSession = false;
    if (!clientMode && tokens == null) {
      final g1Session = last is Map ? last['session'] : null;
      final nowSession = await CommunityAuthService.instance
          .sessionConnectedAt();
      keepSession =
          g1Session is String && nowSession != null && g1Session != nowSession;
      await headlessSoftReset(
        store,
        account,
        status.consentGrantId,
        keepSession: keepSession,
      );
    }
    return _block(
      store,
      p,
      clientMode
          ? 'server_consent_required'
          : (keepSession ? 'consent_required' : 'kakao_required'),
      clock(),
      record: false,
      owner: clientMode ? account : null,
    );
  }
  await guard();
  await ConsentHistory(store).event(
    account,
    next.state,
    'background-status',
    admission: admission,
    status: status.raw,
    grant: status.consentGrantId,
  );
  if (!next.canEnter) {
    await guard();
    return block(next.state, record: false);
  }
  if (await ConsentHistory(
    store,
  ).uploadBlocked(account, status.consentGrantId)) {
    await guard();
    return block('consent_required');
  }
  if (clientMode) {
    // Only an explicit PC refusal blocks. An unreachable PC keeps the previous behaviour.
    if (await ClientServerConsent.verify(p, fetch: serverGate) ==
        ServerConsentVerdict.refused) {
      return block('server_consent_required', owner: account);
    }
    // Client is a reader: never require/register a Standalone writer or personal DB.
    // The phone's own session/consent is still checked; the PC gates its crawl separately.
    if (status.hasOfficialAccount && !status.officialAccountValid) {
      return foreground();
    }
    if (tokens == null &&
        await CommunityAuthService.instance.sessionFingerprint() != account) {
      return foreground();
    }
    await guard();
    await verified(
      jsonEncode({
        'state': 'ok',
        'last_success_at': clock().millisecondsSinceEpoch,
        'owner': account,
        'verified_at': clock().millisecondsSinceEpoch,
      }),
    );
    return finish(HeadlessGate.ok);
  }
  final conn = status.connection;
  if (conn?['status'] == 'superseded') return block('writer_superseded');
  if (conn?['status'] == 'suspended') return block('connection_suspended');
  final ctx = await store.context();
  // Production validates current login and PERSONAL DB owner before restoring
  // an inactive writer. Injectable token sources are isolated test fixtures.
  if (tokens == null) {
    final auth = CommunityAuthService.instance;
    final String? member;
    final String? fingerprint;
    try {
      member = await auth.strictSessionKakaoId();
      fingerprint = await auth.strictSessionFingerprint();
    } on AuthFenceWait {
      return finish(HeadlessGate.transient);
    }
    if (fingerprint != account ||
        member == null ||
        await LocalDbService.dbOwner() != member) {
      await guard();
      return block('db_owner_mismatch');
    }
  }
  if (ctx == null ||
      stored?['dataset_key'] != ctx['dataset_key'] ||
      stored?['writer_epoch'] != ctx['writer_epoch'] ||
      !status.confirmsActiveWriter(
        connectionId: ctx['connection_id'],
        dataset: ctx['dataset_key'],
        writerEpoch: ctx['writer_epoch'],
        ownerFingerprint: ctx['contributor_fingerprint'],
        consentGrant: ctx['consent_grant_id'],
        policyVersion: ctx['policy_version'],
        policyHash: ctx['consent_text_sha256'],
      )) {
    final bindingChanged = ctx != null && conn != null &&
        (status.consentGrantId != null && status.consentGrantId != ctx['consent_grant_id'] ||
            status.consentPolicyVersion != null && status.consentPolicyVersion != ctx['policy_version'] ||
            status.grantConsentTextSha256 != null &&
                status.grantConsentTextSha256 != ctx['consent_text_sha256'] ||
            status.officialDatasetKey != null && status.officialDatasetKey != ctx['dataset_key'] ||
            conn['writer_epoch'] is int && conn['writer_epoch'] != ctx['writer_epoch'] ||
            conn['bound_to_current_session'] == false);
    return foreground(bindingChanged: bindingChanged);
  }
  final restoreCloudContext = ctx['state'] == 'inactive' &&
      ctx['inactive_reason'] == 'cloud_unavailable';
  Future<AccessBinding?> currentBinding() =>
      readBinding?.call() ??
      AccessBinding.current(
        store,
        p,
        namespace: projectNamespace(cfg.supabaseUrl),
      );

  final recoveryBinding = restoreCloudContext ? await currentBinding() : null;
  if (restoreCloudContext && (recoveryBinding == null ||
      contextFields.any((key) => recoveryBinding.context[key] != ctx[key]))) {
    return foreground();
  }
  await guard();
  if (!restoreCloudContext) {
    await store.transaction((tx) async {
      await guardTx(tx);
      final rows = await tx.query('context', where: 'id=1');
      if (rows.isEmpty ||
          contextFields.any((key) => rows.first[key] != ctx[key])) {
        throw StateError('headless_context_changed');
      }
      await store.setContext({
        for (final key in contextFields) key: ctx[key],
        'consent_grant_id': status.consentGrantId,
        'policy_version': status.consentPolicyVersion,
        'consent_text_sha256': status.grantConsentTextSha256,
      }, executor: tx);
    });
  }
  if (member != null) {
    // Same dataset value as the foreground gate: derived from the LOCAL official id,
    // never the server's binding (and never null over a known value).
    final localId = (p.getString(AppPrefsKeys.standaloneUsername) ?? '').trim();
    await ConsentHistory(store).markG1(
      account,
      member,
      localId.isNotEmpty
          ? datasetKeyForOfficialId(localId)
          : ctx['dataset_key'] as String?,
      expectedWorkGeneration: workGeneration,
      admission: admission,
      expectedAccessRevision: accessAttempt.denial,
      expectedNativeRevision: accessAttempt.nativeRevision,
      successfulAt: clock(),
      session: tokens == null
          ? await CommunityAuthService.instance.sessionConnectedAt()
          : null,
    );
  }
  await guard();
  if (!restoreCloudContext) {
    await ConsentHistory(store).clearCapture(admission: admission);
  }
  // Sharing validation does not create another collection job. Consent and
  // update entry points use the one D206 service; the existing pump resumes
  // its durable jobs. Re-entering that service here would also recurse through
  // its isSharingActive/serverCheck while this very check is still running.
  await guard();
  final binding = recoveryBinding ?? await currentBinding();
  if (restoreCloudContext) {
    // Keep sending closed if the prefs proof is written but SQL rolls back.
    final held = await markStatusUnknown();
    if (held == null) return finish(HeadlessGate.blocked);
    accessAttempt = held;
  }
  if (binding != null) {
    if (!await requestCurrent() ||
        (tokens == null &&
            (binding.sessionOwnerId != statusSession?.ownerId ||
                binding.login != statusSession?.loginInstance))) {
      return finish(HeadlessGate.blocked);
    }
    final confirmed = await evidence.confirm(
      binding,
      accessAttempt,
      statusReceivedAt,
      current: () async {
        await validateScope?.call();
        return requestRevisionCurrent();
      },
      verifySql: guardTx,
      restoreCloudContext: restoreCloudContext,
      expectedMaintenanceIdentity:
          restoreCloudContext ? accessAttempt.identityAtStart : null,
      publishIdentity: persistIdentity,
      publishCache: persistVerifiedCache,
      liveStatus: liveConnectionProof,
      adoptLegacyQueue: await evidence.canAdoptLegacyQueue(
        binding,
        previous,
        clock(),
      ),
      uploadVerified: status.confirmsActiveWriter(
        connectionId: binding.context['connection_id'],
        dataset: binding.dataset,
        writerEpoch: binding.context['writer_epoch'],
        ownerFingerprint: binding.owner,
        consentGrant: binding.context['consent_grant_id'],
        policyVersion: binding.context['policy_version'],
        policyHash: binding.context['consent_text_sha256'],
      ),
    );
    if (!confirmed) {
      RuntimeDiagnostics.backgroundCheck('status_stale');
      return finish(HeadlessGate.blocked);
    }
    if (liveConnectionProof) RuntimeDiagnostics.backgroundCheck('status_published');
  }
  // AccessEvidence.confirm already published the success cache and replaced
  // the matching pending generation atomically with this status decision.
  if (binding == null) {
    if (await hasPendingStatusVerification(store.db)) {
      return finish(HeadlessGate.needsForeground);
    }
    await verified(jsonEncode({
      'state': 'ok',
      'last_success_at': clock().millisecondsSinceEpoch,
      'owner': status.fingerprint,
      'verified_at': clock().millisecondsSinceEpoch,
    }));
  }
  return finish(HeadlessGate.ok);
}

/// 헤드리스 소프트 리셋: 포그라운드 softReset 과 같게 원격 철회 이력(remote-reset, localRevoke)을 남긴 뒤 리셋을 마친다.
/// 이력이 있어야 같은 계정으로 다시 로그인했을 때 G1 로 또 리셋되지 않고 동의 화면(G4)으로 간다.
Future<void> headlessSoftReset(
  CommunityStore store,
  String account,
  String? grant, {
  CommunityAuthService? auth,
  bool keepSession = false,
}) async {
  await ConsentHistory(store).event(
    account,
    'consent_required',
    'remote-reset',
    grant: grant,
    localRevoke: true,
  );
  await CommunityReset.complete(store, auth: auth, keepSession: keepSession);
}

Future<HeadlessGate> _block(
  CommunityStore store,
  SharedPreferences prefs,
  String state,
  DateTime at, {
  bool record = true,
  SharingWorkAdmission? admission,
  String? expectedWorkGeneration,
  String? owner,
}) async {
  Future<void> check(DatabaseExecutor tx) async {
    if (expectedWorkGeneration != null &&
        (await store.meta('work_generation', tx) ?? '0') !=
            expectedWorkGeneration) {
      throw StateError('headless_scope_changed');
    }
  }

  await check(store.db);
  final denial = explicitAccessDenial(state) ? state : 'needs_foreground';
  await AccessEvidence(store, prefs).reject(
    denial,
    currentSql: admission?.current,
    expectedWorkGeneration: expectedWorkGeneration,
  );
  if (state == 'writer_superseded' &&
      await store.meta('access_explicit_denial_v1') == denial) {
    await UserActionNotifier.setWriterSuperseded(true);
  }
  final denied = await SharingWorkAdmission.read(store, foreground: true);
  if (denied == null || await store.meta('access_explicit_denial_v1') != denial) {
    return HeadlessGate.blocked;
  }
  final ctx = await store.context();
  final account = ctx?['contributor_fingerprint'] as String?;
  if (record && account != null) {
    await ConsentHistory(store).event(
      account,
      state,
      'background-denial',
      admission: denied,
      grant: ctx?['consent_grant_id'] as String?,
    );
  }
  if (state == 'consent_required' &&
      account != null &&
      ctx?['dataset_key'] is String) {
    await ConsentHistory(
      store,
    ).pauseCapture(account, ctx!['dataset_key'] as String, consentDenied: true);
  } else {
    await ConsentHistory(store).clearCapture();
  }
  await store.transaction((tx) async {
    await check(tx);
    if (!await denied.current(tx)) return;
    await prefs.setString(
      'community_gate_cache_v1',
      // A Client lock keeps the owner so the notification worker can resume once the PC allows it.
      jsonEncode({
        'state': state,
        'owner':
            owner ??
            AccessEvidence.decode(
              prefs.getString(processingIdentityKey),
            )?['owner'],
        'last_success_at': AccessEvidence.decode(
          prefs.getString(processingIdentityKey),
        )?['last_success_at'],
        'verified_at': at.millisecondsSinceEpoch,
      }),
    );
    await store.deactivateContext('gate:$state', executor: tx);
  });
  return HeadlessGate.blocked;
}
