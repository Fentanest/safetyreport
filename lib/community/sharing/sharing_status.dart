import 'dart:async' show Zone, runZoned;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import 'dart:convert';

import '../../services/app_prefs_keys.dart';
import '../auth/auth_commit_fence.dart'
    show AuthFenceWait, AuthFreshSharingRequired;
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';

/// 서버(206)가 공유를 허용한 상태인가. 실제 판정은 UPLOAD·CONTROL 갈래가 넣는다.
///
/// - `allowed`: 서버가 유효한 동의·연결을 확인함.
/// - `denied`: 서버가 동의 없음·철회·정지를 확인함.
/// - `unknown`: 서버에 묻지 않았거나(미선택), 확인할 수 없음(오류·세션 없음).
///
/// [denied]와 [unknown]은 다르다. [denied]는 "서버가 비활성이라고 답함"이고,
/// [unknown]은 "서버 판정 불가(장애·예외·시간 초과·세션 없음)"다. 모름을 비활성으로
/// 추정하지 않는다: 정리·제거·안내는 [denied]에서만 하고, [unknown]에서는
/// 다음 확인에 맡긴다(D225). 전송 허가([SharingStatus.isSharingActive])는
/// 모름이면 닫힌다 — "지금 서버로 보내도 되는가"의 거절 문이다.
enum SharingServerDecision { allowed, denied, unknown }

final class SharingStatusUnknown extends AuthFenceWait {
  const SharingStatusUnknown() : super('sharing_status_unknown');
}

/// Shared by the assembled status and a later fresh upload-gate check.
SharingServerDecision sharingDecisionForBlockedGate(String? state) =>
    switch (state) {
      'consent_required' ||
      'revoke_pending' ||
      'suspended' ||
      'kakao_required' ||
      'kakao_reauth_required' ||
      'server_consent_required' ||
      'official_account_mismatch' ||
      'official_account_taken' ||
      'official_account_change_required' ||
      'official_account_required' ||
      'writer_conflict' ||
      'writer_superseded' ||
      'connection_superseded' ||
      'connection_suspended' ||
      'ownership_blocked' ||
      'ownership_excluded' ||
      'db_owner_mismatch' ||
      'client_account_mismatch' ||
      'update_required' => SharingServerDecision.denied,
      _ => SharingServerDecision.unknown,
    };

/// community.db meta 행 키: 로컬 관측 근거 한 덩어리(JSON).
/// 스키마 없는 키-값 행이라 마이그레이션이 필요 없다. 키 부재 = none.
/// 정본은 여기 하나다(prefs·secure storage에 같은 값을 따로 두지 않는다).
const String localCaptureOriginMetaKey = 'sharing_capture_origin_v1';

/// 로컬에 기록된 최종 동의의 근거. HTTP 없이 읽는다.
///
/// 전송 허가가 아니라 관측 출처다. 수집기는 정부 fetch 전에 이것을 고정하고,
/// 저장 직전에 원 개인 scope·로컬 철회 revision을 재검사한다.
enum LocalCaptureOriginKind {
  /// 최종 동의 없음(미선택, 버튼만 누르고 동의 전, 이미 확인한 철회).
  none,

  /// 서버가 실제 확정했던 최종 동의가 폰에 기록돼 있다.
  knownGrant,

  /// 로컬 증거를 읽지 못했다. none으로 치환하지 않는다.
  unavailable,
}

final _captureOriginUtc = RegExp(
  r'^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.[0-9]{3}(?:[0-9]{3})?)?Z$',
);

bool validCaptureOriginUtc(Object? value) {
  if (value is! String) return false;
  final match = _captureOriginUtc.firstMatch(value);
  if (match == null || match.end != value.length) return false;
  final instant = DateTime.tryParse(value);
  return instant != null && instant.toIso8601String().startsWith(match[1]!);
}

final class LocalCaptureOrigin {
  const LocalCaptureOrigin._({
    required this.kind,
    this.consentGrantId,
    this.ownerId,
    this.datasetKey,
    this.localDatasetId,
    this.dbIncarnation,
    this.contributorFingerprint,
    this.connectionId,
    this.writerEpoch,
    String? recordedAt,
    this.revocationRevision = 0,
  }) : _recordedAt = recordedAt;

  const LocalCaptureOrigin.none() : this._(kind: LocalCaptureOriginKind.none);

  const LocalCaptureOrigin.unavailable()
    : this._(kind: LocalCaptureOriginKind.unavailable);

  final LocalCaptureOriginKind kind;

  /// 서버가 확정했던 최종 동의의 원 grant.
  final String? consentGrantId;

  /// 공유 서버 계정 지문(폰 DB의 카카오 회원번호가 아님).
  final String? ownerId;

  /// 공식 계정의 데이터셋 키.
  final String? datasetKey;

  /// 로컬 community DB 식별자.
  final String? localDatasetId;

  /// 기록 시점의 community DB incarnation.
  final String? dbIncarnation;

  /// 서버가 확인한 계정 지문.
  final String? contributorFingerprint;

  /// 기록 시점의 연결(없을 수 있다). 재검사에서는 비교하지 않는다 —
  /// 연결만 갱신돼도 원 grant의 관측을 새 binding으로 덮지 않는다.
  final String? connectionId;

  /// 기록 시점의 writer epoch(없을 수 있다). 재검사에서는 비교하지 않는다.
  final int? writerEpoch;
  final String? _recordedAt;

  /// 철회를 알 때마다 증가하는 로컬 revision. 관측 시작 시점에 고정한다.
  final int revocationRevision;

  bool get isKnownGrant => kind == LocalCaptureOriginKind.knownGrant;

  Map<String, Object?> toJson() => {
    'grant_id': consentGrantId,
    'owner_id': ownerId,
    'dataset_key': datasetKey,
    'local_dataset_id': localDatasetId,
    'db_incarnation': dbIncarnation,
    'contributor_fingerprint': contributorFingerprint,
    if (connectionId != null) 'connection_id': connectionId,
    if (writerEpoch != null) 'writer_epoch': writerEpoch,
    'revocation_revision': revocationRevision,
    if (_recordedAt != null) 'recorded_at': _recordedAt,
  };

  /// 저장 행 한 덩어리를 판정한다. 읽기와 옮기기가 같이 쓰는 유일한 검증기다.
  /// - 정상 grant 행 → knownGrant.
  /// - 정상 툼스톤(grant 없음 + revision 있음, 여분 키 없음) → none.
  /// - 그 밖(파손·형식 위반) → null. 호출자는 unavailable로 둔다.
  static LocalCaptureOrigin? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<Object?, Object?>();
    final grant = m['grant_id'];
    final owner = m['owner_id'];
    final dataset = m['dataset_key'];
    final local = m['local_dataset_id'];
    final rev = m['revocation_revision'];
    if (rev is! int || rev < 0) return null;
    if (grant == null) {
      const allowedTombstoneKeys = {'revocation_revision', 'revoked_at'};
      final revokedAt = m['revoked_at'];
      if (m.keys.any((k) => !allowedTombstoneKeys.contains(k)) ||
          (revokedAt != null && !validCaptureOriginUtc(revokedAt))) {
        return null;
      }
      return const LocalCaptureOrigin.none();
    }
    const required = {
      'grant_id',
      'owner_id',
      'dataset_key',
      'local_dataset_id',
      'revocation_revision',
    };
    const optional = {
      'db_incarnation',
      'contributor_fingerprint',
      'connection_id',
      'writer_epoch',
      'recorded_at',
    };
    if (!required.every(m.containsKey) ||
        m.keys.any((k) => !required.contains(k) && !optional.contains(k))) {
      return null;
    }
    if (grant is! String ||
        grant.isEmpty ||
        owner is! String ||
        owner.isEmpty ||
        dataset is! String ||
        dataset.isEmpty ||
        local is! String ||
        local.isEmpty) {
      return null;
    }
    final db = m['db_incarnation'];
    final contributor = m['contributor_fingerprint'];
    final connection = m['connection_id'];
    final epoch = m['writer_epoch'];
    final recordedAt = m['recorded_at'];
    // 있는 선택값은 형식이 맞아야 한다. 형식 위반은 파손이다(추정하지 않음).
    if (!_optionalTextOk(db) ||
        !_optionalTextOk(contributor) ||
        !_optionalTextOk(connection) ||
        (epoch != null && epoch is! int) ||
        (recordedAt != null && !validCaptureOriginUtc(recordedAt))) {
      return null;
    }
    return LocalCaptureOrigin._(
      kind: LocalCaptureOriginKind.knownGrant,
      consentGrantId: grant,
      ownerId: owner,
      datasetKey: dataset,
      localDatasetId: local,
      dbIncarnation: db is String && db.isNotEmpty ? db : null,
      contributorFingerprint: contributor is String && contributor.isNotEmpty
          ? contributor
          : null,
      connectionId: connection is String && connection.isNotEmpty
          ? connection
          : null,
      writerEpoch: epoch is int ? epoch : null,
      revocationRevision: rev,
      recordedAt: recordedAt as String?,
    );
  }

  /// 선택 기록값: 없음·null이면 없음, 비어 있지 않은 문자열이면 둔다.
  /// 그 밖(형식 위반)은 파손이다.
  static bool _optionalTextOk(Object? value) =>
      value == null || (value is String && value.isNotEmpty);

  /// 저장 값 하나를 판정한다. null(파손)은 호출자가 unavailable로 둔다.
  static LocalCaptureOrigin parseStored(Object? rawValue) {
    if (rawValue is! String) return const LocalCaptureOrigin.unavailable();
    try {
      return tryParse(jsonDecode(rawValue)) ??
          const LocalCaptureOrigin.unavailable();
    } catch (_) {
      return const LocalCaptureOrigin.unavailable();
    }
  }
}

/// community DB meta 행에서 로컬 관측 근거를 읽는다. 네트워크 0.
/// 행 없음·정상 툼스톤 → none. JSON 파손·필드 손상·읽기 실패 → unavailable.
/// 판정은 옮기기와 같은 검증기([LocalCaptureOrigin.tryParse]) 하나만 쓴다.
Future<LocalCaptureOrigin> readLocalCaptureOriginFrom(
  DatabaseExecutor db,
) async {
  final rows = await db.query(
    'meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [localCaptureOriginMetaKey],
  );
  if (rows.isEmpty) return const LocalCaptureOrigin.none();
  return LocalCaptureOrigin.parseStored(rows.single['value']);
}

/// 공유 상태 판정 결과.
///
/// [mayQueryServer]가 false면 서버(206)에 물어서는 안 된다. 미선택 폰의
/// 206 요청·공유 worker 예약·native 제어 시작을 막는 유일한 문이다.
/// 로컬 표시만으로 업로드를 허용하지 않는다. [isSharingActive]는 서버 허용이
/// 함께 있어야 true다.
class SharingStatus {
  const SharingStatus({
    required this.mayQueryServer,
    required this.server,
    this.blockedState,
  });

  final bool mayQueryServer;
  final SharingServerDecision server;

  /// 서버 확인이 허용이 아닐 때 게이트가 알려 준 상태 이름. 판정(denied/unknown)이
  /// 버리는 "왜 막혔는가"를 공유 작업의 멈춤 사유로 옮기려고 함께 싣는다.
  /// 상태를 알려 주지 않는 확인(예: [SharingServerCheck])에서는 null이다.
  final String? blockedState;

  bool get isSharingActive =>
      mayQueryServer && server == SharingServerDecision.allowed;

  bool get awaitingServer =>
      mayQueryServer && server == SharingServerDecision.unknown;

  @override
  String toString() =>
      'SharingStatus(mayQueryServer: $mayQueryServer, server: $server)';
}

/// 서버 허용 확인. 206 status·consent·connection을 읽는 쪽(UPLOAD·CONTROL)이
/// 실제 구현을 넣는다. 네트워크·세션 오류는 [check]가
/// [SharingServerDecision.unknown]으로 바꾸어 fail-closed로 둔다.
typedef SharingServerCheck = Future<SharingServerDecision> Function();

/// [SharingServerCheck]와 같되, 허용이 아니면 게이트의 상태 이름도 돌려준다.
typedef SharingGateCheck =
    Future<({SharingServerDecision decision, String? blockedState})> Function();

/// "이 폰이 공유를 선택했고 서버가 허용한 상태인가"의 단일 판정.
///
/// 로컬에는 "연동을 선택했는가 / 전에 유효 동의가 있었는가"만 둔다. 이 표시로
/// 업로드 권한을 대신하지 않는다(설계 §4의 동의 상태 원천: 서버가 정본).
/// 미선택이면 206 요청·공유 worker 예약·native 제어 bootstrap을 시작하지
/// 않는다 — 이 서비스의 [mayQueryServer]/[check]가 그 판단의 유일한 입구다.
///
/// 세 값의 뜻(D225): `allowed` = 서버가 허용을 확인함. `denied` = 서버가
/// 비활성을 확인함(정리·제거·안내는 여기서만). `unknown` = 묻지 않았거나
/// 확인할 수 없음(다음 확인에 맡김, 비활성으로 추정하지 않음).
/// [isSharingActive]는 전송 허가 전용 bool이다 — 모름이면 닫힌다.
///

/// 기존 동의 사용자(업데이트만으로 재동의 없음)는 [priorConsentEvidence]로
/// 이미 있던 동의 증거(예: ConsentHistory)를 읽는다. 값을 전부 ok로 바꾸는
/// migration은 하지 않는다.
/// 수집 판정에 필요한 로컬 읽기만 가진 좁은 형(D235).
///
/// 공식 상세를 받기 전에 "이 관측을 어느 원 grant로 남길까"를 정하는 데만 쓴다:
/// 서버를 물어도 되는가(로컬 선택 기록), 폰에 기록된 최종 동의 근거, 저장 트랜잭션
/// 안의 재대조. 서버 판정(`check()`)·전송 허가가 없으므로 이 형으로는 전송·업로드
/// 경로(`SharingStatusService`를 받는 곳)에 넘길 수 없다.
abstract interface class LocalCaptureJudge {
  Future<bool> mayQueryServer();

  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  });

  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  });
}

/// 수집 실행이 공유 판정 없이 개인만 저장하는 이유(닫힌 형, D235·검수 P2-2).
/// 진단·작업 기록에는 [code]만 남긴다.
enum PersonalOnlyReason {
  /// 공용 저장소(community.db)를 열지 못해 이 isolate에서 판정 원천을 만들 수 없다.
  storeUnavailable('community_db_open_failed'),

  sharingStartupWaiting('sharing_startup_waiting'),
  sharingStartupUnavailable('sharing_startup_unavailable'),

  /// 전체 재동기화가 공유 사본을 새로 만들지 못했다. 이번 실행의 개인 저장은
  /// 계속하고, 공유 관측은 남기지 않는다(재시도 의도는 남는다).
  datasetRotationFailed('dataset_rotation_failed');

  const PersonalOnlyReason(this.code);
  final String code;
}

/// "이번 수집은 공유 판정 없이 개인만 저장한다"는 명시 값. 판정 인자가 비어
/// 있을 수 없게 한 자리(non-null)에 null 대신 넘긴다 — 미배선은 컴파일 오류가 되고,
/// 개인만 도는 실행은 반드시 이유를 갖는다.
///
/// 이 값의 실행은 공유 쪽을 정하지 않는다(`LocalCaptureDraft.undetermined`):
/// 개인 저장은 하고 공유 재시도 의도는 남긴다. 연동 안 함으로 추정하지 않는다.
/// 판정이 없으므로 판정 메서드를 부르면 오류다(부르는 쪽이 이 형을 먼저 가른다).
final class PersonalOnlyCapture implements LocalCaptureJudge {
  const PersonalOnlyCapture(this.reason);

  final PersonalOnlyReason reason;

  Never _noJudge() => throw StateError('personal_only_capture:${reason.code}');

  @override
  Future<bool> mayQueryServer() async => _noJudge();

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async => _noJudge();

  @override
  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  }) async => _noJudge();
}

class SharingStatusService implements LocalCaptureJudge {
  SharingStatusService({
    SharingServerCheck? serverCheck,
    SharingGateCheck? gateCheck,
    this.uploadFreshness,
    Future<bool> Function()? priorConsentEvidence,
    CommunityStore? store,
    Future<LocalCaptureOrigin> Function()? captureOriginReader,
  }) : _serverCheck = serverCheck,
       _gateCheck = gateCheck,
       _priorConsentEvidence = priorConsentEvidence,
       _store = store,
       _captureOriginReader = captureOriginReader;

  final SharingServerCheck? _serverCheck;
  final SharingGateCheck? _gateCheck;
  final Future<SharingServerDecision> Function(Duration maxAge, bool refresh)?
  uploadFreshness;

  static final _uploadLeaseZone = Object();
  static bool get insideUploadLease => Zone.current[_uploadLeaseZone] == true;

  static Future<T> withUploadLease<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_uploadLeaseZone: true});

  Future<SharingServerDecision> ensureUploadEntry() async {
    final fresh = uploadFreshness;
    if (fresh == null) return SharingServerDecision.allowed;
    if (!await mayQueryServer()) return SharingServerDecision.denied;
    return fresh(const Duration(seconds: 35), true);
  }

  Future<void> checkpointUpload() async {
    final fresh = uploadFreshness;
    if (fresh == null) return;
    if (!await mayQueryServer() ||
        await fresh(const Duration(seconds: 45), false) !=
            SharingServerDecision.allowed) {
      throw const AuthFreshSharingRequired();
    }
  }

  final Future<bool> Function()? _priorConsentEvidence;

  /// 로컬 관측 근거를 읽는 저장소. 조립(assembleSharingStatus)이 넣는다.
  final CommunityStore? _store;
  final Future<LocalCaptureOrigin> Function()? _captureOriginReader;

  /// 사용자가 지도 탭의 "자료 공유" 버튼으로 연동을 선택했는가.
  Future<bool> isSharingSelected() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(AppPrefsKeys.sharingSelected) ?? false;
  }

  /// 서버가 유효 동의를 확인한 적이 있어 기록했는가.
  Future<bool> hadValidConsent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(AppPrefsKeys.sharingHadValidConsent) ?? false;
  }

  /// 서버(206)에 물어도 되는가. 선택했거나, 전에 유효 동의가 있었을 때만 true.
  /// 로컬 증거를 읽지 못하면 예외를 그대로 낸다 — 조용히 false로 덮지 않는다.
  /// 호출자는 DB 고장 보호(다른 주인·격리·파일 손상)의 기존 경로로 다룬다.
  @override
  Future<bool> mayQueryServer() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(AppPrefsKeys.sharingSelected) == true) return true;
    if (prefs.getBool(AppPrefsKeys.sharingHadValidConsent) == true) {
      return true;
    }
    final evidence = _priorConsentEvidence;
    if (evidence == null) return false;
    return evidence();
  }

  /// 지도 탭의 공유 버튼을 눌러 연동을 선택했음을 기록한다. 해제는 없다
  /// (앱 안에 연동 끊기 버튼을 만들지 않음 — 철회는 서버가 판단한다).
  Future<void> markSharingSelected() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
  }

  /// 서버가 유효 동의를 확인했음을 기록한다. 공유 설정 흐름에서만 부른다.
  Future<void> markHadValidConsent() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingHadValidConsent, true);
  }

  /// 단일 판정. [mayQueryServer]가 false면 [_serverCheck]을 부르지 않고
  /// `(false, unknown)`을 돌려준다. 서버 확인 오류도 `unknown`으로 바꾸어
  /// fail-closed로 둔다 — 어느 경우에도 로컬 표시만으로 true가 되지 않는다.
  Future<SharingStatus> check() async {
    final mayQuery = await mayQueryServer();
    if (!mayQuery) {
      return const SharingStatus(
        mayQueryServer: false,
        server: SharingServerDecision.unknown,
      );
    }
    final serverCheck = _serverCheck;
    final gateCheck = _gateCheck;
    if (serverCheck == null && gateCheck == null) {
      return const SharingStatus(
        mayQueryServer: true,
        server: SharingServerDecision.unknown,
      );
    }
    try {
      if (gateCheck != null) {
        final gate = await gateCheck();
        return SharingStatus(
          mayQueryServer: true,
          server: gate.decision,
          blockedState: gate.blockedState,
        );
      }
      final decision = await serverCheck!();
      return SharingStatus(mayQueryServer: true, server: decision);
    } on AuthFreshSharingRequired {
      rethrow;
    } catch (error) {
      RuntimeDiagnostics.sharingStatusFailure(error, SharingStatusCheck.serverCheck);
      return const SharingStatus(
        mayQueryServer: true,
        server: SharingServerDecision.unknown,
      );
    }
  }

  /// 공유가 실제로 동작해도 되는가(선택 + 서버 허용). UPLOAD·CONTROL 갈래가
  /// worker 예약·native 제어 시작 전에 부른다.
  Future<bool> isSharingActive() async => (await check()).isSharingActive;

  /// Preserve an undecided check on paths that unwind an upload operation.
  Future<bool> isSharingActiveForUpload() async {
    final status = await check();
    if (status.awaitingServer) throw const SharingStatusUnknown();
    return status.isSharingActive;
  }

  /// 로컬에 기록된 최종 동의의 근거. HTTP·token 갱신·native bootstrap 0 —
  /// 폰 안의 영속 기록만 읽는다. 전송 허가가 아니라 수집 관측의 출처다.
  ///
  /// [mayQueryServer]로는 이 판정을 대신하지 않는다(지도 버튼만 눌러도
  /// mayQuery는 true가 된다). 전송 갈래가 정부 fetch 전에 이 값을 고정해
  /// 저장 경로에 넘긴다.
  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async {
    try {
      final reader = _captureOriginReader;
      final origin = reader != null ? await reader() : await _readFromStore();
      if (!origin.isKnownGrant) return origin;
      if ((currentOwnerId != null && currentOwnerId != origin.ownerId) ||
          (currentLocalDatasetId != null &&
              currentLocalDatasetId != origin.localDatasetId)) {
        // 상충하는 식별자: 없음으로 덮지 않고 알 수 없음으로 둔다.
        return const LocalCaptureOrigin.unavailable();
      }
      return origin;
    } catch (_) {
      return const LocalCaptureOrigin.unavailable();
    }
  }

  Future<LocalCaptureOrigin> _readFromStore() async {
    final store = _store;
    if (store == null) return const LocalCaptureOrigin.unavailable();
    return readLocalCaptureOriginFrom(store.db);
  }

  /// 저장 직전·공유 journal tx 안에서 원본과 대조한다. SQL만 쓰고(HTTP 0)
  /// 새 owner의 현재값으로 원 evidence를 바꾸지 않는다.
  ///
  /// - 원 grant가 그대로고 철회 revision·DB·owner·dataset이 같으면 원본 그대로.
  /// - grant가 바뀌었거나 철회로 revision이 바뀌었으면 `none`
  ///   (scope 없는 관측을 새 grant로 재라벨하지 않는다).
  /// - 로컬을 읽지 못하면 `unavailable`(none으로 치환하지 않는다).
  /// - 연결·epoch만 갱신됐으면 원 grant를 유지한다(새 binding으로 덮지 않는다).
  @override
  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  }) async {
    try {
      if (!original.isKnownGrant) return original;
      final db = executor ?? _store?.db;
      if (db == null) return const LocalCaptureOrigin.unavailable();
      final current = await readLocalCaptureOriginFrom(db);
      if (current.kind == LocalCaptureOriginKind.unavailable) {
        return current;
      }
      if (current.kind != LocalCaptureOriginKind.knownGrant) {
        return const LocalCaptureOrigin.none();
      }
      if (current.consentGrantId != original.consentGrantId ||
          current.revocationRevision != original.revocationRevision ||
          current.ownerId != original.ownerId ||
          current.datasetKey != original.datasetKey ||
          current.localDatasetId != original.localDatasetId ||
          current.dbIncarnation != original.dbIncarnation ||
          current.contributorFingerprint != original.contributorFingerprint) {
        return const LocalCaptureOrigin.none();
      }
      return original;
    } catch (_) {
      return const LocalCaptureOrigin.unavailable();
    }
  }

  /// 시험에서만: 이 인스턴스의 판정에 쓰는 선택 기록을 지운다.
  @visibleForTesting
  static Future<void> clearForTest() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(AppPrefsKeys.sharingSelected);
    await prefs.remove(AppPrefsKeys.sharingHadValidConsent);
  }
}
