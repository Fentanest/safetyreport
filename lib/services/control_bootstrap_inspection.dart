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
// - "신규 증명"은 기존 기록에 없다(아래 B1 기록). 이 API는 관찰값만 준다.
//   신규 추정은 CONTROL이 하지 않고 Unknown으로 둔다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'app_prefs_keys.dart';
import 'community_auth_service.dart';
import 'file_storage.dart';
import 'local_db_service.dart';

/// 한 항목의 읽기 결과. 값(value)은 있을 때만 채운다.
enum BootstrapItemState { present, absent, unreadable }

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
    required this.personalDb,
    required this.personalOwner,
    required this.personalPending,
    required this.personalPhase,
    required this.configurationRevision,
    required this.prefsV10Migrated,
    required this.prefsV11Initialized,
    required this.sessionKey,
    required this.sourceStamp,
  });

  /// 커뮤니티 파일 자체의 존재. false면 아래 커뮤니티 항목은 전부 unreadable이다.
  final bool communityFileExists;

  /// `meta.db_incarnation` 원값. 없으면 absent(부트스트랩 전), 읽기 실패면 unreadable.
  final BootstrapItem dbIncarnation;

  /// `auth_authority` 1행. 값은 phase·generation·owner/login 유무만 담는다.
  final BootstrapItem authority;

  /// `auth_transition_preparation` 행 수(0도 present).
  final BootstrapItem preparationCount;

  /// `meta.revoke_pending` 원값(없으면 absent).
  final BootstrapItem revokePending;

  /// `meta.access_denial_revision_v1` 원값(없으면 absent).
  final BootstrapItem denialRevision;

  /// `meta.local_dataset_id` 원값.
  final BootstrapItem localDatasetId;

  /// `context` 1행. 값은 state만 담는다.
  final BootstrapItem context;

  /// 공유 변경 기록(`official_account_change_shared_scope_v1`). 값은
  /// change_id·target_digest·remote_disposition만 담는다(원격 의무 식별용).
  final BootstrapItem sharedChangeRecord;

  /// 개인 DB. 값은 path·identity만 담는다(내용·주인 번호는 담지 않는다).
  final BootstrapItem personalDb;

  /// 개인 DB 주인의 존재 여부만. 값은 담지 않는다.
  final BootstrapItem personalOwner;

  /// 계정 변경 pending 키의 존재 여부만.
  final BootstrapItem personalPending;

  /// 개인 phase. 값은 stage·remote_disposition·operation/target 유무만 담는다
  /// (백업 경로는 담지 않는다). 파손은 unreadable.
  final BootstrapItem personalPhase;

  /// `native_config_generation`. 키 없음(absent)은 virgin(아직 없음)이지 0이
  /// 아니다. 타입·음수·읽기 실패는 unreadable. 0으로 치환하지 않는다.
  final BootstrapItem configurationRevision;

  /// prefs 이주 표시의 존재 여부만.
  final BootstrapItem prefsV10Migrated;
  final BootstrapItem prefsV11Initialized;

  /// 보안 저장소 세션 키의 존재 여부만(내용은 읽어도 돌려주지 않는다).
  final BootstrapItem sessionKey;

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
    'personal_db': personalDb.values,
    'personal_owner': personalOwner.values,
    'personal_pending': personalPending.values,
    'personal_phase': personalPhase.values,
    'configuration_revision': configurationRevision.values,
    'prefs_v10': prefsV10Migrated.values,
    'prefs_v11': prefsV11Initialized.values,
    'session_key': sessionKey.values,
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
  BootstrapItem unreadable() =>
      const BootstrapItem(BootstrapItemState.unreadable);
  BootstrapItem absent() => const BootstrapItem(BootstrapItemState.absent);
  BootstrapItem present([Object? value]) =>
      BootstrapItem(BootstrapItemState.present, value);

  final fileExists = File(communityPath).existsSync();
  var dbIncarnation = unreadable();
  var authority = unreadable();
  var preparationCount = unreadable();
  var revokePending = unreadable();
  var denialRevision = unreadable();
  var localDatasetId = unreadable();
  var context = unreadable();
  var sharedChangeRecord = unreadable();

  if (fileExists) {
    Database? db;
    try {
      db = await openDatabase(communityPath, readOnly: true, singleInstance: false);
      Future<String?> meta(String key) async {
        final rows = await db!.query(
          'meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: [key],
        );
        if (rows.isEmpty) return null;
        final v = rows.single['value'];
        return v is String ? v : null;
      }

      final incarnation = await meta('db_incarnation');
      dbIncarnation = incarnation == null || incarnation.isEmpty
          ? absent()
          : present(incarnation);

      Future<bool> tableExists(String name) async {
        final rows = await db!.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
          [name],
        );
        return rows.isNotEmpty;
      }

      if (await tableExists('auth_authority')) {
        final rows = await db.query('auth_authority', where: 'id = 1');
        if (rows.isEmpty) {
          authority = absent();
        } else {
          final row = rows.single;
          authority = present({
            'phase': row['phase'],
            'generation': row['auth_generation'],
            'has_owner': row['owner_id'] is String &&
                (row['owner_id'] as String).isNotEmpty,
            'has_login': row['login_instance'] is String &&
                (row['login_instance'] as String).isNotEmpty,
            'has_pending': row['pending_op_id'] != null,
          });
        }
      } else {
        authority = absent();
      }

      if (await tableExists('auth_transition_preparation')) {
        final rows = await db.query('auth_transition_preparation');
        preparationCount = present(rows.length);
      } else {
        preparationCount = absent();
      }

      final revoke = await meta('revoke_pending');
      revokePending = revoke == null ? absent() : present(revoke);
      final denial = await meta('access_denial_revision_v1');
      denialRevision = denial == null ? absent() : present(denial);
      final dataset = await meta('local_dataset_id');
      localDatasetId = dataset == null ? absent() : present(dataset);

      if (await tableExists('context')) {
        final rows = await db.query('context', where: 'id = 1');
        context = rows.isEmpty
            ? absent()
            : present({'state': rows.single['state']});
      } else {
        context = absent();
      }

      const recordKey = 'official_account_change_shared_scope_v1';
      final recordRaw = await meta(recordKey);
      if (recordRaw == null) {
        sharedChangeRecord = absent();
      } else {
        try {
          final record = jsonDecode(recordRaw) as Map;
          sharedChangeRecord = present({
            'change_id': record['change_id'],
            'target_digest': record['target_digest'],
            'remote_disposition': record['remote_disposition'],
          });
        } catch (_) {
          sharedChangeRecord = unreadable();
        }
      }
    } catch (_) {
      dbIncarnation = unreadable();
      authority = unreadable();
      preparationCount = unreadable();
      revokePending = unreadable();
      denialRevision = unreadable();
      localDatasetId = unreadable();
      context = unreadable();
      sharedChangeRecord = unreadable();
    } finally {
      try {
        await db?.close();
      } catch (_) {}
    }
  }

  var personalDb = unreadable();
  var personalOwner = unreadable();
  var personalPending = unreadable();
  var personalPhase = unreadable();
  try {
    final personalPath = await LocalDbService.getDbPath();
    final personalFile = File(personalPath);
    if (!personalFile.existsSync()) {
      personalDb = absent();
    } else {
      String? identity;
      try {
        identity = await DatabaseFiles.identity(personalFile);
      } catch (_) {
        identity = null;
      }
      if (identity == null) {
        personalDb = unreadable();
      } else {
        personalDb = present({'path': personalPath, 'identity': identity});
      }
      Database? pdb;
      try {
        pdb = await openDatabase(
          personalPath,
          readOnly: true,
          singleInstance: false,
        );
        Future<String?> syncMeta(String key) async {
          try {
            final rows = await pdb!.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: [key],
            );
            if (rows.isEmpty) return null;
            final v = rows.single['value'];
            return v is String ? v : null;
          } catch (_) {
            return null;
          }
        }

        final owner = await syncMeta(LocalDbService.kakaoMemberMetaKey);
        personalOwner = owner == null || owner.isEmpty
            ? absent()
            : const BootstrapItem(BootstrapItemState.present);
        final pending =
            await syncMeta(LocalDbService.officialChangePendingKey);
        personalPending = pending == null ? absent() : present(pending);
        final phaseRaw =
            await syncMeta(LocalDbService.officialChangePhaseKey);
        if (phaseRaw == null) {
          personalPhase = absent();
        } else {
          try {
            final phase = jsonDecode(phaseRaw) as Map;
            personalPhase = present({
              'stage': phase['stage'],
              'remote_disposition': phase['remote_disposition'],
              'has_operation': phase['operation_id'] is String,
              'has_target': phase['target'] is String,
              'has_fence_change': phase['fence_change_id'] is String,
            });
          } catch (_) {
            personalPhase = unreadable();
          }
        }
      } catch (_) {
        if (personalDb.state == BootstrapItemState.unreadable) {
          // identity도 못 읽으면 전부 unreadable 유지.
        } else {
          personalOwner = unreadable();
          personalPending = unreadable();
          personalPhase = unreadable();
        }
      } finally {
        try {
          await pdb?.close();
        } catch (_) {}
      }
    }
  } catch (_) {
    personalDb = unreadable();
    personalOwner = unreadable();
    personalPending = unreadable();
    personalPhase = unreadable();
  }

  var configurationRevision = unreadable();
  var prefsV10Migrated = unreadable();
  var prefsV11Initialized = unreadable();
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    try {
      final stored = prefs.getInt('native_config_generation');
      if (stored == null) {
        configurationRevision = prefs.containsKey('native_config_generation')
            ? unreadable()
            : absent();
      } else if (stored < 0) {
        configurationRevision = unreadable();
      } else {
        configurationRevision = present(stored);
      }
    } catch (_) {
      configurationRevision = unreadable();
    }
    prefsV10Migrated = prefs.containsKey(AppPrefsKeys.secureStorageV10Migrated)
        ? present()
        : absent();
    prefsV11Initialized =
        prefs.containsKey(AppPrefsKeys.secureStorageV11Initialized)
            ? present()
            : absent();
  } catch (_) {
    configurationRevision = unreadable();
    prefsV10Migrated = unreadable();
    prefsV11Initialized = unreadable();
  }

  var sessionKey = unreadable();
  try {
    final stored = await const FlutterSecureStorage().read(
      key: CommunityAuthService.sessionKey,
    );
    sessionKey = stored == null ? absent() : present();
  } catch (_) {
    sessionKey = unreadable();
  }

  final inspection = OwnerBootstrapInspection(
    communityFileExists: fileExists,
    dbIncarnation: dbIncarnation,
    authority: authority,
    preparationCount: preparationCount,
    revokePending: revokePending,
    denialRevision: denialRevision,
    localDatasetId: localDatasetId,
    context: context,
    sharedChangeRecord: sharedChangeRecord,
    personalDb: personalDb,
    personalOwner: personalOwner,
    personalPending: personalPending,
    personalPhase: personalPhase,
    configurationRevision: configurationRevision,
    prefsV10Migrated: prefsV10Migrated,
    prefsV11Initialized: prefsV11Initialized,
    sessionKey: sessionKey,
    sourceStamp: '',
  );
  final stamp = crypto.sha256
      .convert(utf8.encode(jsonEncode(inspection.values)))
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
    personalDb: personalDb,
    personalOwner: personalOwner,
    personalPending: personalPending,
    personalPhase: personalPhase,
    configurationRevision: configurationRevision,
    prefsV10Migrated: prefsV10Migrated,
    prefsV11Initialized: prefsV11Initialized,
    sessionKey: sessionKey,
    sourceStamp: stamp,
  );
}
