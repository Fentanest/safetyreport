// 이슈 151 후속 V4 확대 Step 2 (B2 · B1-trap 1b): 채택 전 never-bound 구판 `community.db`가
// `adoptUnrecordedStore()`에서 영구 거절되는 두 사유를 로컬 읽기 전용으로 판정한다.
//
// Opus M1 (설계 3판 §2-1·§2-2·§2-4):
// 채택 전 DB에서는 새 카카오 로그인의 `_changeSession` → `AuthProductLifecycle.ensureInstalled()` →
// `adoptUnrecordedStore()`가 `producer.apply()` 및 `_storage.write(sessionKey)`보다 선행한다.
// 따라서 다음 두 상태는 「일시」가 아니라 **이 판(2.8.0)에서 풀릴 길이 없는 영구 막힘이며, 안전상 V4를 열지 않는다**:
//   1. `values[CommunityAuthService.sessionKey]` 원문이 `raw != null`이고 JSON `state == 'reauth_required'`인 경우
//      → `UnboundLegacyNotApplicable('reauth_required_permanent_block')` (토큰 갱신·새 로그인 저장 모두 불가).
//   2. `raw != null`인데 `LegacyOwnerLogin.read`가 읽지 못하는 손상/형식 이상/발급자 불일치 세션인 경우
//      → `UnboundLegacyUnknown('session_unreadable')` (fail-closed).
//
// 선행 관문: `files.exchange` / `pendingExchange`는 호출 전 `sharedHistoryRestartBlock(facts)`
// (`facts.personalChange != TransferRead.absent`)가 제안·콜드스타트 양쪽에서 이미 차단한다.
// `personal.member`(`LocalDbService.kakaoMemberMetaKey`)는 v2.7.5 DB에 없을 수 있으므로 차단 조건에 쓰지 않는다(Opus N3).
import 'dart:convert';
import 'dart:io' show File;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show Database, openReadOnlyDatabase;

import '../community/auth/official_account_change_completion.dart'
    show officialAccountChangeCompletionKey;
import '../community/auth/same_account_resolution.dart'
    show sameAccountResolutionKey;
import '../community/campaign/control/control_recovery_types.dart'
    show RecoveryIntakeReadStatus;
import '../community/campaign/control/legacy_adoption_intake.dart'
    show classifyLegacyContextRow;
import '../community/campaign/control/legacy_owner_scope.dart'
    show LegacyOwnerLogin, isLegacyKakaoMember, readLegacyOwnerScope;
import '../community/gate/gate_state.dart' show datasetKeyForOfficialId;
import '../community/reconfirmation/reconfirmation_record.dart'
    show reconfirmationFenceKey;
import 'app_prefs_keys.dart';
import 'community_auth_config.dart';
import 'community_auth_service.dart';
import 'local_db_service.dart' show LocalDbService;
import 'local_owner/direct_kakao_owner.dart';
import 'shared_history_upload_obligations.dart'
    show openSharedHistorySnapshotReadOnly;
import 'sharing_restart_request.dart' show UnboundLegacySourceReason;

sealed class UnboundLegacyVerdict {
  const UnboundLegacyVerdict();
}

final class UnboundLegacyPermanent extends UnboundLegacyVerdict {
  const UnboundLegacyPermanent(this.reason);
  final UnboundLegacySourceReason reason;
}

final class UnboundLegacyNotApplicable extends UnboundLegacyVerdict {
  const UnboundLegacyNotApplicable(this.reason);
  final String reason;
}

final class UnboundLegacyUnknown extends UnboundLegacyVerdict {
  const UnboundLegacyUnknown(this.reason);
  final String reason;
}

/// 개인(안전신고) DB의 주인 카카오 회원번호(`sync_meta.kakao_member_id`)를 읽기
/// 전용으로 읽는다(A-2). 개인 DB 파일이 없으면 만들지 않고 `null`을 돌려준다.
///
/// 콜드 스타트의 `LocalDbService._db` 싱글톤은 절대 열지 않는다. 파일만 있으면
/// `openReadOnlyDatabase(singleInstance: false)`로 읽기 전용·비싱글톤으로 열어
/// `_withSharedHistoryWriterFence`의 개인 DB 교환/대기와 충돌하지 않는다.
/// 값이 있는데 카카오 회원번호 형식이 아니면(손상) `FormatException`으로
/// fail-closed 한다.
Future<String?> readPersonalKakaoMemberForRestart({
  String? personalDbPath,
}) async {
  final path = personalDbPath ?? await LocalDbService.getDbPath();
  if (!await File(path).exists()) return null;
  final db = await openReadOnlyDatabase(path, singleInstance: false);
  try {
    final hasTable = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='sync_meta' LIMIT 1",
    );
    if (hasTable.isEmpty) return null;
    final rows = await db.query(
      'sync_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [LocalDbService.kakaoMemberMetaKey],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['value'];
    if (value is String && isLegacyKakaoMember(value)) return value;
    throw const FormatException('personal_member_malformed');
  } finally {
    await db.close();
  }
}

/// OWNER가 만든 개인 읽기 전용 `community.db` 스냅샷과 로컬 저장소를 판독해
/// 채택 전 구판 저장소가 두 영구 거절 사유 중 하나에 해당하는지 판정한다(서버 호출 0회).
Future<UnboundLegacyVerdict> classifyUnboundLegacyUnadoptable({
  required String snapshotPath,
  required FlutterSecureStorage secure,
  required SharedPreferences prefs,
  CommunityAuthConfig? authConfig,
  String? personalMember,
  Future<String?> Function()? readPersonalMember,
}) async {
  // 1. 보안 저장소 및 SharedPreferences 읽기.
  final Map<String, String> values;
  try {
    await prefs.reload();
    values = await secure.readAll();
  } catch (_) {
    return const UnboundLegacyUnknown('storage_read_failed');
  }
  if (prefs.getKeys().isEmpty) {
    return const UnboundLegacyUnknown('prefs_empty');
  }

  // 2. DirectKakaoOwner / standaloneUsername 형식·일치 검증.
  final Object? prefsDirect = prefs.get(DirectKakaoOwner.prefsMemberIdKey);
  final ({String member, String nonce})? direct;
  try {
    direct = DirectKakaoOwner.acceptedMarker(values);
  } on FormatException {
    return const UnboundLegacyUnknown('direct_marker_malformed');
  }
  final Object? username = prefs.get(AppPrefsKeys.standaloneUsername);
  if ((prefsDirect != null && !isLegacyKakaoMember(prefsDirect)) ||
      (direct != null && prefsDirect != null && direct.member != prefsDirect) ||
      (username != null && username is! String)) {
    return const UnboundLegacyUnknown('owner_prefs_malformed');
  }

  // 3. 일시 상태 차단(notApplicable).
  if (prefs.get(AppPrefsKeys.communityOwnerQuarantined) == true) {
    return const UnboundLegacyNotApplicable('community_owner_quarantined');
  }
  if (DirectKakaoOwner.hasPreparedMarker(values)) {
    return const UnboundLegacyNotApplicable('direct_owner_change_prepared');
  }
  if (CommunityAuthService.pendingLoginBlocksLegacyAdoption(
    values[AppPrefsKeys.communityPendingLogin],
  )) {
    return const UnboundLegacyNotApplicable('pending_login_in_progress');
  }
  if (username == null || (username as String).trim().isEmpty) {
    return const UnboundLegacyNotApplicable('official_account_absent');
  }

  // 4. 세션 원문 검사 (Opus N1 · M1).
  // `reauth_required`와 읽을 수 없는 손상 세션(`raw != null`)은 일시가 아니라
  // 이 판(2.8.0)에서 풀릴 길이 없는 영구 막힘이며, 안전상 V4를 열지 않는다.
  final effectiveConfig =
      authConfig ??
      CommunityAuthService.configuredProvider?.config ??
      CommunityAuthConfig.fromEnvironment;
  final String? raw = values[CommunityAuthService.sessionKey];
  LegacyOwnerLogin? login;
  if (raw != null) {
    login = LegacyOwnerLogin.read(raw, effectiveConfig);
    if (login == null) {
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return const UnboundLegacyUnknown('session_unreadable');
      }
      if (decoded is Map && decoded['state'] == 'reauth_required') {
        return const UnboundLegacyNotApplicable(
          'reauth_required_permanent_block',
        );
      }
      return const UnboundLegacyUnknown('session_unreadable');
    }
    if (login.tag == null) {
      return const UnboundLegacyNotApplicable('legacy_session_without_tag');
    }
  }

  // 5. snapshotPath SQLite 읽기 전용 오픈 및 사유 1 / 사유 2 판정.
  Database? db;
  try {
    // shared_history_upload_obligations.dart:91과 같은 이유로 OWNER 읽기 전용
    // 스냅샷은 community fence를 거치지 않고 공용 헬퍼
    // `openSharedHistorySnapshotReadOnly`를 통해 연다. 이 스냅샷은 격리 대상
    // 원본이 아니라 OWNER가 만든 개인 사본이다.
    db = await openSharedHistorySnapshotReadOnly(snapshotPath);
    final tables = <String>{
      for (final row in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
      ))
        if (row['name'] is String) row['name'] as String,
    };
    if (!tables.contains('meta')) {
      return const UnboundLegacyUnknown('meta_table_missing');
    }
    final metaRows = await db.query(
      'meta',
      columns: ['key', 'value'],
      where: 'key IN (?, ?, ?, ?)',
      whereArgs: [
        'db_incarnation',
        sameAccountResolutionKey,
        officialAccountChangeCompletionKey,
        reconfirmationFenceKey,
      ],
    );
    final meta = <String, Object?>{};
    for (final row in metaRows) {
      final key = row['key'];
      if (key is! String) {
        return const UnboundLegacyUnknown('meta_key_invalid');
      }
      meta[key] = row['value'];
    }
    if (meta.containsKey(sameAccountResolutionKey) ||
        meta.containsKey(officialAccountChangeCompletionKey) ||
        meta.containsKey(reconfirmationFenceKey)) {
      return const UnboundLegacyNotApplicable('reconfirmation_recovery_present');
    }

    final authRows = tables.contains('auth_authority')
        ? await db.rawQuery('SELECT * FROM auth_authority')
        : const <Map<String, Object?>>[];
    if (authRows.length > 1) {
      return const UnboundLegacyUnknown('auth_authority_multiple_rows');
    }
    if (authRows.length == 1) {
      // 사유 1 분기 (auth_authority 정상 1행).
      final row = authRows.single;
      final incarnation = meta['db_incarnation'];
      final authGeneration = row['auth_generation'];
      final ownerId = row['owner_id'];
      final loginInstance = row['login_instance'];
      final validRow =
          row['id'] == 1 &&
          row['format_version'] == 1 &&
          authGeneration is int &&
          authGeneration >= 1 &&
          row['phase'] == 'stable' &&
          row['pending_op_id'] == null &&
          ownerId is String &&
          ownerId.isNotEmpty &&
          loginInstance is String &&
          loginInstance.isNotEmpty &&
          incarnation is String &&
          incarnation.isNotEmpty &&
          row['db_incarnation'] == incarnation;
      if (!validRow) {
        return const UnboundLegacyUnknown('auth_authority_invalid');
      }
      if (login != null && login.tag != null && loginInstance == login.tag) {
        if (ownerId == login.owner) {
          return const UnboundLegacyNotApplicable('same_phone_active_session');
        }
        // Neon ④: login_instance 일치·owner_id 불일치는 불일치/손상 DB → fail-closed.
        return const UnboundLegacyUnknown('authority_owner_mismatch');
      }
      // raw == null 또는 login.tag != row['login_instance'].
      // 사유 1에서는 DirectKakaoOwner 유무와 무관하게 채택 불가(설계 3판 §2-1).
      return const UnboundLegacyPermanent(
        UnboundLegacySourceReason.permanentAuthorityInstanceLost,
      );
    }

    // 사유 2 분기 (auth_authority 0행 또는 테이블 부재).
    //
    // 설계 3판 §2-2 정정: 원칙은 「로그인해도 채택이 실제로 거절되는 경우에만
    // V4(영구 거절)」다. DirectKakaoOwner 부재는 영구 상태가 아니다 — 이 화면의
    // 「카카오로 로그인」이 채택보다 먼저 DirectKakaoOwner를 기록하므로, 흔적이
    // 지금 계정과 맞으면 V4를 열지 않고 로그인 후 정상 채택으로 둔다. 정본
    // readLegacyOwnerScope로 지금 dataset 기준 충돌만 영구 거절로 판정한다.
    if (!tables.contains('context')) {
      return const UnboundLegacyUnknown('context_table_missing');
    }
    final contextRows = await db.rawQuery('SELECT * FROM context');
    if (contextRows.length > 1) {
      // Opus N4(e): CHECK (id = 1) 스키마 위반 손상 DB → fail-closed.
      return const UnboundLegacyUnknown('context_multiple_rows');
    }
    if (contextRows.length == 1 &&
        classifyLegacyContextRow(contextRows.single) ==
            RecoveryIntakeReadStatus.unreadable) {
      return const UnboundLegacyUnknown('context_columns_missing');
    }
    if (!tables.contains('source_journal')) {
      return const UnboundLegacyUnknown('source_journal_table_missing');
    }
    final dataset = datasetKeyForOfficialId(username);
    try {
      await readLegacyOwnerScope(
        db,
        login: login,
        dataset: dataset,
        requirePositive: false,
        bindLegacyLogin: false,
      );
      if (login != null) {
        String? resolvedPersonalMember = personalMember;
        if (resolvedPersonalMember == null && readPersonalMember != null) {
          try {
            resolvedPersonalMember = await readPersonalMember();
          } catch (_) {
            // 개인 DB 주인을 읽지 못하면 채택 여부를 판정할 수 없다(fail-closed).
            return const UnboundLegacyUnknown('personal_member_unreadable');
          }
        }
        if ((direct != null && login.member != direct.member) ||
            (prefsDirect != null && login.member != prefsDirect) ||
            (resolvedPersonalMember != null &&
                login.member != resolvedPersonalMember)) {
          return const UnboundLegacyPermanent(
            UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
          );
        }
      }
      // 로그인(또는 재인증)하면 정상 채택될 수 있다 → V4를 열지 않는다.
      return const UnboundLegacyNotApplicable('adoptable_after_kakao_login');
    } on FormatException catch (e) {
      if (e.message == 'legacy_scope_conflict' ||
          e.message == 'legacy_scope_pending') {
        // 실제 dataset/fingerprint/project 충돌(`legacy_scope_conflict`)과
        // 채택이 확정 거절되는 pending(`legacy_scope_pending`)은 로그인해도
        // 채택이 영구 거절된다. 재확인 3키는 바로 위 재확인 검사에서 이미
        // 걸러졌고 `deletion_pending:*`은 sharedHistoryRestartBlock이 판정 전에
        // 막으므로, 여기 도달하는 pending은 `revoke_pending`(C4 선행 의무)뿐이다.
        // Permanent로 넘겨 뒤따르는 의무 판독(shared_history_upload_obligations.dart
        // :1311의 revoke_pending → outstanding)이 V4를 막고 C4 안내를 보이게 한다.
        return const UnboundLegacyPermanent(
          UnboundLegacySourceReason.permanentPreAuthorityTraceUnadoptable,
        );
      }
      // 그 밖(형식 이상·손상 DB)은 fail-closed.
      return UnboundLegacyUnknown(e.message);
    }
  } catch (_) {
    return const UnboundLegacyUnknown('snapshot_read_failed');
  } finally {
    if (db != null) {
      try {
        await db.close();
      } catch (_) {}
    }
  }
}
