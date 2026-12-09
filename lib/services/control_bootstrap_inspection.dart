// CONTROL Dart 전달용 읽기 전용 부트스트랩 관찰 (계약 optlink-3).
//
// 제어 장치가 처음 뜰 때 "이 폰의 공유 저장소가 방금 처음 만들어진 것(신규)인지,
// 전부터 있던 설치인데 제어 기록만 사라진 것인지"를 구별할 수 있게, OWNER가
// 가진 기존 원본에서 읽을 수 있는 것만 묶어 돌려준다.
//
// 규칙:
// - 쓰기 0. CommunityStore 싱글톤을 열지 않고 파일을 읽기 전용으로 직접 연다.
//   없는 파일은 만들지 않는다. lease·close 의미를 바꾸지 않는다. HTTP 0.
// - `fresh=true` 같은 판정 bool, 새 복제 원장, 기본값 0을 만들지 않는다.
// - 읽지 못한 것은 unreadable로만 보고한다. 없음(absent)으로 떨어뜨리지 않는다.
//   catch가 null을 만들어 absent로 바꾸지 않는다. 각 항목은 독립적으로
//   present(값) / absent(읽기 성공·행 없음) / unreadable(읽기 오류·형식 위반·
//   타입 손상) 중 하나다.
// - 세션 키는 auth와 같은 저장 옵션(공유 상수)으로 읽는다. namespace·옵션이
//   다르면 있는 값을 없음으로 읽는다.
// - "신규 증명"은 기존 기록에 없다. 이 API는 관찰값만 주고, 신규 추정은
//   제어 장치가 Unknown으로 둔다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'app_prefs_keys.dart';
import 'app_storage_scope.dart';
import '../community/community_store.dart';
import '../community/campaign/control/control_recovery_types.dart';
import '../community/campaign/control/legacy_producer_inventory.dart';
import '../community/sharing/first_share_confirmation.dart' show firstShareConfirmationKey;
import '../community/creation_scope_record.dart';
import '../community/installation_identity_port.dart';
import 'community_auth_service.dart';
import 'file_storage.dart';
import 'local_db_service.dart';
import 'sqlite_connection.dart';
import 'transfer_intake.dart';

/// 한 항목의 읽기 결과. 값(value)은 있을 때만 채운다.
///
/// present / absent / unreadable에 더해 malformed가 있다: 읽기는 성공했으나
/// 내용이 형식에 맞지 않아 증거로 쓸 수 없을 때다. malformed도 거절 상태지
/// 없음이 아니다(추정으로 없음으로 내리지 않는다).
enum BootstrapItemState { present, absent, unreadable, malformed }

final class BootstrapItem {
  const BootstrapItem(this.state, [this.value]);
  final BootstrapItemState state;
  final Object? value;

  Map<String, Object?> get values => {
    'state': state.name,
    if (value != null) 'value': value,
  };
  @override
  String toString() => 'BootstrapItem(${state.name})';
}

const _absent = BootstrapItem(BootstrapItemState.absent);
const _unreadable = BootstrapItem(BootstrapItemState.unreadable);
const _malformed = BootstrapItem(BootstrapItemState.malformed);
const _present = BootstrapItem(BootstrapItemState.present);

BootstrapItem _withWriterEvidence(
  BootstrapItem original,
  BootstrapItem candidate,
) => candidate.state == BootstrapItemState.absent
    ? original
    : _combineEvidence({'existing': original, 'writer_history': candidate});

// 계약 4.3 inventory.unclassified용 알려진 집합. 출처는 주석의 파일:줄이다.
// 여기에 없는 community 표·meta 키·secure community_* 키는 reject(malformed).
// 다른 갈래가 새 표·키를 만들면 이 집합도 함께 갱신해야 한다.

/// community.db에 코드가 만드는 표 전부.
/// _schema+번호 단계+마이그레이션 임시명(community_store.dart),
/// backfill 표(backfill_store.dart), CONTROL 표(auth_*),
/// legacy_outbox_*(v3/legacy_outbox.dart),
/// v3_client_state·v3_source_queue·v3_source_cursor(v3/persistence.dart,
/// v3/source_queue.dart), campaign retired 표(campaign/campaign_store.dart,
/// campaign/reconcile_rec_store.dart).
///
/// intake 판독(`community/campaign/control/legacy_adoption_intake.dart`)이
/// 같은 집합을 쓴다 — 계약 `intake-source-coverage.json` inventory.unclassified의
/// 정본은 여기 하나다. 이 별칭은 읽기 전용이다.
const knownCommunityTablesForIntake = _knownCommunityTables;
const _knownCommunityTables = {
  'meta',
  'context',
  'source_journal',
  'outbox',
  'report_latest',
  'report_latest_staging',
  'detail_status',
  'server_completed',
  'upload_runs',
  'upload_runs_v2',
  'upload_runs_v5',
  'schedule_runs',
  'rebuild_jobs',
  'rebuild_items',
  'leases',
  'upload_control',
  'raw_backfill_items',
  'raw_backfill_supplements',
  'raw_body_blobs',
  'auth_authority',
  'auth_transition_preparation',
  'legacy_outbox_disposition',
  'legacy_outbox_handoff',
  'legacy_outbox_history',
  'legacy_outbox_resolution',
  'legacy_outbox_scan',
  'legacy_outbox_deferred_scan',
  'legacy_outbox_handoff_items',
  'v3_client_state',
  'v3_source_queue',
  'v3_source_cursor',
  'campaign_runs',
  'campaign_attempts',
  'campaign_attempt_items',
  'campaign_attempt_source',
  'campaign_reconcile_rec',
  legacyChallengeTable,
};

/// community.db meta에 코드·계약이 적는 키(정확히 일치).
///
/// intake 판독이 같은 집합을 쓴다(정본은 여기 하나).
const knownCommunityMetaKeysForIntake = _knownCommunityMetaKeys;
const _knownCommunityMetaKeys = {
  'schema_version',
  'local_dataset_id',
  'next_revision',
  'dataset_history',
  'db_incarnation',
  'revoke_pending',
  'access_denial_revision_v1',
  'access_explicit_denial_v1',
  'work_generation',
  'source_generation',
  'official_account_change_shared_scope_v1',
  'official_account_change_reconfirmation_v1',
  firstShareConfirmationKey,
  'creation_receipt',
  'control_creation_v1',
  'legacy_db_instance',
  'client_notice',
  'client_upgrade_required',
  'client_notice_shown',
  'ingest_status',
  'manifest_scope',
  'writer_reconnect_pending_v1',
  'offline_capture',
  'raw_contract_scope',
  'raw_backfill',
  'raw_backfill_retry',
  'raw_login_manual',
  'raw_login_pauses',
};

/// community.db meta 키 접두사(계약 meta.capture_processing 행 + 홑키들).
///
/// intake 판독이 같은 집합을 쓴다(정본은 여기 하나).
const knownCommunityMetaPrefixesForIntake = _knownCommunityMetaPrefixes;
const _knownCommunityMetaPrefixes = [
  'consent_catchup:',
  'ccm:',
  'v3_status:',
  'fine_estimate_resend_',
  'rebuild_',
  'raw_receipt:',
  'deletion_pending:',
  'progress_report.',
  'pc_import_current:',
  'reset_sql_committed_v1:',
  'reupload_source:',
];

/// secure community_* 키(Dart/OWNER 쪽, 정확한 키).
///
/// intake 판독이 같은 집합을 쓴다(정본은 여기 하나).
const knownSecureKeysForIntake = _knownSecureKeys;

/// secure community_* 키 접두사.
///
/// intake 판독이 같은 집합을 쓴다(정본은 여기 하나).
const knownSecurePrefixesForIntake = _knownSecurePrefixes;
const _knownSecureKeys = {
  'community_session_v1',
  'community_pending_login_v1',
  'community_consumed_callback_v1',
  'community_connection_v1',
  'community_v3_attestation_pending',
  'community_v3_upload_session',
};

/// secure community_* 키 접두사.
const _knownSecurePrefixes = [
  'community_consent_history_v1:',
  'community_v3_session_wait_',
  'community_v3_session_rejected_',
];

/// leases 표의 역할 분류(계약 4.3 sql.shared_leases).
/// personal_*는 개인 동작이라 공유 흔적이 아니다(같은 추론을 rebuild에도
/// 적용한다 — 개인 다시 불러오기). consent·upload·campaign은 공유 쪽이다.
/// 목록에 없는 이름은 unknown → malformed.
bool _isPersonalLease(String name) =>
    name == 'personal_sync' || name == 'rebuild';
bool _isSharedLease(String name) =>
    name == 'consent-catchup' ||
    name.startsWith('consent-history:') ||
    name == 'upload' ||
    name.startsWith('campaign:');

/// 여러 하위 판독을 하나로 합친다: malformed > unreadable > present > absent.
/// 값은 항목별 상태만 담는다.
BootstrapItem _combineEvidence(Map<String, BootstrapItem> parts) {
  final states = <String, String>{};
  var sawMalformed = false;
  var sawUnreadable = false;
  var sawPresent = false;
  for (final entry in parts.entries) {
    states[entry.key] = entry.value.state.name;
    if (entry.value.state == BootstrapItemState.malformed) {
      sawMalformed = true;
    } else if (entry.value.state == BootstrapItemState.unreadable) {
      sawUnreadable = true;
    } else if (entry.value.state == BootstrapItemState.present) {
      sawPresent = true;
    }
  }
  if (sawMalformed) {
    return BootstrapItem(BootstrapItemState.malformed, states);
  }
  if (sawUnreadable) return _unreadable;
  if (sawPresent) return BootstrapItem(BootstrapItemState.present, states);
  return _absent;
}

/// 계약 4.3 meta.access 6키 묶음 판정. 키별 positive/neutral은 계약 그대로다.
/// - access_explicit_denial_v1·revoke_pending·sharing_capture_origin_v1:
///   없음 absent, nonempty positive.
/// - access_denial_revision_v1·work_generation·source_generation:
///   없음·'0' neutral, 0보다 큰 정수 positive.
/// - 빈 문자열·비문자열·숫자가 아닌 세대 값은 malformed.
/// 합산은 malformed > unreadable > present > absent 순이다.
Future<BootstrapItem> _readMetaAccess(DatabaseExecutor db) async {
  Future<BootstrapItem> one(
    String key, {
    required bool Function(String value) positive,
    required bool Function(String value) neutral,
  }) async {
    try {
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [key],
      );
      if (rows.isEmpty) return _absent;
      final raw = rows.single['value'];
      if (raw is! String || raw.isEmpty) return _malformed;
      if (neutral(raw)) return _absent;
      return positive(raw) ? _present : _malformed;
    } catch (_) {
      return _unreadable;
    }
  }

  bool advancedGeneration(String raw) => _advancedGeneration(raw);

  bool isZero(String raw) => raw == '0';

  final states = <String, String>{};
  var sawMalformed = false;
  var sawUnreadable = false;
  var sawPresent = false;
  void note(String key, BootstrapItem item) {
    states[key] = item.state.name;
    if (item.state == BootstrapItemState.malformed) {
      sawMalformed = true;
    } else if (item.state == BootstrapItemState.unreadable) {
      sawUnreadable = true;
    } else if (item.state == BootstrapItemState.present) {
      sawPresent = true;
    }
  }

  note(
    'access_explicit_denial_v1',
    await one(
      'access_explicit_denial_v1',
      positive: (_) => true,
      neutral: (_) => false,
    ),
  );
  note(
    'access_denial_revision_v1',
    await one(
      'access_denial_revision_v1',
      positive: advancedGeneration,
      neutral: isZero,
    ),
  );
  note(
    'revoke_pending',
    await one('revoke_pending', positive: (_) => true, neutral: (_) => false),
  );
  for (final key in ['work_generation', 'source_generation']) {
    note(
      key,
      await one(key, positive: advancedGeneration, neutral: isZero),
    );
  }
  note(
    'sharing_capture_origin_v1',
    await one(
      'sharing_capture_origin_v1',
      positive: (_) => true,
      neutral: (_) => false,
    ),
  );
  // 숫자가 아닌 세대 값은 positive도 neutral도 아니어서 위 one()에서
  // malformed가 된다.
  if (sawMalformed) return BootstrapItem(BootstrapItemState.malformed, states);
  if (sawUnreadable) return _unreadable;
  if (sawPresent) return BootstrapItem(BootstrapItemState.present, states);
  return _absent;
}

bool _advancedGeneration(String raw) {
  final n = int.tryParse(raw);
  return n != null && n > 0;
}

/// community 쪽 dataset 교환 묶음(meta.dataset_history·next_revision).
/// 초기값(dataset_history=[]·next_revision=1)은 neutral(absent)이다.
/// 계약 4.3 meta.dataset_exchange. 부트스트랩 관찰과 중립 판정기가 함께 쓴다.
Future<BootstrapItem> _readCommunityDatasetExchange(DatabaseExecutor db) async {
  Future<BootstrapItem> one(
    String key, {
    required bool Function(String value) positive,
    required bool Function(String value) neutral,
  }) async {
    try {
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [key],
      );
      if (rows.isEmpty) return _absent;
      final raw = rows.single['value'];
      if (raw is! String || raw.isEmpty) return _malformed;
      if (neutral(raw)) return _absent;
      return positive(raw) ? _present : _malformed;
    } catch (_) {
      return _unreadable;
    }
  }

  final history = await one(
    'dataset_history',
    positive: (raw) {
      try {
        final decoded = jsonDecode(raw);
        return decoded is List && decoded.isNotEmpty;
      } catch (_) {
        return false;
      }
    },
    neutral: (raw) => raw == '[]',
  );
  final nextRevision = await one(
    'next_revision',
    positive: _advancedGeneration,
    neutral: (raw) => raw == '1',
  );
  return _combineEvidence({
    'dataset_history': history,
    'next_revision': nextRevision,
  });
}

/// `leases` 표 묶음. recognized 공유 lease가 있으면 present, 개인 lease만
/// 있으면 absent, 빈 표면 absent, 모르는 이름은 malformed, 조회 실패는
/// unreadable이다 (계약 4.3 sql.shared_leases).
/// 부트스트랩 관찰과 중립 판정기가 함께 쓴다.
BootstrapItem _classifySharedLeases(List<Map<String, Object?>> rows) {
  if (rows.isEmpty) return _absent;
  var shared = 0;
  var personal = 0;
  var unknown = false;
  for (final r in rows) {
    final name = r['name'];
    if (name is! String) {
      unknown = true;
      continue;
    }
    if (name == 'auth_refresh') {
      // The snapshot above validates owner and expiry together.
      continue;
    }
    if (_isSharedLease(name)) {
      shared++;
    } else if (_isPersonalLease(name)) {
      personal++;
    } else {
      unknown = true;
    }
  }
  if (unknown) return _malformed;
  if (shared > 0) {
    return BootstrapItem(BootstrapItemState.present, {
      'shared': shared,
      'personal': personal,
    });
  }
  return _absent;
}

Future<BootstrapItem> _readSharedLeases(DatabaseExecutor db) async {
  try {
    final rows = await db.query('leases', columns: ['name']);
    return _classifySharedLeases(rows);
  } catch (_) {
    return _unreadable;
  }
}

/// 읽기 전용 관찰 묶음. 판정이 아니라 관찰값이다.
final class OwnerBootstrapInspection {
  OwnerBootstrapInspection({
    required this.communityFileExists,
    required this.dbIncarnation,
    required this.authority,
    required this.preparationCount,
    required this.revokePending,
    required this.denialRevision,
    required this.localDatasetId,
    required this.context,
    required this.sharedChangeRecord,
    required this.creationReceipt,
    required this.activationTrace,
    required this.currentGenerationTrace,
    required this.secureConsentHistory,
    required this.secureSession,
    required this.securePendingLogin,
    required this.secureConsumedCallback,
    required this.secureConnection,
    required this.secureSessionWait,
    required this.secureSessionRejected,
    required this.prefsSharedAccess,
    required this.metaAccess,
    required this.fileExchange,
    required this.sharedLeases,
    required this.datasetExchange,
    required this.inventoryUnclassified,
    required this.personalDb,
    required this.personalOwner,
    required this.personalPending,
    required this.personalRestart,
    required this.personalPhase,
    required this.configurationRevision,
    required this.prefsV10Migrated,
    required this.prefsV11Initialized,
    required this.sessionKey,
    required this.closeFailed,
    required this.sourceStamp,
    this.producerInventory = unreadableLegacyProducerInventory,
  });

  /// 커뮤니티 파일 자체의 존재 여부. false면 커뮤니티 항목은 전부 unreadable이다.
  final bool communityFileExists;
  final LegacyProducerInventory producerInventory;

  /// `meta.db_incarnation` 원값. 행 없음이 absent, 읽기 오류·비문자열·빈 값은
  /// unreadable이다(손상과 부재를 섞지 않는다).
  final BootstrapItem dbIncarnation;

  /// `auth_authority` 1행. 값은 phase·generation·owner/login 유무만 담는다.
  /// 표 없음·행 없음이 absent, 조회 오류·형식 위반은 unreadable이다.
  final BootstrapItem authority;

  /// `auth_transition_preparation` 행 수(0도 present). 표 없음은 absent.
  final BootstrapItem preparationCount;

  /// `meta.revoke_pending` 원값(없으면 absent).
  final BootstrapItem revokePending;

  /// `meta.access_denial_revision_v1` 원값(없으면 absent).
  final BootstrapItem denialRevision;

  /// `meta.local_dataset_id` 원값. 없으면 absent.
  final BootstrapItem localDatasetId;

  /// `context` 1행. 값은 state만 담는다. 표·행 없음은 absent.
  final BootstrapItem context;

  /// 공유 변경 기록(`official_account_change_shared_scope_v1`). 값은
  /// change_id·target_digest·remote_disposition만 담는다. 행 없음이 absent,
  /// 빈 값·형식 위반은 malformed다 (계약 4.3 meta.shared_change).
  final BootstrapItem sharedChangeRecord;

  /// 최초 생성 기록(`meta.creation_receipt`).
  /// 계약 4.7: `control_creation_v1`은 writer 없는 오기 locator라, 같은 이름의
  /// 실제 행이 나오면 unknown alias로 거절한다(지원 receipt로 읽지 않음).
  /// 값은 creator·operation·created_at과 읽힌 키 이름만 담는다.
  /// 둘 다 없으면 absent, 무효한 기록이 하나라도 있으면 malformed,
  /// 조회 실패는 unreadable이다 (계약 4.3 owner.creation + 4.7).
  final BootstrapItem creationReceipt;

  /// 원 creator/publication inventory의 보수적 중복 집계
  /// (계약 4.7: owner.activation + owner.current_generation).
  /// `meta.creation_receipt` raw + 원 creator/publication inventory
  /// (`<target>.publish-journal`, `.publish-journal.tmp`, 원 record의
  /// stage/target)를 한 번의 불변 snapshot으로 읽는다. 독립
  /// activation/generation 저장소가 아니다.
  /// 지원 원 흔적이 하나라도 있으면 present, 필수 판독이 전부 성공하고
  /// 실제 부재일 때만 absent, 읽기 실패는 unreadable, 미지원 version/alias·
  /// 고립 tmp·binding 불일치·지원 없음은 malformed다.
  /// 값은 항목별 상태와 receipt 값만 담는다(원문 없음).
  /// `native_config_generation`은 기존 configurationRevision 관찰 그대로 두며
  /// receipt/native generation 연결을 만들지 않는다.
  /// raw 검사 중 loader/migrate/resume/cleanup을 호출하지 않는다
  /// (community_store open을 부르면 중단 게시가 재개되므로 금지).
  final BootstrapItem activationTrace;
  final BootstrapItem currentGenerationTrace;

  /// 공유 접근 증거 묶음(secure storage 원 raw read, loader 미사용).
  /// `community_consent_history_v1:*` 전 계정: 유효 슬롯 1개라도 있으면
  /// present(값은 개수만), 무효 슬롯이 하나라도 있으면 malformed, 키가
  /// 하나도 없으면 absent다 (계약 4.3 secure.consent_history).
  final BootstrapItem secureConsentHistory;

  /// secure 단일 키(`community_session_v1`·`community_pending_login_v1`·
  /// `community_consumed_callback_v1`·`community_connection_v1`). 키 없음만
  /// absent, 빈 값·형식 위반은 malformed다. 값의 내용은 돌려주지 않는다.
  final BootstrapItem secureSession;
  final BootstrapItem securePendingLogin;
  final BootstrapItem secureConsumedCallback;
  final BootstrapItem secureConnection;

  /// secure `community_v3_session_wait_*`·`community_v3_session_rejected_*`
  /// (raw SINGLE {scope,value} 슬롯, 전 namespace). 유효 슬롯 1개라도 있으면
  /// present, 무효 슬롯이 하나라도 있으면 malformed, 키가 없으면 absent다.
  /// loader·recoverReadErrors·discard를 쓰지 않는다(원 raw read만).
  final BootstrapItem secureSessionWait;
  final BootstrapItem secureSessionRejected;

  /// 공유 접근 증거 묶음(SharedPreferences 원 read, 6키).
  /// 키별 positive/neutral 판정은 계약 4.3 prefs.shared_access 그대로다.
  /// 무효한 값이 하나라도 있으면 malformed, positive가 하나라도 있으면
  /// present, 전부 neutral·absent면 absent다. 값은 키별 상태만 담는다.
  final BootstrapItem prefsSharedAccess;

  /// 공유 접근·거부·세대 묶음(community meta 6키).
  /// 키별 positive/neutral 판정은 계약 4.3 meta.access 그대로다.
  /// 무효한 값이 하나라도 있으면 malformed, positive가 하나라도 있으면
  /// present, 전부 neutral·absent면 absent다. 값은 키별 상태만 담는다.
  final BootstrapItem metaAccess;

  /// 파일 교환 흔적(개인 DB 형제 `.exchange.*` + 계정 변경 복구 artefacts).
  /// 어느 하나라도 있으면 present, 없으면 absent, 목록 실패는 unreadable이다.
  /// 자동 업그레이드 백업(`<db>.pre_v*.bak`)은 패턴이 달라서 닿지 않는다.
  /// 값은 개수만 담는다 (계약 4.3 file.exchange).
  final BootstrapItem fileExchange;

  /// `leases` 표 묶음. recognized 공유 lease가 있으면 present, 개인 lease만
  /// 있으면 absent, 빈 표면 absent, 모르는 이름이 있으면 malformed,
  /// 조회 실패는 unreadable이다 (계약 4.3 sql.shared_leases).
  /// 값은 부류별 개수만 담는다.
  final BootstrapItem sharedLeases;

  /// dataset 교환 묶음(community dataset_history·next_revision +
  /// 개인 pc_import_current:*·legacy_reset).
  /// 초기값(dataset_history=[]·next_revision=1)은 neutral이다.
  /// 무효 값이 하나라도 있으면 malformed (계약 4.3 meta.dataset_exchange).
  /// 값은 항목별 상태만 담는다.
  final BootstrapItem datasetExchange;

  /// 미분류 잔여 스캔(community SQL 카탈로그 + meta + secure community_*
  /// 잔여). 알려진 집합(`_known*`)에 배정되지 않은 항목이 하나라도 있으면
  /// malformed(UNKNOWN = reject), 하나도 없으면 absent, 조회 실패는
  /// unreadable이다 (계약 4.3 inventory.unclassified).
  /// 값은 개수와 표 이름만 담는다(secure 키 이름은 식별자 우려로 개수만).
  final BootstrapItem inventoryUnclassified;

  /// 개인 DB. 값은 path·identity만 담는다(내용·주인 번호는 담지 않는다).
  /// 파일 없음은 absent, identity 실패는 unreadable이다.
  final BootstrapItem personalDb;

  /// 개인 DB 주인의 존재 여부만. 값은 담지 않는다. 조회 실패는 unreadable이지
  /// absent가 아니다.
  final BootstrapItem personalOwner;

  /// 계정 변경 pending 키의 존재 여부만.
  final BootstrapItem personalPending;

  /// 계정 변경 뒤 재시작 필요 표시(`official_account_restart_required`).
  /// `true`만 positive, `false`·없음은 absent, 그 밖의 값은 malformed다
  /// (계약 4.3 personal.restart).
  final BootstrapItem personalRestart;

  /// 개인 phase. 값은 stage·remote_disposition·operation/target 유무만 담는다
  /// (백업 경로는 담지 않는다). 행 없음이 absent, 빈 값·형식 위반·stage 없음은
  /// malformed다 (계약 4.3 personal.phase: valid nonempty phase/op/target).
  final BootstrapItem personalPhase;

  /// `native_config_generation`. 키 없음(absent)은 virgin(아직 없음)이지 0이
  /// 아니다. 잘못된 타입·음수·읽기 실패는 unreadable. 0으로 치환하지 않는다.
  final BootstrapItem configurationRevision;

  /// prefs 이주 표시의 존재 여부만.
  final BootstrapItem prefsV10Migrated;
  final BootstrapItem prefsV11Initialized;

  /// 보안 저장소 세션 키의 존재 여부만(내용은 읽어도 돌려주지 않는다).
  /// auth와 같은 저장 옵션(공유 상수)으로 읽는다.
  /// 키 없음만 absent, 빈 값은 malformed다 (계약 4.3 secure.session).
  final BootstrapItem sessionKey;

  /// 닫기(close)에서 오류를 삼킨 적이 있으면 true다(읽기 값과 별개로 기록한다).
  final bool closeFailed;

  /// 재검증용. 관찰값 전체의 해시이며 권한·토큰이 아니다.
  final String sourceStamp;

  Map<String, Object?> get values => {
    'community_file': communityFileExists,
    'db_incarnation': dbIncarnation.values,
    'authority': authority.values,
    'preparation': preparationCount.values,
    'revoke_pending': revokePending.values,
    'denial_revision': denialRevision.values,
    'local_dataset': localDatasetId.values,
    'context': context.values,
    'shared_change_record': sharedChangeRecord.values,
    'creation_receipt': creationReceipt.values,
    'activation_trace': activationTrace.values,
    'current_generation_trace': currentGenerationTrace.values,
    'secure_consent_history': secureConsentHistory.values,
    'secure_session': secureSession.values,
    'secure_pending_login': securePendingLogin.values,
    'secure_consumed_callback': secureConsumedCallback.values,
    'secure_connection': secureConnection.values,
    'secure_session_wait': secureSessionWait.values,
    'secure_session_rejected': secureSessionRejected.values,
    'prefs_shared_access': prefsSharedAccess.values,
    'meta_access': metaAccess.values,
    'file_exchange': fileExchange.values,
    'shared_leases': sharedLeases.values,
    'dataset_exchange': datasetExchange.values,
    'inventory_unclassified': inventoryUnclassified.values,
    'personal_db': personalDb.values,
    'personal_owner': personalOwner.values,
    'personal_pending': personalPending.values,
    'personal_restart': personalRestart.values,
    'personal_phase': personalPhase.values,
    'configuration_revision': configurationRevision.values,
    'prefs_v10': prefsV10Migrated.values,
    'prefs_v11': prefsV11Initialized.values,
    'session_key': sessionKey.values,
    'close_failed': closeFailed,
  };
  @override
  String toString() => 'OwnerBootstrapInspection($sourceStamp)';
}

/// 제어 장치 부팅 판정용 읽기 전용 관찰. 쓰기·생성·HTTP를 하지 않는다.
///
/// 읽기 전용 DB 열기 단일 입구 (F6 격리).
///
/// `openAppDatabase`를 경유하므로 통합 뒤 F6 격리 fence가 자동 적용된다.
/// 열기 예외는 잡지 않고 그대로 올린다(typed `TransferQuarantinePending`
/// 포함): 호출자는 기존 규칙대로 unreadable로 분류한다. 이 파일에서
/// `openDatabase`를 직접 부르는 곳은 없어야 한다(시험이 소스로 단언).
Future<Database> _openReadOnly(String path) =>
    openAppDatabase(path, readOnly: true, singleInstance: false);

Future<
  ({
    BootstrapItem personalDb,
    BootstrapItem personalOwner,
    BootstrapItem personalPending,
    BootstrapItem personalRestart,
    BootstrapItem personalPhase,
    BootstrapItem datasetExchangePersonal,
  })
>
_inspectPersonalDatabase(
  Future<void> Function(Future<void> Function()) closeQuietly, {
  Future<Database> Function(String) open = _openReadOnly,
}) async {
  var personalDb = _unreadable;
  var personalOwner = _unreadable;
  var personalPending = _unreadable;
  var personalRestart = _unreadable;
  var personalPhase = _unreadable;
  var datasetExchangePersonal = _unreadable;
  try {
    final personalPath = await LocalDbService.getDbPath();
    final personalFile = File(personalPath);
    if (!personalFile.existsSync()) {
      personalDb = _absent;
    } else {
      String? identity;
      try {
        identity = await DatabaseFiles.identity(personalFile);
      } catch (_) {
        identity = null;
      }
      if (identity == null) {
        personalDb = _unreadable;
      } else {
        personalDb = BootstrapItem(BootstrapItemState.present, {
          'path': personalPath,
          'identity': identity,
        });
        Database? pdb;
        try {
          pdb = await open(personalPath);
          // 이후 await 사이에도 유효한 열린 핸들. 클로저 밖 직선 코드에서는
          // non-null 지역 변수로 고정한다(promotion 유지용).
          final personalDbOpen = pdb;
          // sync_meta 항목 하나씩 독립 판정. 조회 오류는 unreadable이지
          // absent가 아니다(catch가 null을 만들지 않는다).
          Future<BootstrapItem> syncMetaItem(
            String key, {
            bool emptyIsAbsent = false,
          }) async {
            try {
              final rows = await personalDbOpen.query(
                'sync_meta',
                columns: ['value'],
                where: 'key = ?',
                whereArgs: [key],
              );
              if (rows.isEmpty) return _absent;
              final v = rows.single['value'];
              if (v is! String) return _unreadable;
              if (v.isEmpty && emptyIsAbsent) return _absent;
              return BootstrapItem(BootstrapItemState.present, v);
            } catch (_) {
              return _unreadable;
            }
          }

          final ownerItem = await syncMetaItem(
            LocalDbService.kakaoMemberMetaKey,
            emptyIsAbsent: true,
          );
          personalOwner = ownerItem.state == BootstrapItemState.present
              ? const BootstrapItem(BootstrapItemState.present)
              : ownerItem;
          // Both account changes and a committed local owner awaiting recovery
          // block intake. Report presence without exposing the operation ID.
          Future<BootstrapItem> pendingItem(String key) async {
            final item = await syncMetaItem(key);
            if (item.state != BootstrapItemState.present) return item;
            return (item.value as String).isEmpty ? _malformed : _present;
          }

          personalPending = _combineEvidence({
            'official': await pendingItem(
              LocalDbService.officialChangePendingKey,
            ),
            'owner': await pendingItem(
              LocalDbService.localOwnerChangeCommitKey,
            ),
          });
          final restartItem = await syncMetaItem(
            LocalDbService.officialRestartKey,
          );
          // 계약 4.3 personal.restart: 'true'만 positive, 'false'·없음은
          // neutral(absent), 그 밖의 값은 malformed다.
          if (restartItem.state != BootstrapItemState.present) {
            personalRestart = restartItem;
          } else {
            final flag = restartItem.value as String;
            personalRestart = flag == 'true'
                ? const BootstrapItem(BootstrapItemState.present)
                : (flag == 'false' ? _absent : _malformed);
          }
          final phaseItem = await syncMetaItem(
            LocalDbService.officialChangePhaseKey,
          );
          if (phaseItem.state != BootstrapItemState.present) {
            personalPhase = phaseItem;
          } else if ((phaseItem.value as String).isEmpty) {
            // 계약 4.3 personal.phase: valid nonempty — 빈 값은 malformed다.
            personalPhase = _malformed;
          } else {
            try {
              final phase = jsonDecode(phaseItem.value as String);
              // valid nonempty phase/op/target: stage가 비어 있지 않은 객체.
              if (phase is! Map ||
                  phase['stage'] is! String ||
                  (phase['stage'] as String).isEmpty) {
                personalPhase = _malformed;
              } else {
                personalPhase = BootstrapItem(BootstrapItemState.present, {
                  'stage': phase['stage'],
                  'remote_disposition': phase['remote_disposition'],
                  'has_operation': phase['operation_id'] is String,
                  'has_target': phase['target'] is String,
                  'has_fence_change': phase['fence_change_id'] is String,
                });
              }
            } catch (_) {
              personalPhase = _malformed;
            }
          }

          // 계약 4.3 meta.dataset_exchange (개인 쪽).
          // pc_import_current:*: 표시 있으면 positive, 빈 값은 malformed.
          BootstrapItem pcImport;
          try {
            final rows = await personalDbOpen.rawQuery(
              "SELECT key, value FROM sync_meta WHERE key GLOB 'pc_import_current:*'",
            );
            if (rows.isEmpty) {
              pcImport = _absent;
            } else {
              var bad = false;
              for (final r in rows) {
                final v = r['value'];
                if (v is! String || v.isEmpty) {
                  bad = true;
                  break;
                }
              }
              pcImport = bad ? _malformed : _present;
            }
          } catch (_) {
            pcImport = _unreadable;
          }
          // legacy_reset: JSON이면 positive, 빈 값·형식 위반은 malformed.
          BootstrapItem legacyReset;
          try {
            final rows = await personalDbOpen.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: [LocalDbService.legacyResetMetaKey],
            );
            if (rows.isEmpty) {
              legacyReset = _absent;
            } else {
              final raw = rows.single['value'];
              if (raw is! String || raw.isEmpty) {
                legacyReset = _malformed;
              } else {
                try {
                  jsonDecode(raw);
                  legacyReset = _present;
                } catch (_) {
                  legacyReset = _malformed;
                }
              }
            }
          } catch (_) {
            legacyReset = _unreadable;
          }
          datasetExchangePersonal = _combineEvidence({
            'pc_import_current': pcImport,
            'legacy_reset': legacyReset,
          });
        } catch (_) {
          personalOwner = _unreadable;
          personalPending = _unreadable;
          personalRestart = _unreadable;
          personalPhase = _unreadable;
          datasetExchangePersonal = _unreadable;
        } finally {
          final pending = pdb;
          if (pending != null) {
            await closeQuietly(pending.close);
          }
        }
      }
    }
  } catch (_) {
    personalDb = _unreadable;
    personalOwner = _unreadable;
    personalPending = _unreadable;
    personalRestart = _unreadable;
    personalPhase = _unreadable;
  }

  return (
    personalDb: personalDb,
    personalOwner: personalOwner,
    personalPending: personalPending,
    personalRestart: personalRestart,
    personalPhase: personalPhase,
    datasetExchangePersonal: datasetExchangePersonal,
  );
}

Future<BootstrapItem> _inspectPersonalExchange() async {
  BootstrapItem fileExchange;
  // 계약 4.3 file.exchange: 개인 DB 형제 exchange artefacts + 계정 변경
  // 복구 artefacts. 어느 하나라도 있으면 present, 없으면 absent.
  // 목록 실패는 unreadable이다(없음으로 치지 않는다).
  // 자동 업그레이드 백업(`<db>.pre_v*.bak`)은 패턴이 달라서 닿지 않는다.
  try {
    final personalPath = await LocalDbService.getDbPath();
    final sep = Platform.pathSeparator;
    final parent = Directory(personalPath).parent;
    final base = personalPath.split(sep).last;
    var count = 0;
    try {
      for (final e in parent.listSync(followLinks: false)) {
        final name = e.path.split(sep).last;
        if (name == '$base.exchange.json' ||
            name == '$base.exchange.json.tmp' ||
            name == '$base.owner-change.json' ||
            name == '$base.owner-change.json.tmp' ||
            name.startsWith('$base.exchange-good-') ||
            name.startsWith('$base.exchange-recovery')) {
          count++;
        }
      }
    } catch (_) {
      throw const FileSystemException('교환 기록을 읽지 못했어요.');
    }
    try {
      final root = await AccountRecoveryFiles.location();
      final type = await FileSystemEntity.type(root.path, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        if (type != FileSystemEntityType.directory) {
          throw const FileSystemException('교환 기록을 읽지 못했어요.');
        }
        for (final e in root.listSync(followLinks: false, recursive: true)) {
          if (e is File) count++;
        }
      }
    } catch (_) {
      throw const FileSystemException('교환 기록을 읽지 못했어요.');
    }
    fileExchange = count > 0
        ? BootstrapItem(BootstrapItemState.present, {'artifacts': count})
        : _absent;
  } catch (_) {
    fileExchange = _unreadable;
  }

  return fileExchange;
}

/// Reads the personal account-change and exchange evidence. A live restart
/// offer reads SQLite on a checked private copy to keep the original untouched.
Future<TransferRead> inspectTransferPersonalChange({
  bool snapshot = false,
}) async {
  Directory? scratch;
  var closeFailed = false;
  Future<Database> openSnapshot(String path) async {
    final directory = scratch = await DatabaseFiles.temporary('db-snapshot-');
    final copy = '${directory.path}/personal.db';

    Future<Map<String, (String, String?)>> inventory() async {
      final facts = <String, (String, String?)>{};
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final file = File('$path$suffix');
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.file) {
          throw const DatabaseStorageBusy();
        }
        facts[suffix] = (
          await DatabaseFiles.identity(file),
          suffix == '-shm' ? null : await DatabaseFiles.hash(file),
        );
      }
      return facts;
    }

    final before = await inventory();
    if (!before.containsKey('')) throw const DatabaseStorageBusy();
    for (final MapEntry(key: suffix, value: (_, sha)) in before.entries) {
      // SQLite reconstructs the shared-memory index from the private WAL.
      if (sha == null) continue;
      final target = File('$copy$suffix');
      await DatabaseFiles.copy(File('$path$suffix'), target);
      if (await DatabaseFiles.hash(target) != sha) {
        throw const DatabaseStorageBusy();
      }
    }
    final after = await inventory();
    if (before.length != after.length ||
        before.entries.any((entry) => after[entry.key] != entry.value)) {
      throw const DatabaseStorageBusy();
    }
    // Opening the private copy may replay its rollback journal or create WAL.
    return openAppDatabase(copy, singleInstance: false);
  }

  final personal = await _inspectPersonalDatabase((close) async {
    try {
      await close();
    } catch (_) {
      closeFailed = true;
    }
  }, open: snapshot ? openSnapshot : _openReadOnly);
  if (scratch case final dir?) {
    try {
      await DatabaseFiles.remove(dir, recursive: true);
    } catch (_) {
      return TransferRead.unreadable;
    }
  }
  final items = [
    personal.personalPending,
    personal.personalPhase,
    await _inspectPersonalExchange(),
  ];
  if (items.any((item) => item.state == BootstrapItemState.present)) {
    return TransferRead.present;
  }
  if (closeFailed ||
      items.any((item) => item.state != BootstrapItemState.absent)) {
    return TransferRead.unreadable;
  }
  return TransferRead.absent;
}

/// [communityPath]의 파일을 읽기 전용으로 직접 연다. CommunityStore 싱글톤을
/// 거치지 않으므로 마이그레이션·lease·close에 영향을 주지 않는다.
///
/// [installPort]는 시험 주입용 설치 ID 판독기다. 기본값은 네이티브 strict
/// read-existing port다. F1: receipt·record의 installationId와 현재 ID가
/// 둘 다 알려져 있고 다르면 Fresh0(malformed)으로 거절한다. 판독 불가면
/// triple 판정에 맡기고 설치 ID만으로 승인하지 않는다.
Future<OwnerBootstrapInspection> inspectControlBootstrapSources({
  required String communityPath,
  Future<InstallationIdentityRead> Function()? installPort,

  /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
  String? scopeRoot,
}) async {
  var closeFailed = false;
  Future<void> closeQuietly(Future<void> Function() close) async {
    try {
      await close();
    } catch (_) {
      closeFailed = true;
    }
  }

  final fileExists = File(communityPath).existsSync();
  var dbIncarnation = _unreadable;
  var authority = _unreadable;
  var preparationCount = _unreadable;
  var revokePending = _unreadable;
  var denialRevision = _unreadable;
  var localDatasetId = _unreadable;
  var context = _unreadable;
  var sharedChangeRecord = _unreadable;
  var creationReceipt = _unreadable;
  var activationTrace = _unreadable;
  var currentGenerationTrace = _unreadable;
  var metaAccess = _unreadable;
  var sharedLeases = _unreadable;
  var datasetExchangeCommunity = _unreadable;
  var fileExchange = _unreadable;
  var datasetExchange = _unreadable;
  var inventoryUnclassified = _unreadable;
  List<String> communityTables = const [];
  List<String> communityMetaKeys = const [];
  bool communityCatalogOk = false;
  var producerInventory = unreadableLegacyProducerInventory;

  if (fileExists) {
    Database? db;
    try {
      db = await _openReadOnly(communityPath);
      Future<bool> tableExists(String name) async {
        final rows = await db!.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
          [name],
        );
        return rows.isNotEmpty;
      }

      // meta 키 하나씩 독립 판정: 행 없음=absent, 비문자열=unreadable.
      Future<BootstrapItem> metaItem(String key) async {
        try {
          final rows = await db!.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: [key],
          );
          if (rows.isEmpty) return _absent;
          final v = rows.single['value'];
          if (v is! String || v.isEmpty) return _unreadable;
          return BootstrapItem(BootstrapItemState.present, v);
        } catch (_) {
          return _unreadable;
        }
      }

      dbIncarnation = await metaItem('db_incarnation');
      revokePending = await metaItem('revoke_pending');
      denialRevision = await metaItem('access_denial_revision_v1');
      localDatasetId = await metaItem('local_dataset_id');

      try {
        if (await tableExists('auth_authority')) {
          final rows = await db.query('auth_authority', where: 'id = 1');
          authority = rows.isEmpty
              ? _absent
              : const BootstrapItem(BootstrapItemState.present);
          if (rows.isNotEmpty) {
            final row = rows.single;
            authority = BootstrapItem(BootstrapItemState.present, {
              'phase': row['phase'],
              'generation': row['auth_generation'],
              'has_owner':
                  row['owner_id'] is String &&
                  (row['owner_id'] as String).isNotEmpty,
              'has_login':
                  row['login_instance'] is String &&
                  (row['login_instance'] as String).isNotEmpty,
              'has_pending': row['pending_op_id'] != null,
            });
          }
        } else {
          authority = _absent;
        }
      } catch (_) {
        authority = _unreadable;
      }

      try {
        if (await tableExists('auth_transition_preparation')) {
          final rows = await db.query('auth_transition_preparation');
          // 계약 4.3 sql.auth_preparation: 행이 있어야 positive, 빈 표는
          // neutral(absent)이다. 0을 present로 뭉개지 않는다.
          preparationCount = rows.isEmpty
              ? _absent
              : BootstrapItem(
                  BootstrapItemState.present,
                  rows.length,
                );
        } else {
          preparationCount = _absent;
        }
      } catch (_) {
        preparationCount = _unreadable;
      }

      try {
        if (await tableExists('context')) {
          final rows = await db.query('context', where: 'id = 1');
          context = rows.isEmpty
              ? _absent
              : BootstrapItem(BootstrapItemState.present, {
                  'state': rows.single['state'],
                });
        } else {
          context = _absent;
        }
      } catch (_) {
        context = _unreadable;
      }

      const recordKey = 'official_account_change_shared_scope_v1';
      try {
        final rows = await db.query(
          'meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: [recordKey],
        );
        if (rows.isEmpty) {
          sharedChangeRecord = _absent;
        } else {
          final raw = rows.single['value'];
          // 계약 4.3 meta.shared_change: neutral은 "absent only". 빈 값·
          // 비문자열·형식 위반은 malformed다(없음으로 내리지 않는다).
          if (raw is! String || raw.isEmpty) {
            sharedChangeRecord = _malformed;
          } else {
            try {
              final record = jsonDecode(raw) as Map;
              sharedChangeRecord = BootstrapItem(BootstrapItemState.present, {
                'change_id': record['change_id'],
                'target_digest': record['target_digest'],
                'remote_disposition': record['remote_disposition'],
              });
            } catch (_) {
              sharedChangeRecord = _malformed;
            }
          }
        }
      } catch (_) {
        sharedChangeRecord = _unreadable;
      }

      // 계약 4.7 owner.creation/owner.activation/owner.current_generation:
      // 원 creator/publication inventory의 보수적 중복 집계. receipt +
      // journal + tmp + stage를 한 번의 불변 snapshot으로 읽고 세 행에 같은
      // 판정을 둔다(독립 activation/generation 저장소가 아니다).
      // control_creation_v1은 writer 없는 오기 locator라, 같은 이름의 실제
      // 행이 나오면 unknown alias로 거절한다.
      // 지원 원 흔적이 하나라도 있으면 present, 필수 판독이 전부 성공하고
      // 실제 부재일 때만 absent, 읽기 실패는 unreadable, 미지원 version/
      // alias·고립 tmp·binding 불일치·지원 없음은 malformed다.
      // raw 검사 중 loader/migrate/resume/cleanup을 호출하지 않는다
      // (community_store open을 부르면 중단 게시가 재개되므로 금지).
      Future<BootstrapItem> receiptItem() async {
        try {
          final rows = await db!.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['creation_receipt'],
          );
          if (rows.isEmpty) return _absent;
          final raw = rows.single['value'];
          if (raw is! String || raw.isEmpty) return _malformed;
          final receipt = CommunityCreationReceipt.parse(raw);
          if (receipt == null) return _malformed;
          return BootstrapItem(
            BootstrapItemState.present,
            receipt.toValues(),
          );
        } catch (_) {
          return _unreadable;
        }
      }

      Future<BootstrapItem> controlAliasItem() async {
        try {
          final rows = await db!.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['control_creation_v1'],
          );
          // writer가 없는 오기 locator: 실제 행 자체가 unknown alias다.
          return rows.isEmpty ? _absent : _malformed;
        } catch (_) {
          return _unreadable;
        }
      }

      final journalPath = PublishPaths.journalFor(communityPath);
      final journalTmpPath = PublishPaths.journalTmpFor(communityPath);
      final stagePath = PublishPaths.stageFor(communityPath);

      BootstrapItem journalItem;
      try {
        final raw = File(journalPath).readAsStringSync();
        try {
          final parsed = PublicationJournal.parse(raw);
          // binding: journal이 가리키는 target·stage는 고정 namespace여야
          // 한다. 다르면 이 journal이 이 파일의 것이 아니다.
          if (parsed.target != communityPath ||
              parsed.stage != stagePath) {
            journalItem = _malformed;
          } else {
            journalItem = BootstrapItem(
              BootstrapItemState.present,
              {'phase': parsed.phase.name},
            );
          }
        } on PublicationJournalCorrupt {
          journalItem = _malformed;
        } catch (_) {
          journalItem = _unreadable;
        }
      } on PathNotFoundException {
        journalItem = _absent;
      } catch (_) {
        journalItem = _unreadable;
      }

      // 원 생성 write-ahead 기록 (optlink-4.9 §3, gate 1 고정 resolver).
      // 없음은 판독 성공 뒤 부재(absent), 읽기 실패는 unreadable, 파손·형식
      // 위반은 malformed다.
      BootstrapItem recordItem;
      Map<String, Object?>? recordBindings;
      try {
        final canonical =
            await CreationScopeRecord.canonicalize(communityPath);
        final recordFile = await CreationScopeRecord.fileFor(
          canonical,
          scopeRoot: scopeRoot,
        );
        // namespace 자체가 읽히는지 먼저 확인한다: exists()는 권한 실패를
        // 없음으로 뭉개므로, 디렉터리 목록화로 가독성을 증명한다.
        await recordFile.parent.list().toList();
        if (!await recordFile.exists()) {
          recordItem = _absent;
        } else {
          final decoded =
              CreationScopeRecord.decode(await recordFile.readAsString());
          if (decoded == null) {
            recordItem = _malformed;
          } else {
            recordBindings = decoded;
            recordItem = const BootstrapItem(BootstrapItemState.present);
          }
        }
      } on PathNotFoundException {
        recordItem = _absent;
      } catch (_) {
        recordItem = _unreadable;
      }

      // 고립 tmp: journal 없이 tmp만 있으면 중단된 게시의 흔적이라 malformed.
      // journal이 있으면 journal 판정을 따른다(tmp는 비권위 잔재).
      // FileStat은 오류를 던지므로, 없음과 읽기 실패를 구분한다.
      BootstrapItem tmpItem;
      BootstrapItem stageItem;
      try {
        final tmpType = FileStat.statSync(journalTmpPath).type;
        if (tmpType == FileSystemEntityType.notFound) {
          tmpItem = _absent;
        } else if (tmpType != FileSystemEntityType.file) {
          tmpItem = _malformed;
        } else if (journalItem.state == BootstrapItemState.absent) {
          tmpItem = _malformed;
        } else {
          tmpItem = _absent;
        }
      } catch (_) {
        tmpItem = _unreadable;
      }
      try {
        final stageType = FileStat.statSync(stagePath).type;
        if (stageType == FileSystemEntityType.notFound) {
          stageItem = _absent;
        } else if (stageType != FileSystemEntityType.file) {
          // 고정 stage 자리의 디렉터리 등은 예상 밖 alias다.
          stageItem = _malformed;
        } else {
          stageItem = _present;
        }
      } catch (_) {
        stageItem = _unreadable;
      }

      final receiptPart = await receiptItem();
      final aliasPart = await controlAliasItem();
      // v2 receipt의 설치 ID 쌍방 대조 (F1). 둘 다 알려져 있고 현재 ID와
      // 다르면 Fresh0이다. 판독 불가면 triple 판정에 맡긴다.
      var installPairOk = true;
      final receiptValues =
          (receiptPart.value as Map<String, Object?>?) ?? {};
      final receiptInstallId = receiptValues['installationId'];
      final recordInstallId = recordBindings?['installationId'];
      if ((receiptInstallId is String && receiptInstallId.isNotEmpty) ||
          (recordInstallId is String && recordInstallId.isNotEmpty)) {
        final current =
            await (installPort ?? InstallationIdentityPort.inspectExisting)();
        if (current is InstallationIdentityPresent) {
          if ((receiptInstallId is String &&
                  receiptInstallId.isNotEmpty &&
                  receiptInstallId != current.installId) ||
              (recordInstallId is String &&
                  recordInstallId.isNotEmpty &&
                  recordInstallId != current.installId) ||
              (receiptInstallId is String &&
                  receiptInstallId.isNotEmpty &&
                  recordInstallId is String &&
                  recordInstallId.isNotEmpty &&
                  receiptInstallId != recordInstallId)) {
            installPairOk = false;
          }
        }
      }
      var combined = _combineEvidence({
        'receipt': receiptPart,
        'control_alias': aliasPart,
        'journal': journalItem,
        'journal_tmp': tmpItem,
        'stage': stageItem,
        'record': recordItem,
      });
      // v2 receipt는 일치하는 원 기록과 짝이어야 현지 생성이다. record 없이
      // v2만 돌아온 복원(A)·불일치 바인딩은 새 생성 승인이 아니다(malformed).
      // record 읽기 실패(unreadable)는 판독 미완이므로 triple 판정을 따른다.
      final receiptIsV2 = receiptValues.containsKey('creationOperationId');
      if (receiptIsV2 &&
          recordItem.state != BootstrapItemState.unreadable) {
        final canonical =
            await CreationScopeRecord.canonicalize(communityPath);
        final matched = recordItem.state == BootstrapItemState.present &&
            recordBindings != null &&
            recordBindings['creationOperationId'] ==
                receiptValues['creationOperationId'] &&
            recordBindings['logicalStore'] == canonical &&
            receiptValues['logicalStore'] == canonical &&
            recordBindings['dbUuid'] == receiptValues['dbUuid'] &&
            installPairOk;
        if (!matched) combined = _malformed;
      }
      // 세 행은 같은 snapshot의 보수적 중복 집계다(독립 저장소가 아니다).
      if (combined.state == BootstrapItemState.present &&
          receiptPart.state == BootstrapItemState.present) {
        final receiptValue =
            (receiptPart.value as Map<String, Object?>?) ?? {};
        creationReceipt = BootstrapItem(BootstrapItemState.present, {
          ...receiptValue,
          'inventory': combined.value,
        });
        activationTrace = combined;
        currentGenerationTrace = combined;
      } else {
        creationReceipt = combined;
        activationTrace = combined;
        currentGenerationTrace = combined;
      }

      // 계약 4.3 meta.access: community meta 6키 묶음. 값은 키별 상태만
      // 담는다(원문 없음). malformed > unreadable > present > absent 순으로
      // 합친다(부분 읽기·무효 값으로 positive를 주장하지 않는다).
      metaAccess = await _readMetaAccess(db);

      // 미분류 스캔용 카탈로그 수집(community SQL 표 + meta 키 전부).
      // 조회 실패는 각 항목이 아니라 inventoryUnclassified에서 unreadable로
      // 합친다.
      try {
        await db.transaction((tx) async {
          // sqflite does not bracket read-only transactions on its own.
          await tx.execute('BEGIN');
          try {
            final tables = await tx.rawQuery(
              "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
            );
            communityTables = [for (final row in tables) row['name'] as String];
            final rows = await tx.query('meta', columns: ['key', 'value']);
            final meta = {
              for (final row in rows) row['key'] as String: row['value'],
            };
            communityMetaKeys = meta.keys.toList();
            final leases = await readLegacyProducerLeases(tx);
            producerInventory = await readLegacyProducerRows(
              tx,
              meta: meta,
              leases: leases,
              tables: communityTables,
              knownMeta: (key) =>
                  _knownCommunityMetaKeys.contains(key) ||
                  _knownCommunityMetaPrefixes.any(key.startsWith),
              knownLease: (key) => _isPersonalLease(key) || _isSharedLease(key),
            );
          } finally {
            await tx.execute('ROLLBACK');
          }
        });
        communityCatalogOk = true;
      } catch (_) {
        communityCatalogOk = false;
        producerInventory = unreadableLegacyProducerInventory;
      }

      // 계약 4.3 meta.dataset_exchange (community 쪽: dataset_history·
      // next_revision). 초기값(dataset_history=[]·next_revision=1)은
      // neutral(absent), avanzado만 positive, 무효 값은 malformed다.
      datasetExchangeCommunity = await _readCommunityDatasetExchange(db);

      // 계약 4.3 sql.shared_leases: recognized 공유 lease면 present, 개인
      // lease만 있으면 absent, 빈 표면 absent, 모르는 이름은 malformed.
      sharedLeases = await _readSharedLeases(db);
    } catch (_) {
      // 파일을 열지 못하면 전부 unreadable이다(없음 아님).
    } finally {
      final pending = db;
      if (pending != null) {
        await closeQuietly(pending.close);
      }
    }
  }

  final (
    :personalDb,
    :personalOwner,
    :personalPending,
    :personalRestart,
    :personalPhase,
    :datasetExchangePersonal,
  ) = await _inspectPersonalDatabase(
    closeQuietly,
  );

  var configurationRevision = _unreadable;
  var prefsV10Migrated = _unreadable;
  var prefsV11Initialized = _unreadable;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    try {
      final stored = prefs.getInt('native_config_generation');
      if (stored == null) {
        // 키 없음(absent)은 virgin(아직 없음)이지 0이 아니다.
        configurationRevision = prefs.containsKey('native_config_generation')
            ? _unreadable
            : _absent;
      } else if (stored < 0) {
        configurationRevision = _unreadable;
      } else {
        configurationRevision = BootstrapItem(
          BootstrapItemState.present,
          stored,
        );
      }
    } catch (_) {
      configurationRevision = _unreadable;
    }
    try {
      prefsV10Migrated =
          prefs.containsKey(AppPrefsKeys.secureStorageV10Migrated)
          ? const BootstrapItem(BootstrapItemState.present)
          : _absent;
      prefsV11Initialized =
          prefs.containsKey(AppPrefsKeys.secureStorageV11Initialized)
          ? const BootstrapItem(BootstrapItemState.present)
          : _absent;
    } catch (_) {
      prefsV10Migrated = _unreadable;
      prefsV11Initialized = _unreadable;
    }
  } catch (_) {
    configurationRevision = _unreadable;
    prefsV10Migrated = _unreadable;
    prefsV11Initialized = _unreadable;
  }

  // 계약 4.3 prefs.shared_access: 6키 묶음. 값은 키별 상태만 담는다.
  // malformed > unreadable > present > absent 순으로 합친다.
  var prefsSharedAccess = _unreadable;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final states = <String, String>{};
    var sawMalformed = false;
    var sawUnreadable = false;
    var sawPresent = false;
    void note(String key, BootstrapItem item) {
      states[key] = item.state.name;
      if (item.state == BootstrapItemState.malformed) {
        sawMalformed = true;
      } else if (item.state == BootstrapItemState.unreadable) {
        sawUnreadable = true;
      } else if (item.state == BootstrapItemState.present) {
        sawPresent = true;
      }
    }

    bool validJsonObject(Object? raw) {
      if (raw is! String || raw.isEmpty) return false;
      try {
        return jsonDecode(raw) is Map;
      } catch (_) {
        return false;
      }
    }

    // gate cache / processing identity: JSON 객체면 positive, 무효면 malformed.
    for (final key in [
      'community_gate_cache_v1',
      'community_processing_identity_v1',
    ]) {
      final raw = prefs.get(key);
      if (raw == null) {
        note(key, _absent);
      } else if (!validJsonObject(raw)) {
        note(key, _malformed);
      } else {
        note(key, _present);
      }
    }
    // access revision: 없음·'0' neutral, 그 밖 nonempty positive.
    final revision = prefs.get('community_access_revision_v1');
    if (revision == null || revision == '0') {
      note('community_access_revision_v1', _absent);
    } else if (revision is String && revision.isNotEmpty) {
      note('community_access_revision_v1', _present);
    } else {
      note('community_access_revision_v1', _malformed);
    }
    // server consent lock: 없음·0 neutral, 양수 positive.
    final lock = prefs.get('community_server_consent_lock');
    if (lock == null || lock == 0) {
      note('community_server_consent_lock', _absent);
    } else if (lock is int && lock > 0) {
      note('community_server_consent_lock', _present);
    } else {
      note('community_server_consent_lock', _malformed);
    }
    // client account lock: JSON 객체면 positive (scope·phone·server_name).
    final clientLock = prefs.get('community_client_account_lock_v1');
    if (clientLock == null) {
      note('community_client_account_lock_v1', _absent);
    } else if (!validJsonObject(clientLock)) {
      note('community_client_account_lock_v1', _malformed);
    } else {
      note('community_client_account_lock_v1', _present);
    }
    // quarantine tombstone: true만 positive.
    final quarantined = prefs.get(AppPrefsKeys.communityOwnerQuarantined);
    if (quarantined == null || quarantined == false) {
      note(AppPrefsKeys.communityOwnerQuarantined, _absent);
    } else if (quarantined == true) {
      note(AppPrefsKeys.communityOwnerQuarantined, _present);
    } else {
      note(AppPrefsKeys.communityOwnerQuarantined, _malformed);
    }
    if (sawMalformed) {
      prefsSharedAccess = BootstrapItem(BootstrapItemState.malformed, states);
    } else if (sawUnreadable) {
      prefsSharedAccess = _unreadable;
    } else if (sawPresent) {
      prefsSharedAccess = BootstrapItem(BootstrapItemState.present, states);
    } else {
      prefsSharedAccess = _absent;
    }
  } catch (_) {
    prefsSharedAccess = _unreadable;
  }

  // auth와 같은 저장 옵션(공유 상수)으로 읽는다. namespace·옵션이 다르면
  // 있는 값을 없음으로 읽는다. 내용물은 돌려주지 않고 존재 여부만 본다.
  // 키 없음만 absent, 빈 값은 malformed다 (계약 4.3 secure.session).
  var sessionKey = _unreadable;
  var secureConsentHistory = _unreadable;
  var secureSession = _unreadable;
  var securePendingLogin = _unreadable;
  var secureConsumedCallback = _unreadable;
  var secureConnection = _unreadable;
  var secureSessionWait = _unreadable;
  var secureSessionRejected = _unreadable;
  List<String> secureKeys = const [];
  bool secureKeysOk = false;
  try {
    const secure = FlutterSecureStorage(
      aOptions: appSecureStorageOptions,
      iOptions: appIosSecureStorageOptions,
    );
    final stored = await secure.read(key: CommunityAuthService.sessionKey);
    sessionKey = stored == null
        ? _absent
        : (stored.isEmpty ? _malformed : _present);
    // 원 raw read 전용: readAll로 한 번 읽는다. loader·recoverReadErrors·
    // discard를 쓰지 않는다(읽는 것만으로 값을 지우면 안 된다).
    final all = await secure.readAll();
    secureKeys = all.keys.toList();
    secureKeysOk = true;
    metaAccess = _withWriterEvidence(
      metaAccess,
      BootstrapItem(
        BootstrapItemState.values.byName(readLegacyWriterSecure(all).name),
      ),
    );
    bool validSlotObject(String raw, {bool requireScopeValue = false}) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return false;
        if (requireScopeValue) {
          return decoded['scope'] is String && decoded.containsKey('value');
        }
        return true;
      } catch (_) {
        return false;
      }
    }

    BootstrapItem singleSecure(String key) {
      final raw = all[key];
      if (raw == null) return _absent;
      if (raw.isEmpty) return _malformed;
      return _present;
    }

    secureSession = singleSecure(CommunityAuthService.sessionKey);
    securePendingLogin = singleSecure(AppPrefsKeys.communityPendingLogin);
    secureConsumedCallback = singleSecure(AppPrefsKeys.communityConsumedCallback);
    // 'community_connection_v1' (CommunityGate.connectionStorageKey).
    // gate 파일은 import하지 않는다(계약 고정 문자열, 무거운 의존 방지).
    secureConnection = singleSecure('community_connection_v1');

    BootstrapItem prefixFamily(
      String prefix,
      bool Function(String value) valid,
    ) {
      var count = 0;
      for (final entry in all.entries) {
        if (!entry.key.startsWith(prefix)) continue;
        if (entry.value.isEmpty || !valid(entry.value)) return _malformed;
        count++;
      }
      if (count == 0) return _absent;
      return BootstrapItem(BootstrapItemState.present, {'slots': count});
    }

    secureConsentHistory = prefixFamily(
      'community_consent_history_v1:',
      (v) => validSlotObject(v),
    );
    secureSessionWait = prefixFamily(
      'community_v3_session_wait_',
      (v) => validSlotObject(v, requireScopeValue: true),
    );
    secureSessionRejected = prefixFamily(
      'community_v3_session_rejected_',
      (v) => validSlotObject(v, requireScopeValue: true),
    );
  } catch (_) {
    sessionKey = _unreadable;
    secureConsentHistory = _unreadable;
    secureSession = _unreadable;
    securePendingLogin = _unreadable;
    secureConsumedCallback = _unreadable;
    secureConnection = _unreadable;
    secureSessionWait = _unreadable;
    secureSessionRejected = _unreadable;
  }

  fileExchange = await _inspectPersonalExchange();

  // dataset 교환 묶음 합치기(community + 개인).
  datasetExchange = _combineEvidence({
    'community': datasetExchangeCommunity,
    'personal': datasetExchangePersonal,
  });

  // 계약 4.3 inventory.unclassified: 알려진 집합에 배정되지 않은 잔여가
  // 하나라도 있으면 malformed(UNKNOWN = reject), 하나도 없으면 absent.
  // 카탈로그·secure 목록 조회 실패는 unreadable이다.
  // 값은 표 이름 목록과 개수만 담는다(secure 키 이름은 개수만).
  try {
    if (!communityCatalogOk || !secureKeysOk) {
      throw const FileSystemException('목록을 읽지 못했어요.');
    }
    final unknownTables = [
      for (final t in communityTables)
        if (!_knownCommunityTables.contains(t)) t,
    ];
    final unknownMeta = [
      for (final k in communityMetaKeys)
        if (!_knownCommunityMetaKeys.contains(k) &&
            !_knownCommunityMetaPrefixes.any(k.startsWith) &&
            !isClassifiedLegacyWriterMeta(k))
          k,
    ];
    var unknownSecure = 0;
    for (final k in secureKeys) {
      if (!k.startsWith('community_')) continue;
      if (_knownSecureKeys.contains(k) || isLegacyWriterSecureKey(k)) continue;
      if (_knownSecurePrefixes.any(k.startsWith)) continue;
      unknownSecure++;
    }
    if (communityTables.any(legacyMigrationStagingTables.contains) ||
        unknownTables.isNotEmpty ||
        unknownMeta.isNotEmpty ||
        unknownSecure > 0) {
      inventoryUnclassified = BootstrapItem(BootstrapItemState.malformed, {
        'tables': unknownTables,
        'meta': unknownMeta.length,
        'secure': unknownSecure,
      });
    } else {
      inventoryUnclassified = _absent;
    }
  } catch (_) {
    inventoryUnclassified = _unreadable;
  }

  final writers = producerInventory.writers;
  final writerState = BootstrapItemState.values.byName(combineLegacyReads([
    writers.journal,
    writers.receipt,
    writers.access,
    writers.recovery,
    writers.pending,
    writers.neutral,
  ]).name);
  if (communityCatalogOk) {
    metaAccess = _withWriterEvidence(metaAccess, BootstrapItem(writerState));
  }

  final valuesForStamp = {
    'community_file': fileExists,
    'db_incarnation': dbIncarnation.values,
    'authority': authority.values,
    'preparation': preparationCount.values,
    'revoke_pending': revokePending.values,
    'denial_revision': denialRevision.values,
    'local_dataset': localDatasetId.values,
    'context': context.values,
    'shared_change_record': sharedChangeRecord.values,
    'creation_receipt': creationReceipt.values,
    'activation_trace': activationTrace.values,
    'current_generation_trace': currentGenerationTrace.values,
    'secure_consent_history': secureConsentHistory.values,
    'secure_session': secureSession.values,
    'secure_pending_login': securePendingLogin.values,
    'secure_consumed_callback': secureConsumedCallback.values,
    'secure_connection': secureConnection.values,
    'secure_session_wait': secureSessionWait.values,
    'secure_session_rejected': secureSessionRejected.values,
    'prefs_shared_access': prefsSharedAccess.values,
    'meta_access': metaAccess.values,
    'file_exchange': fileExchange.values,
    'shared_leases': sharedLeases.values,
    'dataset_exchange': datasetExchange.values,
    'inventory_unclassified': inventoryUnclassified.values,
    'personal_db': personalDb.values,
    'personal_owner': personalOwner.values,
    'personal_pending': personalPending.values,
    'personal_restart': personalRestart.values,
    'personal_phase': personalPhase.values,
    'configuration_revision': configurationRevision.values,
    'prefs_v10': prefsV10Migrated.values,
    'prefs_v11': prefsV11Initialized.values,
    'session_key': sessionKey.values,
    'close_failed': closeFailed,
  };
  final stamp = crypto.sha256
      .convert(utf8.encode(jsonEncode(valuesForStamp)))
      .toString();
  return OwnerBootstrapInspection(
    communityFileExists: fileExists,
    dbIncarnation: dbIncarnation,
    authority: authority,
    preparationCount: preparationCount,
    revokePending: revokePending,
    denialRevision: denialRevision,
    localDatasetId: localDatasetId,
    context: context,
    sharedChangeRecord: sharedChangeRecord,
    creationReceipt: creationReceipt,
    activationTrace: activationTrace,
    currentGenerationTrace: currentGenerationTrace,
    secureConsentHistory: secureConsentHistory,
    secureSession: secureSession,
    securePendingLogin: securePendingLogin,
    secureConsumedCallback: secureConsumedCallback,
    secureConnection: secureConnection,
    secureSessionWait: secureSessionWait,
    secureSessionRejected: secureSessionRejected,
    prefsSharedAccess: prefsSharedAccess,
    metaAccess: metaAccess,
    fileExchange: fileExchange,
    sharedLeases: sharedLeases,
    datasetExchange: datasetExchange,
    inventoryUnclassified: inventoryUnclassified,
    personalDb: personalDb,
    personalOwner: personalOwner,
    personalPending: personalPending,
    personalRestart: personalRestart,
    personalPhase: personalPhase,
    configurationRevision: configurationRevision,
    prefsV10Migrated: prefsV10Migrated,
    prefsV11Initialized: prefsV11Initialized,
    sessionKey: sessionKey,
    closeFailed: closeFailed,
    sourceStamp: stamp,
    producerInventory: producerInventory,
  );
}

/// 중립 초기 생성(`CommunityStore._migrate` + `writeCreationReceiptOnce`)이
/// 쓰는 meta 키 전체. 이 밖의 키가 하나라도 있으면 공유 이력으로 본다.
const _neutralCommunityMetaKeys = {
  'schema_version',
  'local_dataset_id',
  'next_revision',
  'dataset_history',
  'creation_receipt',
  'db_incarnation',
};

/// `CommunityStore` 스키마가 항상 만드는 기본 표. 하나라도 빠진 손상 DB는
/// 중립 초기 상태가 아니므로 fail-closed다.
const _requiredNeutralTables = {
  'meta',
  'context',
  'source_journal',
  'outbox',
  'leases',
};

/// `CommunityStore._migrate`가 반드시 기록하는 초기 meta 키. 하나라도 빠지면
/// 손상·다른 상태이므로 fail-closed다.
const _requiredNeutralMetaKeys = {
  'schema_version',
  'local_dataset_id',
  'next_revision',
  'dataset_history',
};

/// 중립 v2 receipt가 가질 수 있는 phase. ACTIVATING/ACTIVATED와 소문자는
/// 공유 이력이다(계약 CREATION-SCOPE §3·§4).
const _neutralCreationReceiptPhases = {'PREPARED', 'SQL_PREPARED', 'PUBLISHED'};

/// `cloud_availability:<ns>` 서버 대기 3키가 namespace마다 완전하고 형식에
/// 맞는지 판정한다. 하나라도 빠지거나 값이 틀리면 false(fail-closed)다.
bool _hasOnlyValidCloudAvailabilityWaits(Map<String, String> cloudMeta) {
  final byNamespace = <String, Set<String?>>{};
  for (final entry in cloudMeta.entries) {
    final parsed = parseCloudAvailabilityMetaKey(entry.key);
    if (parsed == null) return false;
    if (!isValidCloudAvailabilityMetaValue(entry.key, entry.value)) {
      return false;
    }
    byNamespace
        .putIfAbsent(parsed.namespace, () => <String?>{})
        .add(parsed.suffix);
  }
  for (final suffixes in byNamespace.values) {
    if (suffixes.length != 3 ||
        !suffixes.contains(null) ||
        !suffixes.contains('failures') ||
        !suffixes.contains('server_wait_v1')) {
      return false;
    }
  }
  return true;
}

/// 한 읽기 전용 snapshot 안에서 [tx]의 community DB가 중립인지 판정한다.
/// 공유 흔적·형식 위반이 하나라도 있으면 true(fail-closed)를 돌려준다.
Future<bool> _snapshotHasSharedHistory(DatabaseExecutor tx) async {
  final tables = [
    for (final row in await tx.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    ))
      row['name'] as String,
  ];
  // meta 표가 없으면 이 DB는 우리가 만든 중립 초기 상태가 아니다.
  if (!tables.contains('meta')) return true;
  for (final required in _requiredNeutralTables) {
    if (!tables.contains(required)) return true;
  }
  for (final t in tables) {
    if (t == 'android_metadata') continue;
    if (!_knownCommunityTables.contains(t) ||
        legacyMigrationStagingTables.contains(t)) {
      return true;
    }
  }
  // 모든 데이터 표가 0행이어야 한다. leases는 아래에서 따로 본다.
  for (final t in tables) {
    if (t == 'meta' || t == 'leases' || t == 'android_metadata') continue;
    final rows = await tx.rawQuery('SELECT 1 FROM "$t" LIMIT 1');
    if (rows.isNotEmpty) return true;
  }

  final leases = await readLegacyProducerLeases(tx);
  if (leases == null) return true;
  final nonCloudLeases = <Map<String, Object?>>[];
  for (final row in leases) {
    final name = row['name'];
    // 서버 대기 확인 잠금은 일시 운영 상태다. 형식이 맞는 probe 행만 중립으로
    // 허용하고, 형식이 깨졌으면 fail-closed다.
    if (name is String && isCloudAvailabilityProbeLeaseName(name)) {
      if (!isValidCloudAvailabilityProbeLease(row)) return true;
      continue;
    }
    // auth_refresh는 공유 회복 기록이다. 개인 lease(personal_sync·rebuild)만
    // 중립으로 허용하고, 그 밖의 이름·비문자열은 전부 fail-closed다.
    if (name is! String || !_isPersonalLease(name)) return true;
    nonCloudLeases.add(row);
  }
  if (_classifySharedLeases(nonCloudLeases).state !=
      BootstrapItemState.absent) {
    return true;
  }
  if ((await _readMetaAccess(tx)).state != BootstrapItemState.absent) {
    return true;
  }
  if ((await _readCommunityDatasetExchange(tx)).state !=
      BootstrapItemState.absent) {
    return true;
  }

  final rows = await tx.query('meta', columns: ['key', 'value']);
  final meta = <String, Object?>{};
  final cloudMeta = <String, String>{};
  for (final row in rows) {
    final key = row['key'];
    final value = row['value'];
    if (key is! String || value is! String) return true;
    if (_neutralCommunityMetaKeys.contains(key)) {
      meta[key] = value;
    } else if (parseCloudAvailabilityMetaKey(key) != null) {
      cloudMeta[key] = value;
    } else {
      return true;
    }
  }
  // 429/503 서버 대기 3키는 namespace마다 완전한 묶음이어야만 일시 운영 상태다.
  if (!_hasOnlyValidCloudAvailabilityWaits(cloudMeta)) return true;

  for (final required in _requiredNeutralMetaKeys) {
    if (!meta.containsKey(required)) return true;
  }
  final schema = meta['schema_version'];
  final schemaVersion = schema is String ? int.tryParse(schema) : null;
  if (schemaVersion == null ||
      schemaVersion < 1 ||
      schemaVersion > communityStoreSchemaVersion) {
    return true;
  }
  final localDataset = meta['local_dataset_id'];
  if (localDataset is! String || localDataset.isEmpty) return true;
  if (meta['next_revision'] != '1') return true;
  if (meta['dataset_history'] != '[]') return true;

  CommunityCreationReceipt? receipt;
  final rawReceipt = meta['creation_receipt'];
  if (rawReceipt is String) {
    receipt = CommunityCreationReceipt.parse(rawReceipt);
    if (receipt == null ||
        receipt.creationOperationId == null ||
        receipt.dbUuid == null ||
        !_neutralCreationReceiptPhases.contains(receipt.phase) ||
        receipt.activation != null) {
      return true;
    }
  }
  final rawIncarnation = meta['db_incarnation'];
  if (rawIncarnation != null) {
    // db_incarnation 단독(v2.7.5/D246)이나 receipt.dbUuid 불일치는 공유 이력이다.
    if (receipt == null || receipt.dbUuid != rawIncarnation) return true;
  }

  final producer = await readLegacyProducerRows(
    tx,
    meta: meta,
    leases: nonCloudLeases,
    tables: tables,
    knownMeta: (key) =>
        _knownCommunityMetaKeys.contains(key) ||
        _knownCommunityMetaPrefixes.any(key.startsWith),
    knownLease: (key) => _isPersonalLease(key) || _isSharedLease(key),
  );
  const absent = RecoveryIntakeReadStatus.absent;
  if (producer.sharedJournal != absent ||
      producer.sharedAccessEvidence != absent ||
      producer.recoveryHistory != absent ||
      producer.unclassified != absent ||
      producer.writers.journal != absent ||
      producer.writers.receipt != absent ||
      producer.writers.access != absent ||
      producer.writers.recovery != absent ||
      producer.writers.pending != absent ||
      producer.writers.neutral != absent) {
    return true;
  }
  return false;
}

/// 읽기 전용: [communityPath] 에 공유 이력·상태가 있는지 판정한다.
/// 파일이 없으면 열지도 만들지도 않고 false. 쓰기 0, 마이그레이션 0, 회전 0.
/// 읽기 오류·닫기 오류·형식 위반·알 수 없는 표/메타·비중립 항목이 하나라도
/// 있으면 true(fail-closed)다. 공유 이력이 있는 DB를 중립으로 잘못 보는
/// 경우가 0이어야 한다.
Future<bool> hasCommunityStoreSharedHistory(String communityPath) async {
  final bool exists;
  try {
    exists = await File(communityPath).exists();
  } catch (_) {
    return true;
  }
  if (!exists) return false;
  Database? db;
  var shared = true;
  try {
    db = await _openReadOnly(communityPath);
    await db.transaction((tx) async {
      await tx.execute('BEGIN');
      try {
        shared = await _snapshotHasSharedHistory(tx);
      } finally {
        await tx.execute('ROLLBACK');
      }
    });
  } catch (_) {
    shared = true;
  }
  final pending = db;
  if (pending != null) {
    try {
      await pending.close();
    } catch (_) {
      // fail-closed: 닫기 오류도 중립 증명이 아니다.
      shared = true;
    }
  }
  return shared;
}
