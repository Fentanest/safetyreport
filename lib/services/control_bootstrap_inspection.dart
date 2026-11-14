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
  /// change_id·target_digest·remote_disposition만 담는다. 파손은 unreadable.
  final BootstrapItem sharedChangeRecord;

  /// 최초 생성 기록(`meta.creation_receipt`). 값은 creator·operation·
  /// created_at만 담는다. 행 없음이 absent, 조회 오류·형식 위반은 unreadable
  /// 이다. 없음은 "이번 creator 버전 이전 파일"의 후보 신호이지, 읽지 못한
  /// 것과 같은 값이 아니다.
  final BootstrapItem creationReceipt;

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
  /// (백업 경로는 담지 않는다). 파손은 unreadable.
  final BootstrapItem personalPhase;

  /// `native_config_generation`. 키 없음(absent)은 virgin(아직 없음)이지 0이
  /// 아니다. 잘못된 타입·음수·읽기 실패는 unreadable. 0으로 치환하지 않는다.
  final BootstrapItem configurationRevision;

  /// prefs 이주 표시의 존재 여부만.
  final BootstrapItem prefsV10Migrated;
  final BootstrapItem prefsV11Initialized;

  /// 보안 저장소 세션 키의 존재 여부만(내용은 읽어도 돌려주지 않는다).
  /// auth와 같은 저장 옵션으로 읽는다.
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

  // auth와 같은 저장 옵션(공유 상수)으로 읽는다. namespace·옵션이 다르면
  // 있는 값을 없음으로 읽는다. 내용물은 돌려주지 않고 존재 여부만 본다.
  var sessionKey = _unreadable;
  try {
    final stored = await const FlutterSecureStorage(
      aOptions: appSecureStorageOptions,
      iOptions: appIosSecureStorageOptions,
    ).read(key: CommunityAuthService.sessionKey);
    sessionKey = stored == null
        ? _absent
        : const BootstrapItem(BootstrapItemState.present);
  } catch (_) {
    sessionKey = _unreadable;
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
