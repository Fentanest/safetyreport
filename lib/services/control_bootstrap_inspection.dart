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
import 'community_auth_service.dart';
import 'file_storage.dart';
import 'local_db_service.dart';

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

  bool advancedGeneration(String raw) {
    final n = int.tryParse(raw);
    return n != null && n > 0;
  }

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
    required this.secureConsentHistory,
    required this.secureSession,
    required this.securePendingLogin,
    required this.secureConsumedCallback,
    required this.secureConnection,
    required this.secureSessionWait,
    required this.secureSessionRejected,
    required this.prefsSharedAccess,
    required this.metaAccess,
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
  });

  /// 커뮤니티 파일 자체의 존재 여부. false면 커뮤니티 항목은 전부 unreadable이다.
  final bool communityFileExists;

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

  /// 최초 생성 기록(`meta.creation_receipt` + `control_creation_v1`). 값은
  /// creator·operation·created_at과 읽힌 키 이름만 담는다. 둘 다 없으면
  /// absent, 무효한 기록이 하나라도 있으면 malformed다
  /// (계약 4.3 owner.creation).
  final BootstrapItem creationReceipt;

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
    'secure_consent_history': secureConsentHistory.values,
    'secure_session': secureSession.values,
    'secure_pending_login': securePendingLogin.values,
    'secure_consumed_callback': secureConsumedCallback.values,
    'secure_connection': secureConnection.values,
    'secure_session_wait': secureSessionWait.values,
    'secure_session_rejected': secureSessionRejected.values,
    'prefs_shared_access': prefsSharedAccess.values,
    'meta_access': metaAccess.values,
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
/// [communityPath]의 파일을 읽기 전용으로 직접 연다. CommunityStore 싱글톤을
/// 거치지 않으므로 마이그레이션·lease·close에 영향을 주지 않는다.
Future<OwnerBootstrapInspection> inspectControlBootstrapSources({
  required String communityPath,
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
  var metaAccess = _unreadable;

  if (fileExists) {
    Database? db;
    try {
      db = await openDatabase(
        communityPath,
        readOnly: true,
        singleInstance: false,
      );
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

      // 계약 4.3 owner.creation: creation_receipt와 control_creation_v1 중
      // 어느 쪽이든 유효한 현행 receipt면 positive다. 둘 다 없으면 absent,
      // 무효한 기록이 하나라도 있으면 malformed, 읽기 실패는 unreadable이다.
      // control_creation_v1을 쓰는 코드는 없으므로(QUESTION Q-owner-creation-key)
      // 같은 v1 모양으로만 읽는다.
      Future<BootstrapItem> receiptItem(String key) async {
        try {
          final rows = await db!.query(
            'meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: [key],
          );
          if (rows.isEmpty) return _absent;
          final raw = rows.single['value'];
          if (raw is! String || raw.isEmpty) return _malformed;
          final receipt = CommunityCreationReceipt.parse(raw);
          if (receipt == null) return _malformed;
          return BootstrapItem(
            BootstrapItemState.present,
            {...receipt.toValues(), 'key': key},
          );
        } catch (_) {
          return _unreadable;
        }
      }

      final primaryReceipt = await receiptItem('creation_receipt');
      final secondaryReceipt = await receiptItem('control_creation_v1');
      if (primaryReceipt.state == BootstrapItemState.present) {
        creationReceipt = primaryReceipt;
      } else if (secondaryReceipt.state == BootstrapItemState.present) {
        creationReceipt = secondaryReceipt;
      } else if (primaryReceipt.state == BootstrapItemState.malformed ||
          secondaryReceipt.state == BootstrapItemState.malformed) {
        creationReceipt = _malformed;
      } else if (primaryReceipt.state == BootstrapItemState.unreadable ||
          secondaryReceipt.state == BootstrapItemState.unreadable) {
        creationReceipt = _unreadable;
      } else {
        creationReceipt = _absent;
      }

      // 계약 4.3 meta.access: community meta 6키 묶음. 값은 키별 상태만
      // 담는다(원문 없음). malformed > unreadable > present > absent 순으로
      // 합친다(부분 읽기·무효 값으로 positive를 주장하지 않는다).
      metaAccess = await _readMetaAccess(db);
    } catch (_) {
      // 파일을 열지 못하면 전부 unreadable이다(없음 아님).
    } finally {
      final pending = db;
      if (pending != null) {
        await closeQuietly(pending.close);
      }
    }
  }

  var personalDb = _unreadable;
  var personalOwner = _unreadable;
  var personalPending = _unreadable;
  var personalRestart = _unreadable;
  var personalPhase = _unreadable;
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
          pdb = await openDatabase(
            personalPath,
            readOnly: true,
            singleInstance: false,
          );
          // sync_meta 항목 하나씩 독립 판정. 조회 오류는 unreadable이지
          // absent가 아니다(catch가 null을 만들지 않는다).
          Future<BootstrapItem> syncMetaItem(
            String key, {
            bool emptyIsAbsent = false,
          }) async {
            try {
              final rows = await pdb!.query(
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
          personalPending = await syncMetaItem(
            LocalDbService.officialChangePendingKey,
          );
          // 계약 4.3 personal.pending: positive는 nonempty, neutral은 absent
          // only. 빈 문자열은 malformed다.
          if (personalPending.state == BootstrapItemState.present) {
            personalPending = (personalPending.value as String).isEmpty
                ? _malformed
                : const BootstrapItem(BootstrapItemState.present);
          }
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
        } catch (_) {
          personalOwner = _unreadable;
          personalPending = _unreadable;
          personalRestart = _unreadable;
          personalPhase = _unreadable;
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
    'secure_consent_history': secureConsentHistory.values,
    'secure_session': secureSession.values,
    'secure_pending_login': securePendingLogin.values,
    'secure_consumed_callback': secureConsumedCallback.values,
    'secure_connection': secureConnection.values,
    'secure_session_wait': secureSessionWait.values,
    'secure_session_rejected': secureSessionRejected.values,
    'prefs_shared_access': prefsSharedAccess.values,
    'meta_access': metaAccess.values,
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
    secureConsentHistory: secureConsentHistory,
    secureSession: secureSession,
    securePendingLogin: securePendingLogin,
    secureConsumedCallback: secureConsumedCallback,
    secureConnection: secureConnection,
    secureSessionWait: secureSessionWait,
    secureSessionRejected: secureSessionRejected,
    prefsSharedAccess: prefsSharedAccess,
    metaAccess: metaAccess,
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
  );
}
