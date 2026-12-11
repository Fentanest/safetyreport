// 공유 상태 서비스의 조립(FLOW). 전송(UPLOAD)·제어(CONTROL) 갈래는 조립된
// 서비스를 읽기만 한다.
//
// - 서버 확인(`serverCheck`): 기존 gate의 새 판정(`requireFresh`). 정본은 서버다.
// - 과거 동의 증거(`priorConsentEvidence`): 이 폰의 ConsentHistory에 남은 실제
//   과거 동의 기록(서버가 알려준 grant·G1). 값을 전부 ok로 바꾸는 migration은
//   하지 않는다.
// 로컬 표시만으로 업로드 권한이 생기지 않는다(서버 허용이 정본).
library;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, Transaction;
import 'package:shared_preferences/shared_preferences.dart';

import 'dart:convert';

import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../consent_history.dart';
import '../gate/gate_state.dart';
import '../gate/access_evidence.dart';
import '../gate/status_verification.dart';
import '../v3/normal_observation.dart' show normalContributor;
import 'first_share_confirmation.dart';
import 'sharing_status.dart';
import '../upload/share_upload_service.dart';

export '../gate/personal_access.dart';
export 'sharing_status.dart';
export '../upload/share_upload_service.dart';

/// "공유 시작/재개" 진입. 전송 갈래의 실제 작업이 들어갈 자리다.
///
/// 지도 공유 설정 화면은 최종 동의 뒤 `reason: consentGranted`로 한 번만 부른다.
/// 13명 안내의 확인 버튼은 `existingConsentRecoveryConfirmed`로 부른다.
/// 실제 구현이 붙기 전까지는 설치되지 않는다 — 제품 코드에 가짜 성공을 넣지 않는다.
typedef ShareUploadStarter =
    Future<ShareUploadProgress?> Function(
      ShareUploadScope scope, {
      required ShareUploadStartReason reason,
    });

/// 진행 값 읽기(신고 확인 N / 전송 완료 M / 전송 대기 K). 로컬 읽기만 한다.
typedef ShareProgressReader =
    Future<ShareUploadProgress?> Function(ShareUploadScope scope);

/// 전송 갈래가 실제 작업을 설치한다. 설치 전 읽으면 null(실패로 닫는다).
class SharingStarter {
  SharingStarter._();

  static ShareUploadStarter? _starter;
  static ShareProgressReader? _progressReader;

  static void install({
    ShareUploadStarter? starter,
    ShareProgressReader? progressReader,
  }) {
    if (starter != null) _starter = starter;
    if (progressReader != null) _progressReader = progressReader;
  }

  static ShareUploadStarter? get starter => _starter;
  static ShareProgressReader? get progressReader => _progressReader;

  @visibleForTesting
  static void resetForTest() {
    _starter = null;
    _progressReader = null;
  }
}

/// 공유 시작 범위를 만든다. 하나라도 없으면 null — 호출자는 공유를 시작하지 않는다.
///
/// - `ownerId`: 공유 서버의 사용자 UUID(`sessionUserId()` — 검증된 세션 값).
///   세션 지문(hash)·폰 DB의 카카오 회원번호가 아니다. UUID를 읽지 못하면
///   scope를 만들지 않는다(추정·대입 금지). 호출자는 읽기 실패를 "연동 안 함"과
///   구별해 보여야 한다.
/// - `datasetKey`: 공식 계정의 데이터셋 키.
/// - grant: 서버가 확인한 현재 유효 동의의 grant.
Future<ShareUploadScope?> buildShareUploadScope({
  required CommunityStore store,
  required String projectNamespace,
  required Future<String?> Function() sessionOwnerId,
  required String datasetKey,
  required String? Function() consentGrantId,

  /// 시험 주입용. null이면 저장소에서 읽는다(위젯 시험의 FakeAsync와 실제
  /// SQLite를 섞지 않는다).
  String? localDatasetId,
}) async {
  final ownerId = await sessionOwnerId();
  final grantId = consentGrantId();
  if (ownerId == null || ownerId.isEmpty) return null;
  if (grantId == null || grantId.isEmpty) return null;
  final local = localDatasetId ?? await store.localDatasetId();
  if (local.isEmpty) return null;
  try {
    return ShareUploadScope(
      projectNamespace: projectNamespace,
      ownerId: ownerId,
      datasetKey: datasetKey,
      localDatasetId: local,
      consentGrantId: grantId,
    );
  } on ArgumentError {
    return null;
  }
}

/// 이 폰에 남은 실제 과거 동의 기록이 있는가(서버를 물어도 되는지의 한 근거).
///
/// - 세션 지문이 있으면 그 지문으로, 없으면(로그아웃했지만 문맥이 남은 폰)
///   공유 문맥의 기여자 지문으로 이력을 찾는다(연동한 적 없는 폰은 false).
/// - 그 지문의 이력에 철회·정지가 없고, (a) 현재 DB 주인과 같은 주인으로 확인된
///   G1이 있거나 (b) 서버가 준 동의 grant가 남아 있어야 한다.
/// (b)는 "동의는 했는데 막혔던" 경우를 살린다 — 서버 재확인이 정본이므로
/// 로컬 증거만으로 공유가 시작되지 않는다.
Future<bool> sharingConsentEvidence({
  required CommunityStore? store,
  required Future<String?> Function() dbOwner,
  required Future<String?> Function() sessionFingerprint,
}) async {
  if (store == null) return false;
  // 세션 지문을 먼저 읽는다(읽기 실패 예외는 확인 못 함으로 전파).
  var fingerprint = await sessionFingerprint();
  if (fingerprint == null) {
    // 2.7.18~2.7.19의 결함으로 세션은 지워졌지만 community.db의 문맥 행에
    // 기여자 지문이 남은 폰(예: Fold)을 살린다. 그 지문이 없으면 개인 DB를
    // 읽기 전에 끝낸다.
    final context = await store.context();
    final stored = context?['contributor_fingerprint'];
    if (stored is String && stored.isNotEmpty) {
      fingerprint = stored;
    } else {
      return false;
    }
  }
  final history = await ConsentHistory(store).latest(fingerprint);
  if (history == null) return false;
  if (history['local_revoke'] == true || history['suspended'] == true) {
    return false;
  }
  final lastG1 = history['last_g1'];
  if (lastG1 is Map) {
    // DB 주인은 G1을 실제로 비교할 때만 읽는다. 개인 DB를 열지 못하는
    // 환경(문맥 지문만 남은 폰)에서도 철회·정지 판정은 개인 DB 없이 끝난다.
    // 읽기 실패는 기존처럼 그대로 전파한다(fail-closed).
    final owner = await dbOwner();
    if (owner != null && owner.isNotEmpty) {
      // 현재 DB 주인으로 확인된 G1만 근거다. 다른 주인의 G1은 타 계정 기록이
      // 새지 않도록 막는다.
      return lastG1['member'] == owner;
    }
  }
  if ((history['consent_state'] == 'active' ||
          history['consent_state'] == 'outdated') &&
      history['grant_id'] != null) {
    return true;
  }
  return false;
}

/// `SharingStatusService`를 조립한다. gate의 새 판정을 서버 확인으로 잇는다.
SharingStatusService assembleSharingStatus({
  required Future<GateState> Function() requireFreshSharing,
  Future<GateState> Function(Duration, bool)? uploadFreshness,
  CommunityStore? store,
  Future<String?> Function()? dbOwner,
  Future<String?> Function()? sessionFingerprint,
}) {
  return SharingStatusService(
    store: store,
    uploadFreshness: uploadFreshness == null
        ? null
        : (age, refresh) async {
            final state = await uploadFreshness(age, refresh);
            return state.canEnter
                ? SharingServerDecision.allowed
                : sharingDecisionForBlockedGate(state.state);
          },
    gateCheck: () async {
      final state = await requireFreshSharing();
      if (state.canEnter) {
        return (decision: SharingServerDecision.allowed, blockedState: null);
      }
      // 서버가 공유를 거부했음이 분명한 상태만 denied. 일시·확인 중은 unknown.
      return (
        decision: sharingDecisionForBlockedGate(state.state),
        blockedState: state.state,
      );
    },
    priorConsentEvidence: () => sharingConsentEvidence(
      store: store,
      dbOwner: dbOwner ?? LocalDbService.dbOwner,
      sessionFingerprint:
          sessionFingerprint ??
          () => CommunityAuthService.instance.sessionFingerprint(),
    ),
  );
}

/// 조립 입구(단일). 앱 시작·알림 진입·백그라운드 예약 작업·재시작의 모든 진입이
/// 이 함수로 `SharingScope`를 넣는다. 설치 직후 제어 장치의 공유 bind가 붙을
/// 자리다(통합 때 CONTROL 갈래가 붙인다 — 존재하지 않는 기호를 참조하지 않는다).
Future<void> installSharingScope({
  required CommunityStore? store,
  required Future<GateState> Function() requireFreshSharing,
  Future<GateState> Function(Duration, bool)? uploadFreshness,
  Future<String?> Function()? dbOwner,
  Future<String?> Function()? sessionFingerprint,
}) async {
  SharingScope.install(
    assembleSharingStatus(
      requireFreshSharing: requireFreshSharing,
      uploadFreshness: uploadFreshness,
      store: store,
      dbOwner: dbOwner,
      sessionFingerprint: sessionFingerprint,
    ),
  );
}

/// 백그라운드 예약 진입용 may-query (gate 객체 없이 로컬만 읽는다).
/// 선택·과거 동의 기록이 없으면 206 요청·진단·상태 확인을 시작하지 않는다.
/// 읽기에 실패하면 false로 덮지 않고 예외를 그대로 낸다 — 호출자는 "확인 못 함"을
/// 재시도 쪽으로 닫는다(P2-5). 조용히 연동 안 함으로 바꾸지 않는다.
Future<bool> mayQuerySharingBackground({
  Future<CommunityStore?> Function()? openStore,
}) async {
  final store = await (openStore?.call() ?? CommunityStore.open());
  if (store == null) throw StateError('공유 판정을 읽지 못했어요.');
  final service = SharingStatusService(
    priorConsentEvidence: () => sharingConsentEvidence(
      store: store,
      dbOwner: LocalDbService.dbOwner,
      sessionFingerprint: () =>
          CommunityAuthService.instance.strictSessionFingerprint(),
    ),
  );
  return service.mayQueryServer();
}

/// Headless 진입에서 설치 전에 쓰는 로컬 사전 확인용 서비스.
/// `mayQueryServer()`(로컬만)만 쓴다 — [refreshGateHeadless]·[recoveryDue]의
/// 사전 확인 자리에 넘긴다. 서버 판정(serverCheck)은 없다: `check()`는
/// unknown으로 닫히므로 전송·업로드에는 쓰지 않는다. 실제 전송용 service는
/// [installSharingScopeForBackground]가 설치한다.
SharingStatusService backgroundPrecheckSharing({
  required CommunityStore store,
}) {
  return _precheckService(store);
}

SharingStatusService _precheckService(CommunityStore store) {
  return SharingStatusService(
    store: store,
    priorConsentEvidence: () => sharingConsentEvidence(
      store: store,
      dbOwner: LocalDbService.dbOwner,
      sessionFingerprint: () =>
          CommunityAuthService.instance.strictSessionFingerprint(),
    ),
  );
}

/// 공유 판정 서비스가 설치되지 않은 isolate의 **수집 판정** 전용(D235).
///
/// 로컬 선택 기록·폰에 기록된 최종 동의 근거만 읽는다(서버 요청 0). 돌려주는 값은
/// [LocalCaptureJudge]만 구현하는 위임 객체라 `SharingStatusService`가 아니다 —
/// 전송·업로드 경로에는 형으로 넘길 수 없다. 수집 결과는 local draft(보내지 않음)이고,
/// 전송 여부는 업로드 쪽이 서버 판정으로 정한다.
LocalCaptureJudge backgroundCaptureJudge({required CommunityStore store}) =>
    _LocalOnlyCaptureJudge(_precheckService(store));

final class _LocalOnlyCaptureJudge implements LocalCaptureJudge {
  _LocalOnlyCaptureJudge(this._service);
  final SharingStatusService _service;

  @override
  Future<bool> mayQueryServer() => _service.mayQueryServer();

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) => _service.readLocalCaptureOrigin(
    currentOwnerId: currentOwnerId,
    currentLocalDatasetId: currentLocalDatasetId,
  );

  @override
  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  }) => _service.recheckLocalCaptureOrigin(original, executor: executor);
}

/// 수집(drain·동기화)에 넘길 판정: 이 isolate에 설치된 서비스가 있으면 그것, 없으면
/// [backgroundCaptureJudge]. community 저장소를 열지 못하면 판정 원천이 없으므로
/// 이유를 가진 [PersonalOnlyCapture]를 돌려준다 — 연동 여부를 추정하지 않는다(그 실행은
/// 개인만 저장하고 공유 재시도 의도를 남긴다, D235). 원래 오류는 진단에 남긴다.
Future<LocalCaptureJudge> collectionCaptureJudge({
  Future<CommunityStore?> Function()? openStore,
}) async {
  final installed = SharingScope.service;
  if (installed != null) return installed;
  final CommunityStore? store;
  try {
    store = await (openStore?.call() ?? CommunityStore.open());
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'community_db_open_failed',
      error: error,
    );
    return const PersonalOnlyCapture(PersonalOnlyReason.storeUnavailable);
  }
  if (store == null) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'community_db_open_failed',
    );
    return const PersonalOnlyCapture(PersonalOnlyReason.storeUnavailable);
  }
  return backgroundCaptureJudge(store: store);
}

/// worker isolate 진입에서 공유 service를 얻는 단일 접점. 순서를 지킨다:
/// 1. `mayQuery`(로컬만) — 미연동이면 여기서 끝난다(206 요청 0, 미설치).
/// 2. 될 때만 headless gate로 서버 판정을 받는다.
/// 3. 그 결과로 실제 service를 설치한다(앱 isolate의 `main.dart` 설치와 같은
///    조립 — 조립 방식을 두 벌 만들지 않는다. 첫 확인은 판정 때 받은 값을
///    그대로 쓰고, 그 뒤부터는 새로 묻는다).
/// 판정 실패·서버 장애는 "비활성"으로 추정하지 않고 [HeadlessSharingOutcome.failed]
/// 로 구분한다(그 예약 작업은 이번에는 하지 않되 실패 사유는 호출자가 남긴다).
/// 개인 작업(알림의 개인 수집 등)은 이것과 무관하게 돈다.
/// 호출자: 백그라운드 진입점(알림·진단·예약). 받은 service로
/// `isSharingActive` tear-off를 넘긴다(D204).
enum HeadlessSharingOutcome {
  /// 서버가 공유 허용을 확인함. service 설치됨.
  installedActive,

  /// 서버가 공유 거부(동의 없음·철회·정지)를 확인함. service 설치됨.
  installedInactive,

  /// 선택·과거 동의 없음. 묻지 않았고 설치하지 않음.
  notSelected,

  /// 판정 읽기 실패·서버 장애. 설치하지 않음. 비활성이 아님.
  failed,
}

/// 서버가 공유를 거부했다고 확정하는 상태(그 밖의 미진입은 확인 못 함 쪽이다).
const _headlessDeniedStates = {
  'consent_required',
  'revoke_pending',
  'suspended',
  'server_consent_required',
};

Future<HeadlessSharingOutcome> installSharingScopeForBackground({
  required CommunityStore store,
  required Future<GateState> Function() requireFreshSharing,
  Future<GateState> Function(Duration, bool)? uploadFreshness,
  Future<String?> Function()? dbOwner,
  Future<String?> Function()? sessionFingerprint,
}) async {
  // 1. 로컬만 본다. 여기서 막히면 서버에 묻지 않고 설치하지 않는다.
  final bool mayQuery;
  try {
    mayQuery = await SharingStatusService(
      priorConsentEvidence: () => sharingConsentEvidence(
        store: store,
        dbOwner: dbOwner ?? LocalDbService.dbOwner,
        sessionFingerprint:
            sessionFingerprint ??
            CommunityAuthService.instance.strictSessionFingerprint,
      ),
    ).mayQueryServer();
  } catch (_) {
    return HeadlessSharingOutcome.failed;
  }
  if (!mayQuery) return HeadlessSharingOutcome.notSelected;
  // 2. 서버 판정. 실패·장애는 비활성으로 추정하지 않는다.
  late final GateState verdict;
  try {
    verdict = await requireFreshSharing();
  } catch (_) {
    return HeadlessSharingOutcome.failed;
  }
  if (!verdict.canEnter && !_headlessDeniedStates.contains(verdict.state)) {
    return HeadlessSharingOutcome.failed;
  }
  // 3. 실제 service 설치. 첫 확인은 판정값을 그대로 쓴다.
  var first = true;
  await installSharingScope(
    store: store,
    requireFreshSharing: () async {
      if (first) {
        first = false;
        return verdict;
      }
      return requireFreshSharing();
    },
    uploadFreshness: uploadFreshness,
    dbOwner: dbOwner,
    sessionFingerprint: sessionFingerprint,
  );
  return verdict.canEnter
      ? HeadlessSharingOutcome.installedActive
      : HeadlessSharingOutcome.installedInactive;
}

/// 조립된 공유 상태(앱 전역). 설치 전 읽으면 실패로 닫는다(null을 성공으로 보지 않음).
class SharingScope {
  SharingScope._();

  static SharingStatusService? _service;
  static void install(SharingStatusService service) {
    _service = service;
  }

  static SharingStatusService? get service => _service;

  static void release(SharingStatusService expected) {
    if (identical(_service, expected)) _service = null;
  }

  /// The native engine owns at most one headless invocation at a time. Keep
  /// its service through work-log finish, then release it before closing DBs.
  static Future<T> duringBackgroundRun<T>(Future<T> Function() run) async {
    final previous = _service;
    try {
      return await run();
    } finally {
      _service = previous;
    }
  }

  /// 서버를 물어도 되는가(미선택 폰의 206 요청 차단문).
  static Future<bool> mayQueryServer() async =>
      (await _service?.mayQueryServer()) ?? false;

  /// 공유가 실제로 동작해도 되는가(선택 + 서버 허용).
  static Future<bool> isSharingActive() async =>
      (await _service?.check())?.isSharingActive ?? false;

  @visibleForTesting
  static void resetForTest() {
    _service = null;
  }
}

/// 저장 행의 철회 revision을 있는 그대로 읽는다. 행 없음 → 0(아직 기록 없음).
/// 툼스톤(none)도 revision은 보존한다(종류와 무관하게 단조 증가).
/// 행 파손·형식 깨짐·읽기 실패는 0으로 추정하지 않고 예외로 드러낸다.
/// jsonDecode는 FormatException을 던질 수 있어 StateError로 감싼다.
Future<int> readStoredRevocationRevision(DatabaseExecutor db) async {
  final rows = await db.query(
    'meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [localCaptureOriginMetaKey],
  );
  if (rows.isEmpty) return 0;
  final value = rows.single['value'];
  try {
    final decoded = value is String ? jsonDecode(value) : null;
    final rev = decoded is Map
        ? decoded.cast<String, Object?>()['revocation_revision']
        : null;
    if (rev is! int || rev < 0) {
      throw const FormatException('no revocation_revision');
    }
    return rev;
  } on FormatException {
    throw CaptureOriginRecordCorrupt();
  }
}

/// 저장된 관측 근거 행이 깨져 이전 철회 revision을 알 수 없다(DB 읽기 자체는 됐다).
/// 0으로 추정하지 않는다 — 호출자가 이 경우를 따로 다룬다.
class CaptureOriginRecordCorrupt extends StateError {
  CaptureOriginRecordCorrupt() : super('공유 관측 기록을 읽지 못했어요.');
}

/// 수동 전체 동기화의 dataset 회전 때 저장된 origin의 local dataset id만 새 값으로
/// 옮긴다. 호출자가 넘긴 같은 tx 안에서 실행된다(회전과 원자적으로).
/// 조건: 저장 행이 `knownGrant`이고 그 `local_dataset_id`가 `from`과 같을 때만
/// `to`로 바꾼다. grant·owner·dataset_key·지문·db_incarnation·**철회 revision은
/// 그대로** 둔다(새 grant·원문 재라벨이 아니다 — 관측의 출처를 바꾸지 않고
/// 그릇만 옮긴다).
///
/// 결과는 typed로 돌리고 예외로 tx를 깨지 않는다(읽기 실패·파손 포함):
/// - `moved`: 옮겼다.
/// - `absent`: 행 없음·철회 툼스톤(none) — 아무것도 쓰지 않는다.
/// - `mismatch`: `from` 불일치·파손·읽기 실패 — 쓰지 않고 실패로 드러낸다
///   (추정으로 옮기지 않는다).
/// 쓰기(update) 자체가 실패하면 예외가 전파된다(호출자 tx가 롤백되도록 —
/// "못 옮김"과 "못 씀"을 구별한다). tx를 실패시킬지는 호출자가 결과로 판단한다:
/// absent/mismatch여도 회전 자체는 이어갈 수 있으나, 옮기지 않은 origin은
/// 이후 `recheck`에서 새 dataset과 맞지 않아 공유 생성이 막힌다(fail-closed).
/// 새 정부 fetch보다 먼저 고정되는 순서는 호출자(전송 갈래)가 지킨다.
/// 판정은 읽기와 같은 검증기([LocalCaptureOrigin.tryParse]) 하나만 쓴다.
/// HTTP·native 호출 0.
enum CaptureDatasetMoveResult { moved, absent, mismatch }

Future<CaptureDatasetMoveResult> moveLocalCaptureDataset({
  required DatabaseExecutor db,
  required String from,
  required String to,
}) async {
  Map<String, Object?> row;
  LocalCaptureOrigin origin;
  try {
    final rows = await db.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [localCaptureOriginMetaKey],
    );
    if (rows.isEmpty) return CaptureDatasetMoveResult.absent;
    final value = rows.single['value'];
    if (value is! String) return CaptureDatasetMoveResult.mismatch;
    final decoded = jsonDecode(value);
    if (decoded is! Map) return CaptureDatasetMoveResult.mismatch;
    row = decoded.cast<String, Object?>();
    // 읽기와 같은 검증기: knownGrant일 때만 옮긴다.
    origin =
        LocalCaptureOrigin.tryParse(decoded) ??
        const LocalCaptureOrigin.unavailable();
  } catch (_) {
    // 읽기·디코드 실패는 쓰지 않고 실패로 드러낸다.
    return CaptureDatasetMoveResult.mismatch;
  }
  if (origin.kind == LocalCaptureOriginKind.unavailable) {
    return CaptureDatasetMoveResult.mismatch;
  }
  if (origin.kind != LocalCaptureOriginKind.knownGrant) {
    return CaptureDatasetMoveResult.absent;
  }
  if (origin.localDatasetId != from) {
    return CaptureDatasetMoveResult.mismatch;
  }
  row['local_dataset_id'] = to;
  await db.update(
    'meta',
    {'value': jsonEncode(row)},
    where: 'key=?',
    whereArgs: [localCaptureOriginMetaKey],
  );
  return CaptureDatasetMoveResult.moved;
}

enum CaptureOriginRecordResult { inserted, promoted, alreadyValid, refused }

/// A writer binding captured from a successful uploadVerified gate confirmation.
final class CaptureOriginConfirmation {
  CaptureOriginConfirmation({
    required this.binding,
    required this.attempt,
    required this.owner,
    required this.current,
  });

  final AccessBinding binding;
  final AccessAttempt attempt;
  final String owner;
  final Future<bool> Function() current;
}

/// Scope and revision observed before the original consent request.
final class CaptureConsentAttempt {
  const CaptureConsentAttempt._(
    this.database,
    this.local,
    this.revision,
    this.session,
  );

  final String database, local;
  final int revision;
  final ({String owner, String loginInstance}) session;

  static Future<CaptureConsentAttempt?> begin(
    CommunityStore store,
    ({String owner, String loginInstance}) session,
  ) => store.transaction((tx) async {
    final d = await store.meta('db_incarnation', tx);
    final local = await store.localDatasetId(tx);
    if (d == null ||
        d.isEmpty ||
        local.isEmpty ||
        await store.meta('revoke_pending', tx) != null) {
      return null;
    }
    return CaptureConsentAttempt._(
      d,
      local,
      await readStoredRevocationRevision(tx),
      session,
    );
  });
}

Future<CaptureOriginRecordResult> recordLocalCaptureOrigin({
  required CommunityStore store,
  required CaptureOriginConfirmation confirmation,
  required String grantId,
  bool legacyOnly = false,
  bool replaceUnboundOrigin = false,
  bool allowGrantAdvance = false,
  bool allowWriterAdvance = false,
  CaptureConsentAttempt? consent,
  FirstShareConfirmation? firstShare,
  bool Function()? flowCurrent,
}) async {
  final binding = confirmation.binding;
  final attempt = confirmation.attempt;
  final fingerprint = normalContributor(confirmation.owner);
  final connection = binding.context['connection_id'];
  final epoch = binding.context['writer_epoch'];
  final prefs = await SharedPreferences.getInstance();
  if (fingerprint != binding.owner ||
      connection is! String ||
      connection.isEmpty ||
      epoch is! int ||
      epoch <= 0 ||
      grantId.isEmpty ||
      binding.context['consent_grant_id'] != grantId ||
      binding.context['state'] != 'active' ||
      attempt.database != binding.database ||
      attempt.local != binding.local) {
    return CaptureOriginRecordResult.refused;
  }
  return store.transaction((tx) async {
    Future<bool> current() async {
      await prefs.reload();
      final proof = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      );
      final savedContext = proof?['context'];
      return (flowCurrent?.call() ?? true) &&
          (prefs.getString(accessRevisionKey) ?? '0') ==
              attempt.nativeRevision &&
          (prefs.getInt('native_config_generation') ?? 0) ==
              binding.configuration &&
          proof?['identity'] == binding.identity &&
          proof?['upload_verified'] == true &&
          savedContext is Map &&
          contextFields.every(
            (key) => savedContext[key] == binding.context[key],
          ) &&
          proof?['access_revision'] == attempt.nativeRevision &&
          await confirmation.current();
    }

    if (await hasPendingStatusVerification(tx) || !await current() ||
        (await store.meta('access_denial_revision_v1', tx) ?? '0') !=
            attempt.denial ||
        (await store.meta('work_generation', tx) ?? '0') != attempt.work ||
        await store.meta('db_incarnation', tx) != binding.database ||
        await store.localDatasetId(tx) != binding.local ||
        await store.meta('access_explicit_denial_v1', tx) != null ||
        await store.meta('revoke_pending', tx) != null) {
      return CaptureOriginRecordResult.refused;
    }
    final context = await store.context(tx);
    if (context?['state'] != 'active' ||
        !contextFields.every((k) => context?[k] == binding.context[k]) ||
        context?['dataset_key'] != binding.dataset ||
        context?['contributor_fingerprint'] != fingerprint) {
      return CaptureOriginRecordResult.refused;
    }
    if (legacyOnly) {
      final receipt = CommunityCreationReceipt.parse(
        await store.meta('creation_receipt', tx),
      );
      if (receipt == null ||
          receipt.creationOperationId == null ||
          receipt.creator != 'legacy-adoption' ||
          receipt.dbUuid != binding.database ||
          receipt.phase != 'activated' ||
          !const {
            'legacy_empty_exception',
            'legacy_never_bound_row_D244',
            'legacy_never_bound_incarnation_D246',
          }.contains(receipt.operation)) {
        return CaptureOriginRecordResult.refused;
      }
    }

    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [localCaptureOriginMetaKey],
    );
    final raw = rows.isEmpty ? null : rows.single['value'];
    if (rows.isNotEmpty && raw is! String) {
      return CaptureOriginRecordResult.refused;
    }
    Map<String, Object?>? row;
    LocalCaptureOrigin? previous;
    var revision = 0;
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw as String);
        previous = LocalCaptureOrigin.tryParse(decoded);
        if (decoded is! Map ||
            previous == null ||
            decoded['revocation_revision'] is! int ||
            (decoded['revocation_revision'] as int) < 0) {
          return CaptureOriginRecordResult.refused;
        }
        final recordedAt = decoded['recorded_at'];
        if (recordedAt != null &&
            (recordedAt is! String || DateTime.tryParse(recordedAt) == null)) {
          return CaptureOriginRecordResult.refused;
        }
        row = Map<String, Object?>.from(decoded);
        revision = row['revocation_revision'] as int;
      } on FormatException {
        return CaptureOriginRecordResult.refused;
      }
    }

    FirstShareConfirmation? approvedStart;
    var consentAttempt = consent;
    if (firstShare != null) {
      final pending = await FirstShareConfirmation.read(store, tx);
      final scope = ShareUploadScope(
        projectNamespace: binding.namespace,
        ownerId: confirmation.owner,
        datasetKey: binding.dataset,
        localDatasetId: binding.local,
        consentGrantId: grantId,
      );
      if (pending == null ||
          pending.id != firstShare.id ||
          !pending.matches(scope, binding.login, binding.database) ||
          pending.revocation != revision) {
        return CaptureOriginRecordResult.refused;
      }
      approvedStart = pending;
      if (consentAttempt == null && pending.newConsent) {
        consentAttempt = CaptureConsentAttempt._(
          binding.database,
          binding.local,
          revision,
          (owner: confirmation.owner, loginInstance: binding.login),
        );
      }
    }

    final known = previous?.isKnownGrant == true;
    if (known &&
        (previous!.ownerId != confirmation.owner ||
            previous.datasetKey != binding.dataset ||
            previous.localDatasetId != binding.local ||
            previous.contributorFingerprint != fingerprint ||
            (previous.dbIncarnation != null &&
                previous.dbIncarnation != binding.database))) {
      return CaptureOriginRecordResult.refused;
    }
    if (consentAttempt != null) {
      if (consentAttempt.database != binding.database ||
          consentAttempt.local != binding.local ||
          consentAttempt.revision != revision ||
          consentAttempt.session.owner != confirmation.owner ||
          consentAttempt.session.loginInstance != binding.login) {
        return CaptureOriginRecordResult.refused;
      }
    } else if (previous != null &&
        !(replaceUnboundOrigin && previous.kind == LocalCaptureOriginKind.none) &&
        (!known ||
            (!allowGrantAdvance && previous.consentGrantId != grantId) ||
            previous.contributorFingerprint != fingerprint)) {
      return CaptureOriginRecordResult.refused;
    } else if (allowGrantAdvance && !known) {
      return CaptureOriginRecordResult.refused;
    }
    if (allowWriterAdvance &&
        (!known ||
            previous!.dbIncarnation == null ||
            previous.consentGrantId != grantId ||
            previous.contributorFingerprint != fingerprint)) {
      // A later writer may only replace the connection of an already sealed
      // origin for the same grant. A missing, tombstoned, foreign or
      // different-grant row refuses even with the opt-in flag.
      return CaptureOriginRecordResult.refused;
    }
    // Bind only after origin replacement and revocation checks passed.
    if (approvedStart != null &&
        (!await current() ||
            !await approvedStart.bindWriter(store, tx, binding.context))) {
      return CaptureOriginRecordResult.refused;
    }
    if (known &&
        previous!.consentGrantId == grantId &&
        previous.contributorFingerprint == fingerprint) {
      if (!await current()) return CaptureOriginRecordResult.refused;
      if (previous.dbIncarnation != null) {
        final writerChanged =
            previous.connectionId != connection ||
            previous.writerEpoch != epoch;
        if (!allowWriterAdvance || !writerChanged) {
          return CaptureOriginRecordResult.alreadyValid;
        }
        // Only a strictly later writer generation may replace the same sealed
        // grant; an equal or older generation is a replay/forgery.
        if (previous.writerEpoch is! int ||
            previous.writerEpoch! >= epoch) {
          return CaptureOriginRecordResult.refused;
        }
      } else if (!replaceUnboundOrigin) {
        final count = await tx.update(
          'meta',
          {'value': jsonEncode(row!..['db_incarnation'] = binding.database)},
          where: 'key=? AND value=?',
          whereArgs: [localCaptureOriginMetaKey, raw],
        );
        return count == 1
            ? CaptureOriginRecordResult.promoted
            : CaptureOriginRecordResult.refused;
      }
      // A new, explicit sharing start establishes its own full origin. The
      // old capture's absent database identity cannot match this new origin.

    }

    if (!await current()) return CaptureOriginRecordResult.refused;
    await store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode({
        'grant_id': grantId,
        'owner_id': confirmation.owner,
        'dataset_key': binding.dataset,
        'local_dataset_id': binding.local,
        'db_incarnation': binding.database,
        'revocation_revision': revision,
        'recorded_at': isoUtc(DateTime.now()),
        'contributor_fingerprint': fingerprint,
        'connection_id': connection,
        'writer_epoch': epoch,
      }),
      tx,
    );
    return CaptureOriginRecordResult.inserted;
  });
}

/// 철회·공유 중단을 알았을 때: grant를 지우고 revision을 1 올린다(툼스톤).
/// 이후 읽기는 none이지만 revision은 보존된다. 관측 시작 시점에 고정했던 값과
/// 달라지면 그 관측의 공유 journal 생성을 막는다.
/// 읽기 실패는 예외로 드러낸다(0으로 추정하지 않음).
///
/// 저장 행이 깨져 이전 revision을 모르면(P2-17) 철회를 멈추지 않는다: 0으로 추정하지
/// 않고, 지금까지 쓴 어떤 revision보다도 큰 값(현재 시각 ms — 지금까지의 값은 0부터
/// 1씩 오른 작은 수이거나 앞선 이 경우의 더 이른 시각이다)으로 툼스톤을 남긴다.
/// 고정된 관측은 revision이 달라지면 공유 발급이 막히므로, 철회가 확실히 반영된다.
/// DB 읽기·쓰기 자체의 실패는 그대로 낸다.
Future<void> bumpSharingRevocation({
  required CommunityStore store,
  DateTime Function()? now,
}) async {
  final at = (now ?? DateTime.now)().toUtc();
  await store.transaction((tx) async {
    int next;
    try {
      next = await readStoredRevocationRevision(tx) + 1;
    } on CaptureOriginRecordCorrupt {
      next = at.millisecondsSinceEpoch;
    }
    await writeSharingRevocationIn(store, tx, next, at);
  });
}

Future<void> writeSharingRevocationIn(
  CommunityStore store, Transaction tx, int next, DateTime at,
) => store.setMeta(
  localCaptureOriginMetaKey,
  jsonEncode({'revocation_revision': next, 'revoked_at': at.toUtc().toIso8601String()}),
  tx,
);
