import 'file_storage.dart';
import 'app_storage_scope.dart';
import '../community/auth/auth_commit_fence.dart';
import '../community/auth/shared_scope_assessment.dart';
import '../models/report_sort.dart';
import 'report_sort_store.dart';
import 'law_values.dart';
import 'sqlite_connection.dart';
import '../models/report_filter.dart';
import '../models/report_coordinates.dart';
import 'report_query.dart';
import 'report_display_search.dart';
import 'report_filter_spec.dart';
import 'performance_trace.dart';
import 'app_prefs_keys.dart';
import 'database_snapshot.dart';
import 'db_export_diagnostics.dart';
import 'community_auth_service.dart';
import 'local_owner/direct_kakao_owner.dart';
import 'local_owner/local_owner_identity.dart';
import 'sync_operation_admission.dart';
import 'orphan_db_recovery.dart' show OwnerHelperPortServer;
// The pinned helper's request client (third_party/sqflite_common_ffi, SR patch P8).
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;
import '../community/diagnostics/runtime_diagnostics.dart';
import 'package:crypto/crypto.dart' as crypto;
import '../models/editor_schema.dart';
import '../models/rating_lookup.dart';
import '../storage/schema_utils.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate' show SendPort;

import 'package:flutter/foundation.dart'
    show visibleForTesting, listEquals, mapEquals;
import 'package:path/path.dart';
import 'package:safetyreport/services/fine_estimate.dart' as fine_estimate;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../community/capture/community_capture.dart' show CaptureResult, PersonalCaptureCommitWitness, personalCaptureCommitKey;
import '../community/community_store.dart';
import '../models/report.dart';
import 'agency_registry.dart';
import 'app_storage_paths.dart';
import 'duplicate_projection_service.dart';
import 'geocode_utils.dart';
import 'map_pin_basis.dart' as pin_rules;
import 'local_database_exchange.dart';
import 'attachment_policy.dart';
import 'photo_capture_time.dart';
import 'plate_group_sql.dart';

import 'standalone_parser.dart';
import 'raw_detail.dart';
import 'db_optimize_state.dart';
import 'report_category.dart' as report_category;
import 'report_policy.dart';

part 'local_statistics.dart';
part 'official_account_change.dart';

/// registry 현행 기관 표시(확인된 1:1 승계만). 스냅샷 미로드·미확정이면
/// 원문으로 폴백한다 — PC `_apply_registry_agency_display` 와 같은 규칙.
/// [code] 는 원문 기관코드(TEXT·nullable), [raw] 는 원문 기관명이다.
String registryDisplayAgency(Object? code, String raw) {
  final trimmed = raw.trim();
  final resolved = AgencyRegistry.displayCurrentAgencyOrNull(
    code?.toString(),
    trimmed,
  );
  if (resolved != null && resolved.trim().isNotEmpty) return resolved;
  return trimmed;
}

/// 변경 알림 Map(서버 `crawl_changes`·앱 `SyncEngine.reportToChangeMap`)의 표시용 기관명.
/// 원문 `처리기관`+`처리기관코드`를 registry 로 풀고([registryDisplayAgency] — 목록·통계와 같은 규칙),
/// 못 풀면 PC 서버가 함께 보낸 `agency_name_current`(2026-10-18 추가), 그것도 없으면 원문.
/// Map 의 원문 값은 바꾸지 않는다(표시 전용).
String changeMapAgencyDisplay(Map<dynamic, dynamic> r) {
  final raw = (r['처리기관'] ?? '').toString().trim();
  final shown = registryDisplayAgency(r['처리기관코드'], raw);
  if (shown != raw) return shown;
  final current = (r['agency_name_current'] ?? '').toString().trim();
  return current.isNotEmpty ? current : shown;
}

/// registry 현행 표시 + 통계 키. 스냅샷 미로드면 (원문 표시, src 키)로
/// 폴백한다 — PC `_apply_registry_agency_display` 와 같은 규칙(키 포함).
/// 미확정도 항상 값을 낸다(호출자가 비어 제외 판단).
({String display, String key}) registryKeyedAgency(Object? code, String raw) {
  final trimmed = raw.trim();
  final codeText = code?.toString().trim();
  final c = (codeText == null || codeText.isEmpty) ? null : codeText;
  final keyed = AgencyRegistry.resolveKeyedAgencyOrNull(c, trimmed);
  if (keyed != null && keyed.key.isNotEmpty) return keyed;
  return (display: trimmed, key: 'src:${c ?? '-'}:$trimmed');
}

/// 서버 DB 컬럼명(한국어)과 동일한 스키마 사용.
/// mobile-only 추가 컬럼: category, entry_value, synced_at
/// raw payload 는 report_raw 사이드카 테이블에 저장한다.
/// 동기화·지도 좌표 변환 중이라 백업·복원을 거절할 때. 메시지는 그대로 화면에 보인다.
class DbBusyException implements Exception {
  DbBusyException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 가져올 DB 의 모르는 열에 값이 있어 교체하지 않았을 때(감사 SOL-02). 메시지는 그대로 화면에 보인다.
class UnknownColumnsException implements Exception {
  UnknownColumnsException(this.columns);
  final List<String> columns;

  @override
  String toString() =>
      '이 앱이 모르는 열(${columns.join(', ')})에 값이 있어 가져오지 않았어요. 그대로 가져오면 그 값이 사라져요. '
      '앱을 최신 버전으로 업데이트한 뒤 다시 시도해 주세요.';
}

/// 지원 범위를 벗어난 버전 DB(2026-10-17 명세 2절: 모바일 17~18, 서버 6~7은 올려서 받는다).
/// 가져오기·복원은 이 오류로 멈추고(무엇이든 바꾸기 전에), 앱의 기존 DB 는 [LocalDbService.resetLegacyDatabase] 가 백업 뒤 비운다.
/// 서버 core/storage/exchange.py 의 LegacyDatabaseRefused 와 같은 규칙·문구.
/// 다른 카카오 계정의 DB(또는 주인을 모르는 DB) — 가져오지 않는다(PC account_data.ForeignDatabaseRefused 와 같은 규칙).
class ForeignDatabaseException implements Exception {
  ForeignDatabaseException(this.message);
  final String message;

  @override
  String toString() => message;
}

class LegacyDatabaseException implements Exception {
  LegacyDatabaseException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// DB 최적화 재파싱에서 그 신고를 건너뛰라는 신호(사유 문자열을 담는다, 서버 _ReparseSkipped 와 같음).
class ReparseSkipped implements Exception {
  ReparseSkipped([this.reason = 'skipped']);
  final String reason;

  @override
  String toString() => reason;
}

/// DB 최적화 재파싱 저장 직전 재확인(명세 7-4)에서 다른 엔진이 그사이 같은 행을
/// 저장했음을 알리는 신호. 덮지 않고 다음 회차로 넘긴다(시도 횟수 증가 없음).
class ReparseConflict implements Exception {
  ReparseConflict([this.reason = 'row_changed']);
  final String reason;

  @override
  String toString() => reason;
}

class LocalDbService {
  static Database? _db;
  static Future<Database>? _initFuture;
  static const playReviewDemoUsername = 'demo';
  static const playReviewDemoPassword = 'demo';
  static const playReviewDemoPhone = 'demo';

  static bool isPlayReviewDemoLogin({
    required String username,
    required String password,
    required String rawPhone,
  }) {
    return username == playReviewDemoUsername &&
        password == playReviewDemoPassword &&
        (rawPhone.isEmpty || rawPhone == playReviewDemoPhone);
  }

  static Future<Database> get db async {
    if (_fileOp != null) await _waitForFileOp();
    if (_db != null) return _db!;
    final pending = _initFuture ??= _open();
    try {
      final opened = await pending;
      if (identical(_initFuture, pending)) _db = opened;
      return opened;
    } catch (e) {
      // A failed open is never cached: the next access (e.g. one retry) opens again.
      if (identical(_initFuture, pending)) {
        _initFuture = null;
        RuntimeDiagnostics.localDb('open', e);
      }
      rethrow;
    }
  }

  /// 데모 계정(심사용)은 별도 파일을 쓴다(결정 D-7, M-24). 원천은 설정 키 standaloneDemoMode.
  /// 모드를 바꾸는 쪽은 [closeDb] 를 불러 다음 접근 때 맞는 파일이 열리게 한다.
  /// 다른 서비스가 reports 를 직접 고친 뒤 부른다(화면 캐시 비우기 — M-5).
  static void invalidateCaches() => _invalidateProjectRowsCache();

  /// 데모 계정(심사용) DB 파일 이름.
  static const demoDbFileName = 'standalone_reports_demo.db';

  static Future<String> getDbPath() async {
    final dbPath = await getDatabasesPath();
    final prefs = await SharedPreferences.getInstance();
    final demo =
        Zone.current[_realDatabaseKey] != true &&
        (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false);
    return join(dbPath, demo ? demoDbFileName : 'standalone_reports.db');
  }

  // ── 공유 연결과 백그라운드 작업 (M-25) ──────────────────────────────────
  // 동기화·자동 동기화·지오코딩 백필은 공유 연결로 오래 쓴다. 예전엔 백업·복원·데모 전환·로그아웃이
  // 그 사이 연결을 닫아 진행 중인 쓰기가 "database is closed" 로 깨졌다.
  static int _backgroundWork = 0;
  static Completer<void>? _backgroundIdle;
  static bool _closeRequested = false;
  static const _backgroundZoneKey = #srLocalDbBackgroundWork;

  /// 공유 연결을 오래 쓰는 작업을 감싼다. [closeDb] 는 이 작업들이 끝날 때까지 기다린다.
  static Future<T> runBackgroundWork<T>(Future<T> Function() body) async {
    // 파일 교체 중에는 시작하지 않는다. 잠금이 없으면 기다리지 않고 바로 센다 —
    // 여기서 한 번이라도 넘기면 그 틈에 closeDb 가 "작업 없음"으로 보고 닫는다.
    if (_fileOp != null) await _waitForFileOp();
    _backgroundWork++;
    try {
      return await runZoned(body, zoneValues: {_backgroundZoneKey: true});
    } finally {
      _backgroundWork--;
      if (_backgroundWork == 0) {
        _backgroundIdle?.complete();
        _backgroundIdle = null;
      }
    }
  }

  static bool get hasBackgroundWork => _backgroundWork > 0;

  /// 연결을 닫으려고 기다리는 중. 백그라운드 작업은 다음 확인 지점에서 멈춘다(지오코딩은 대기 상태로 넘김).
  static bool get closeRequested => _closeRequested;

  /// 사용자가 누른 파일 교체(백업·복원·서버 DB 가져오기)는 작업 중이면 거절한다 — 서버 복원의 409 와 같음.
  static void _refuseDuringBackgroundWork(String action) {
    if (_backgroundWork > 0) {
      throw DbBusyException(
        '동기화, 신고 내역 다시 불러오기, 지도 위치 변환 중 하나가 진행 중이라 $action 할 수 없어요. 끝난 뒤 다시 시도해 주세요.',
      );
    }
  }

  // ── DB 파일 복사·교체 중 잠금 (G11-4) ─────────────────────────────────
  // 백업·복원이 파일을 복사·교체하는 동안 화면·스케줄러가 [db] 로 연결을 다시 열면 교체되는 파일 위에 연결이 생긴다.
  // 그 사이 [db]·[runBackgroundWork] 는 끝날 때까지 기다린다. 파일 작업 자신(zone)은 통과.
  static Completer<void>? _fileOp;
  static const _fileOpZoneKey = #srLocalDbFileOp;

  static Future<void> _waitForFileOp() async {
    while (_fileOp != null && Zone.current[_fileOpZoneKey] != true) {
      await _fileOp!.future;
    }
  }

  static Future<T> _withFileExclusive<T>(Future<T> Function() body) async {
    if (Zone.current[_fileOpZoneKey] == true) return body();
    while (_fileOp != null) {
      await _fileOp!.future;
    }
    final op = Completer<void>();
    try {
      await _closeDb(hold: op);
      final path = await getDbPath();
      return await DatabaseStorage.withExchange(
        path,
        () => runZoned(() async {
          try {
            return await body();
          } finally {
            await closeDb();
          }
        }, zoneValues: {_fileOpZoneKey: true}),
      );
    } finally {
      if (identical(_fileOp, op)) _fileOp = null;
      op.complete();
    }
  }

  @visibleForTesting
  static Future<T> withFileExclusiveForTest<T>(Future<T> Function() body) =>
      _withFileExclusive(body);

  static Future<void> closeDb() => _closeDb();

  /// [hold] 가 있으면 백그라운드 작업이 모두 빠진 직후(같은 동기 구간) 파일 잠금을 건다 — 그 틈에 다시 열리지 않게.
  static Future<void> _closeDb({Completer<void>? hold}) async {
    if (Zone.current[_backgroundZoneKey] == true) {
      throw StateError('백그라운드 작업 중에는 DB 연결을 닫을 수 없어요.');
    }
    _closeRequested = true;
    try {
      while (_backgroundWork > 0) {
        await (_backgroundIdle ??= Completer<void>()).future;
      }
      if (hold != null) _fileOp = hold;
      final pending = _initFuture;
      Database? open = _db;
      try {
        open ??= pending == null ? null : await pending;
      } catch (_) {
        // A failed open owns no connection. Close still clears its admission.
      }
      _db = null;
      _initFuture = null;
      await open?.close();
      // 번호판 정규화 보조 연결(PlateGroupSql)도 같이 닫는다 — 안 그러면 파일이 교체된 뒤
      // (백업 복원·서버 DB 가져오기·데모 전환) 옛 파일을 가리키는 핸들이 남는다.
      PlateGroupSql.closeAll();
      _statsCache.clear();
      _summaryCache.clear();
      _mapCache.clear();
      _mapMetaCache.clear();
      _mapEffectiveKeys.clear();
      _agencyLookupKey = null;
      _missingLookupKey = null;
      _dupPlateLookupKey = null;
      _sortLookupKey = null;
      _displaySearchLookupKey = null;
    } finally {
      _closeRequested = false;
    }
  }

  /// 앱 DB 스키마 버전. contracts/storage-contract.json 의 schema_version.mobile 과 같아야 한다(테스트가 확인).
  /// 17(2026-10-11): SSNPC 코드 열(ssnpc_cd·ssnpc_type), category 5분류(traffic·parking·safety·living·other).
  /// 18(2026-10-17): 상세 원본 표(report_detail_raw) 추가. 자료를 그대로 두는 추가만 하는 제자리 변환.
  /// 19(2026-11-12): 보완 첨부 사진·파일 두 칸 추가(기존 행 NULL).
  static const dbVersion = 19;

  /// 제자리 변환으로 올리는 하한. 이보다 낮은 DB 는 [resetLegacyDatabase] 가 백업 뒤 비운다.
  /// 체인: 16→17([migrateInPlace])→18([migrate17To18])→19([migrate18To19]). 서버 database.MIGRATE_CHAIN(5→6→7)과 같은 뜻.
  static const inPlaceFrom = 16;

  /// 제자리 변환으로 올려서 받는 모바일 DB 하한(2026-10-17 명세 2절). 17 미만은 지금처럼 거절한다.
  static const mobileMinSupportedSchema = 17;

  /// 서버 DB 스키마 버전(PRAGMA user_version). contracts/storage-contract.json 의 schema_version.server 와 같아야 한다(테스트가 확인).
  /// 서버 DB 가져오기는 6~7을 받는다(6은 같은 업그레이드 로직으로 올려서 받는다 — 원본 표는 비어 있다).
  static const serverSchemaVersion = 7;

  /// 올려서 받는 서버 DB 하한(2026-10-17 명세 2절). 6 미만은 지금처럼 거절한다.
  static const serverMinSupportedSchema = 6;

  /// 시험 전용 명시 루트: 커뮤니티 dataset 선회전이 필요할 때만 쓴다.
  ///
  /// null이면 제품 경로(플랫폼 확정 루트, 데스크탑은 typed 거절) 그대로다 —
  /// 기본값을 가리지 않는다. 시험 setup에서 자기 임시 폴더로 지정하고
  /// tearDown에서 null로 되돌린다. 직접 여는 호출은 각 API의 `scopeRoot`
  /// 인자로 넘긴다.
  @visibleForTesting
  static String? communityScopeRootForTest;

  static Future<Database> _open() async {
    final path = await getDbPath();
    DatabaseStorage.onDrain = (requested) async {
      if ((await DatabaseStorage.resolve(requested)).path ==
          (await DatabaseStorage.resolve(path)).path) {
        await closeDb();
      }
    };
    final ordinary = await _openOrdinary(path);
    if (ordinary != null) return ordinary;
    await DatabaseStorage.withExchange(path, () async {
      await LocalDatabaseExchange.recover(path);
      // 이전 버전 DB 는 제자리 변환 체인으로 올린다(2026-10-17 명세 2절): 16→17→18→19.
      // 16 미만은 [resetLegacyDatabase] 가 백업 뒤 비운다(2026-09-26 초기화 크롤링 릴리스 규칙 유지).
      // 업그레이드 단계는 시작 화면 하단·최적화 작업 로그에 남긴다(명세 3-4, 서버 record_migration_event 와 같은 자리).
      upgradeRunning = true;
      DbOptimizeState.notifyChanged();
      try {
        // 데모 DB(심사용 합성 데이터)는 실제 계정의 커뮤니티 데이터셋과 무관하다 — 선회전하지 않는다(Sol 재검증 2).
        // 버전 16 DB 는 제자리 변환(백업 → 열 추가·분류 다시 정하기 → 행 수 대조 → 커밋)으로 신고·수정값·판단을 그대로 둔다.
        await migrateInPlace(path);
        // 버전 17 DB 는 상세 원본 표만 추가한다(백업 → 표 생성 → 버전 → 커밋, 실패하면 무변경).
        await migrate17To18(path);
        await migrate18To19(path);
      } finally {
        upgradeRunning = false;
        DbOptimizeState.notifyChanged();
      }
      await resetLegacyDatabase(
        path,
        beforeReset: basename(path) == demoDbFileName ? () async {} : null,
        scopeRoot: communityScopeRootForTest,
      );
    });
    final database = await openAppDatabase(
      path,
      version: dbVersion,
      onConfigure: (db) async {
        await db.rawQuery('PRAGMA journal_mode=WAL');
      },
      onCreate: _create,
      // 제자리 변환은 [_open] 이 열기 전에 끝낸다(16→[migrateInPlace]→17→[migrate17To18]→18→[migrate18To19]→19).
      // 체인을 거치지 않고 여기까지 옛 버전으로 오는 경로는 멈춘다.
      // onUpgrade: _migrateLocalDatabase,
      onUpgrade: _refuseLegacyUpgrade,
    );
    await _ensureEffectiveView(database);
    return database;
  }

  /// 평상시 열기: 이미 지금 버전이고 끝나지 않은 교환 기록이 없으면 공유 연결 권한만으로 연다.
  /// 교환(파일 교체) 권한은 다른 연결이 모두 실제로 닫혀야 받으므로, 없어진 engine이 남긴 연결(실제 닫기 확인 전)이
  /// 있으면 평상시 열기까지 막혀 같은 프로세스에서 다시 열 수 없었다(2026-11-08 폴드). 그 연결은 교환만 계속 막는다.
  /// 확인은 연결 권한을 쥔 채 한다 — 그동안 다른 쪽이 교환을 시작하거나 진행 중일 수 없다. 새 파일·복구 기록·
  /// 버전 차이(변환·초기화·생성)·격리 복구가 필요하면 null 을 돌려주고 지금처럼 교환 권한으로 연다.
  static Future<Database?> _openOrdinary(String path) async {
    // B2-3: the guard and the one open inside it share an open reservation of this engine's SQLite helper,
    // so a destroyed engine's guard is proven by settling that reservation. The helper is created first if
    // this is the engine's first use of it (Reviewer(sol) b24-62b8e296 P2): with an owner helper the guard
    // is never issued without its reservation — if the helper or the reservation cannot be had, no guard
    // (the exchange path decides). Only a factory without an owner helper (host) keeps the plain guard.
    String? scopeHost;
    int? scopeReservation;
    SendPort? helper;
    try {
      helper = await OwnerHelperPortServer.ensureCurrentWith(
        () => databaseFactory,
        path,
      );
      if (helper != null) {
        final r =
            await SqfliteIsolate(
                  sendPort: helper,
                ).handle(FfiMethodCall('srOpenReserve', {'path': path}))
                as Map;
        scopeHost = r['hostId'] as String;
        scopeReservation = r['reservation'] as int;
      }
    } catch (e) {
      RuntimeDiagnostics.localDb('open_ordinary', e);
      return null;
    }
    try {
      return await DatabaseStorage.readActivity(
        scopeHost: scopeHost,
        scopeReservation: scopeReservation,
        path,
        () async {
          if (!await File(path).exists() ||
              await File('$path.exchange.json').exists() ||
              await File('$path.exchange.json.tmp').exists()) {
            return null;
          }
          final database = await openAppDatabase(
            path,
            onConfigure: (db) async {
              await db.rawQuery('PRAGMA journal_mode=WAL');
            },
          );
          try {
            if (await database.getVersion() != dbVersion) {
              await database.close();
              return null;
            }
            await _ensureEffectiveView(database);
            return database;
          } catch (_) {
            await database.close();
            rethrow;
          }
        },
      );
    } catch (e) {
      // 교환 권한으로 다시 판단한다(그 경로의 실패는 db 가 기록한다).
      RuntimeDiagnostics.localDb('open_ordinary', e);
      return null;
    } finally {
      // The guard is released: the shared reservation is no longer needed.
      if (helper != null && scopeReservation != null) {
        try {
          await SqfliteIsolate(sendPort: helper).handle(
            FfiMethodCall('srForgetReservation', {
              'reservation': scopeReservation,
            }),
          );
        } catch (_) {}
      }
    }
  }

  /// 안전망: 제자리 변환 체인([migrateInPlace]→[migrate17To18]→[migrate18To19])을 거치지 않은 옛 파일이 여기까지 오면 옮기지 않고 멈춘다.
  /// sqflite 는 onUpgrade 가 없으면 옛 구조에 새 버전 번호만 적으므로 비워 두지 않는다.
  static Future<void> _refuseLegacyUpgrade(
    Database db,
    int oldV,
    int newV,
  ) async {
    throw LegacyDatabaseException(
      '이전 버전 앱의 DB(DB 버전 $oldV)는 이번 업데이트에서 옮기지 않아요. (지금 버전 $newV) '
      '초기화 동기화로 안전신문고에서 다시 받아 주세요.',
    );
  }

  /// 가져올 DB 의 스키마 버전이 지원 범위([min] 이상 [max] 이하)여야 한다
  /// (2026-10-17 명세 2절, 서버 exchange.refuse_other_version 과 같은 규칙).
  /// 범위 안의 예전 DB 는 같은 업그레이드 로직으로 올려서 받는다. 범위 밖은 무엇이든 바꾸기 전에 멈춘다.
  static void _refuseOutOfRangeVersion(
    int version, {
    required int min,
    required int max,
    required String label,
  }) {
    if (version < min) {
      throw LegacyDatabaseException(
        '이전 버전 $label DB(DB 버전 $version)는 가져올 수 없어요. (가져올 수 있는 버전 $min~$max) '
        '초기화 동기화로 안전신문고에서 다시 받아 주세요.',
      );
    }
    if (version > max) {
      throw LegacyDatabaseException(
        '더 새로운 버전의 $label DB(DB 버전 $version)는 가져올 수 없어요. (가져올 수 있는 버전 $min~$max) 앱을 먼저 업데이트해 주세요.',
      );
    }
  }

  static const legacyResetMetaKey = 'legacy_reset';

  /// PC 서버 DB 가져오기에서 '이미 새 분류 기준으로 모은 자료'로 판단한 커뮤니티 데이터셋 표시(community.db meta 접두사 + local_dataset_id).
  /// 이 표시가 있는 데이터셋은 1회 다시 불러오기(`source-rebuild-2026-10-11.1`)를 끝낸 것으로 본다(2026-10-25 사용자 결정).
  static const pcImportCurrentMetaPrefix = 'pc_import_current:';

  /// 위 표시의 값: 어떤 1회 다시 불러오기 기준을 이미 만족하는지. 기준 버전이 바뀌면 표시가 더는 통하지 않는다
  /// (`communityRebuildRequiredVersion` 과 같아야 한다 — 시험이 확인).
  static const pcImportStandardVersion = 'source-rebuild-2026-10-11.1';

  /// PC 3.1.0(새 분류 기준·1회 다시 불러오기) 출시일 2026-10-12 00:00 KST. 이보다 늦게 받은 상세 원본만 새 기준 자료로 본다.
  static const pcSourceStandardSince = '2026-10-11T15:00:00Z';

  /// DB 업그레이드(17→18 등)가 지금 도는가. 시작 화면 하단 "DB 최적화 중입니다…" 표시에 쓴다(명세 3-4).
  static bool upgradeRunning = false;

  /// 이번 실행의 스키마 업그레이드 단계 로그(백업·표 생성·버전). 최적화 작업 로그에도 이어 남긴다.
  static final List<String> upgradeLog = [];

  static void _noteUpgrade(String message) {
    upgradeLog.add(message);
    DbOptimizeState.recordMigrationEvent(message);
  }

  // ── 신고 자료의 주인 = 로그인한 카카오 계정 (2026-09-27 사용자 결정, PC services/account_data.py 와 같은 규칙) ──
  /// 이 DB 의 주인 카카오 회원번호(카카오가 준 숫자 ID 원문). 서버 DB `mysafety_sync_meta` 와 같은 키 — 교환 때 그대로 옮겨진다.
  static const kakaoMemberMetaKey = 'kakao_member_id';

  static const officialRestartKey = 'official_account_restart_required';
  static const officialChangePendingKey = 'official_account_change_pending';
  @visibleForTesting
  static Directory Function() accountBackupDirectory =
      AppStoragePaths.exportsRoot;
  @visibleForTesting
  static Future<bool> Function(File)? accountBackupPublisher;
  static const _realDatabaseKey = #realDatabase;

  static const officialResetMessage =
      '안전신문고 계정 변경을 마쳐야 해요. '
      '계정별 자료가 섞이지 않도록 기존 신고 내역과 감시 목록을 비우고 다시 받아야 해요. '
      '설정에서 다시 로그인하고 자료 초기화를 확인해 주세요.';

  /// 정상 로그인 뒤 설정/서버 대조 결과로 변경을 준비한다. 개인 DB에는 공식 계정을 저장하지 않는다.
  /// 확인 UI를 포함한 전체 구간을 파일 잠금으로 보호한다. 데모에서 나올 때도 실제 DB를 검사한다.
  @visibleForTesting
  static Duration accountChangeHeartbeatInterval = const Duration(minutes: 1);

  static const officialChangePhaseKey = 'official_account_change_phase_v1';

  /// Reads only local session identity. Tests may supply a synthetic identity.
  /// 206 세션이 없으면 null이다(로컬 폴백은 하지 않는다 — 폴백은 게이트와
  /// refresh가 명시적으로 한다).
  @visibleForTesting
  static Future<({String kakaoId, String fingerprint, String connectedAt})?>
  Function()
  accountChangeIdentity = () =>
      CommunityAuthService.instance.readAccountChangeIdentity();

  /// 206 세션 없이 직접 확인만 있는 폰의 계정 변경 identity. 세션의
  /// connected_at 같은 시각이 없으므로 계정 귀속 지문을 그대로 쓴다(형식은
  /// 비어 있지 않은 문자열이기만 하면 되고, 파싱하지 않는다). 직접 확인이
  /// 없으면 null이다.
  static Future<({String kakaoId, String fingerprint, String connectedAt})?>
  readLocalOwnerChangeIdentity() async {
    final kakao = await currentKakaoId();
    if (kakao == null || kakao.isEmpty) return null;
    final fingerprint = crypto.sha256
        .convert(utf8.encode('sr-local-owner|v1|$kakao'))
        .toString()
        .substring(0, 32);
    return (
      kakaoId: kakao,
      fingerprint: fingerprint,
      connectedAt: fingerprint,
    );
  }

  /// 게이트 진입 시점의 로컬 주인 스냅샷. 재개·재확인 때 같은 값이어야 한다.
  /// 세션 유무와 무관한 로컬 사실만 담는다(세션 identity와 섞지 않는다).
  /// `verifySeq`는 성공한 직접 확인마다 오르는 프로세스 내 순번으로,
  /// A→B→A 같은 되돌림도 잡는다.
  static Future<({String memberId, int verifySeq})?> assessLocalOwner() async {
    final kakao = await currentKakaoId();
    if (kakao == null || kakao.isEmpty) return null;
    return (memberId: kakao, verifySeq: DirectKakaoOwner.lastVerifySeq);
  }

  /// 공유 판정용 로컬 증거(제품 정본 — 통합 wiring이 가져다 쓴다).
  ///
  /// - memberId: 직접 확인 번호와 실제 개인 DB owner가 일치할 때만 그 번호.
  ///   DB owner가 따로 있으면 거절 사유다(206 세션으로 메우지 않는다).
  /// - ownerRevision: 같은 상태면 안정적인 검증 순번. 재검증·A→B→A·교체 때
  ///   바뀐다(프로세스 내 순번이라 재시작하면 0부터 다시 센다 — 재시작은 DB
  ///   경로·identity 대조와 함께 보므로 되돌림으로 오인하지 않는다).
  /// - databasePath/databaseIdentity: 현재 canonical 개인 DB 경로와 실제
  ///   파일·manager identity. community UUID·경로 문자열로 대신하지 않는다.
  /// - configurationRevision: reload 뒤 `native_config_generation`.
  ///   키 없음(=virgin)일 때만 0이다. 잘못된 타입·음수·읽기 실패를 0으로
  ///   치환하지 않고 unreadable로 돌린다.
  /// - personalChangeState: phase·journal 판독 성공 기준. 없음→none,
  ///   종결→completed, 미완료→pending(+원 fence_change_id/target).
  ///   손상은 unreadable. pending은 queue·HTTP와 무관하다.
  /// 읽기에 실패하면 throw 대신 unreadable 증거를 돌려준다. assessment가
  /// unavailable으로 닫으므로 이번 변경만 대기하고 평소 사용은 잠그지 않는다.
  static Future<SharedLocalEvidence> readLocalSharedEvidence() async {
    SharedLocalEvidence unreadable() => const SharedLocalEvidence(
      memberId: '',
      ownerRevision: '',
      databasePath: '',
      databaseIdentity: '',
      configurationRevision: -1,
      personalChangeState: PersonalChangeState.unreadable,
    );
    try {
      final kakao = await currentKakaoId();
      if (kakao == null || kakao.isEmpty) return unreadable();
      final owner = await dbOwner();
      if (owner != null && owner != kakao) return unreadable();
      final snapshot = await assessLocalOwner();
      if (snapshot == null || snapshot.memberId != kakao) return unreadable();
      final path = await getDbPath();
      final String identity;
      try {
        identity = await DatabaseFiles.identity(File(path));
      } catch (_) {
        return unreadable();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      var configurationRevision = 0;
      try {
        final stored = prefs.getInt('native_config_generation');
        if (stored == null) {
          // virgin(키 없음)일 때만 0. 키는 있는데 정수가 아니면 손상이다.
          if (prefs.containsKey('native_config_generation')) {
            return unreadable();
          }
        } else if (stored < 0) {
          return unreadable();
        } else {
          configurationRevision = stored;
        }
      } catch (_) {
        return unreadable();
      }
      Map<String, dynamic>? phase;
      try {
        phase = await _OfficialAccountChange.phaseForEvidence();
      } catch (_) {
        return unreadable();
      }
      final pending = await getMeta(officialChangePendingKey);
      PersonalChangeState state;
      if (phase == null) {
        state = pending != null
            ? PersonalChangeState.pending
            : PersonalChangeState.none;
      } else if (phase['stage'] == 'completed') {
        state = PersonalChangeState.completed;
      } else {
        state = PersonalChangeState.pending;
      }
      String? changeId;
      String? targetDigest;
      final fenceId = phase?['fence_change_id'];
      if (fenceId is String && fenceId.isNotEmpty) changeId = fenceId;
      final phaseTarget = phase?['target'];
      if (phaseTarget is String && phaseTarget.isNotEmpty) {
        targetDigest = phaseTarget;
      }
      return SharedLocalEvidence(
        memberId: kakao,
        ownerRevision: '${snapshot.verifySeq}',
        databasePath: path,
        databaseIdentity: identity,
        configurationRevision: configurationRevision,
        personalChangeState: state,
        personalChangeId: changeId,
        personalTargetDigest: targetDigest,
      );
    } catch (_) {
      return unreadable();
    }
  }

  static Future<bool> prepareOfficialAccountChange({
    Future<bool> Function()? confirmReset,
    required bool resetRequired,
    required String targetUsername,
    bool allowCompletedRecovery = true,
    bool requestRestart = false,
    Future<bool> Function()? remoteResetRequired,
    void Function()? checkMemoryScope,
    Future<void> Function({AccountChangeGuard? guard})? releaseBinding,
    SharedScopeReader Function(CommunityStore store)? scopeReader,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) => runZoned(
    () => _OfficialAccountChange.run(
      resetRequired: resetRequired,
      confirmReset: confirmReset,
      targetUsername: targetUsername,
      allowCompletedRecovery: allowCompletedRecovery,
      requestRestart: requestRestart,
      remoteResetRequired: remoteResetRequired,
      checkMemoryScope: checkMemoryScope,
      releaseBinding: releaseBinding,
      scopeReader: scopeReader,
      scopeRoot: scopeRoot,
    ),
    zoneValues: {_realDatabaseKey: true},
  );

  /// 계정 변경 중단 상태만 검사한다. 계정 식별자/백업 소유권과 무관하다.
  static Future<void> requireAccountChangeComplete() async {
    if (await getMeta(officialChangePendingKey) != null) {
      throw ForeignDatabaseException(officialResetMessage);
    }
    final phase = await _OfficialAccountChange._phase();
    if (phase == null) {
      return;
    }
    if (phase['stage'] != 'completed') {
      throw ForeignDatabaseException(officialResetMessage);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final username = prefs.getString(AppPrefsKeys.standaloneUsername) ?? '';
    final selected = crypto.sha256
        .convert(utf8.encode(username.trim().toLowerCase()))
        .toString();
    // F and settings activation are separate. Old-settings workers stay blocked.
    if (selected != phase['target']) {
      throw ForeignDatabaseException(officialResetMessage);
    }
  }

  /// 지금 로그인한 카카오 회원번호(가져오기 검사용). 시험은 바꿔 끼운다. 확인할 수 없으면 null(→ 거절).
  /// D210부터 로그아웃 판정도 이 접점을 쓴다(세션 대신 직접 확인 기준).
  static Future<String?> Function() currentKakaoId = _defaultCurrentKakaoId;

  static Future<String?> _defaultCurrentKakaoId() async {
    try {
      // 206을 거치지 않는 직접 확인(SharedPreferences에 둔 확인 번호).
      // 확인할 수 없으면 null(→ 거절). 206 세션 조회로 대체하지 않는다.
      return await DirectKakaoOwner.instance.currentKakaoId();
    } catch (_) {
      return null;
    }
  }

  /// 공식 계정 변경 진입 전 주인 대조. 시험용으로 분리한 게이트다.
  /// 로컬 주인(직접 확인 번호 + 폰 DB 표식)을 기준으로 하고, 206 세션
  /// identity는 세션이 있을 때만 추가로 대조한다. 세션이 없어도 로컬 대조만으로
  /// 통과한다. 세션 불일치·표식 불일치는 그대로 거절한다.
  /// [snapshot]은 게이트 시점의 로컬 주인 고정값이다. refresh가 같은 값인지
  /// 대조해 도중 계정·확인 변경(A→B→A 포함)을 버린다.
  /// 실행 모드 선택은 판정의 몫이다. 이 게이트는 localOnly 같은 경로 표식을
  /// 돌려주지 않는다(D213 — 경로는 assessment가 정한다).
  @visibleForTesting
  static Future<
    ({
      String kakao,
      ({String kakaoId, String fingerprint, String connectedAt}) identity,
      ({String memberId, int verifySeq}) snapshot,
    })
  >
  requireLocalOwnerForChange() async {
    final snapshot = await assessLocalOwner();
    if (snapshot == null) {
      throw ForeignDatabaseException('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
    }
    final kakao = snapshot.memberId;
    final owner = await dbOwner();
    if (owner != null && owner != kakao) {
      throw ForeignDatabaseException('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
    }
    // 206 세션은 있을 때만 대조한다(합성 identity 포함). 없으면 로컬 대조만으로
    // 통과한다. 판정은 이 세션 유무가 아니라 SharedScopeAssessment가 정한다.
    final session = await accountChangeIdentity();
    if (session != null) {
      if (session.kakaoId != kakao) {
        throw ForeignDatabaseException('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
      }
      return (kakao: kakao, identity: session, snapshot: snapshot);
    }
    final local = await readLocalOwnerChangeIdentity();
    if (local == null) {
      throw ForeignDatabaseException('카카오 계정을 확인하지 못했어요. 다시 로그인해 주세요.');
    }
    return (kakao: kakao, identity: local, snapshot: snapshot);
  }

  /// 가져올 DB 파일의 주인 카카오 회원번호. 서버 DB 는 mysafety_sync_meta, 모바일 DB 는 sync_meta.
  static Future<String?> _fileOwner(Database source, String table) async {
    try {
      final rows = await source.rawQuery(
        'SELECT value FROM $table WHERE key = ?',
        [kakaoMemberMetaKey],
      );
      final value = rows.isEmpty ? null : rows.first['value'];
      return value is String && value.isNotEmpty ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// 가져오기·복원 전: 파일의 주인이 지금 로그인한 카카오 계정과 같아야 한다. 무엇이든 바꾸기 전에 부른다.
  /// 통과하면 파일 주인을 돌려준다. 티켓 대조([_claimImportTicket])는 이 뒤에 각 진입이 직접 한다.
  static Future<String> _refuseForeignOwner(
    Database source,
    String table,
  ) async {
    final current = await currentKakaoId();
    if (current == null) {
      throw ForeignDatabaseException(
        '카카오 로그인을 확인하지 못해 DB를 가져올 수 없어요. 다시 로그인한 뒤 시도해 주세요.',
      );
    }
    final owner = await _fileOwner(source, table);
    if (owner == null) {
      throw ForeignDatabaseException(
        '누구의 자료인지 알 수 없는 DB(카카오 계정 정보가 없는 이전 DB)는 가져올 수 없어요. '
        '초기화 동기화로 안전신문고에서 다시 받아 주세요.',
      );
    }
    if (owner != current) {
      throw ForeignDatabaseException(
        '다른 카카오 계정의 DB는 가져올 수 없어요. 지금 로그인한 계정으로 만든 DB만 가져올 수 있어요.',
      );
    }
    return owner;
  }

  /// 직전 직접 확인의 일회용 티켓을 검증·소모한다. 파일 잠금 안에서, 파괴적
  /// 작업 전에 부른다. 검증에 통과하면 소모되며(이후 단계의 성공·실패와
  /// 무관하게 같은 티켓으로 다시 들어올 수 없다), 검증 실패·claim 전 읽기
  /// 실패는 소모하지 않는다(옛 티켓의 실패가 새 티켓을 소모하지 않음).
  /// 실패한 진입의 재시도는 새 확인이 필요하다. 없거나·위조거나·범위가
  /// 바뀌었으면 거절한다.
  static Future<void> _claimImportTicket({
    required ImportOwnerTicket? ticket,
    required ImportPurpose purpose,
    required String entryPath,
    required String stagedDbPath,
    required String fileOwner,
  }) async {
    final current = await currentKakaoId();
    if (current == null || ticket == null) {
      throw ForeignDatabaseException(
        '카카오 로그인을 확인하지 못해 DB를 가져올 수 없어요. 다시 로그인한 뒤 시도해 주세요.',
      );
    }
    try {
      await DirectKakaoOwner.instance.claimImportTicket(
        ticket: ticket,
        purpose: purpose,
        entryPath: entryPath,
        stagedDbPath: stagedDbPath,
        fileOwner: fileOwner,
        currentMemberId: current,
      );
    } on ImportTicketRejected {
      throw ForeignDatabaseException(
        '카카오 로그인을 확인하지 못해 DB를 가져올 수 없어요. 다시 로그인한 뒤 시도해 주세요.',
      );
    }
  }

  static Future<String?> dbOwner() => getMeta(kakaoMemberMetaKey);

  /// DB 를 열 수 없어도 세션은 닫을 수 있다. 다음 로그인에서 주인 없는 자료를 자동 인수하지 못하도록
  /// 개인 DB 밖에 먼저 표시한다. 표시 저장 실패 시에는 로그아웃을 진행하지 않는다.
  static Future<void> quarantineUnverifiedOwner() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true)) {
      throw StateError('자료를 보호하는 설정을 저장하지 못했어요.');
    }
  }

  /// 읽기 전용: 'ok'(같음) | 'empty'(주인 없음) | 'mismatch'(다른 계정) |
  /// 'quarantined'(로그아웃 복구로 보호한 주인 없는 자료) | 'unknown'(로그인 번호 모름).
  static Future<String> checkOwner(String? kakaoId) async {
    if (kakaoId == null || kakaoId.isEmpty) return 'unknown';
    final owner = await dbOwner();
    if (owner == null || owner.isEmpty) {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true) {
        return 'quarantined'; // 명시적인 자료 비우기 전에는 새 계정에 귀속하지 않는다.
      }
      return 'empty';
    }
    return owner == kakaoId ? 'ok' : 'mismatch';
  }

  /// 서버 연결 성공 뒤에만 호출한다. 기존 주인과 보호 표시를 다시 확인하고 빈 주인만 기록한다.
  /// [checkScope]가 중단을 알리면 쓰기 전 또는 commit 전에 예외로 되돌린다.
  static Future<String> adoptOwnerIfEmpty(
    String? kakaoId, {
    void Function()? checkScope,
  }) async {
    if (kakaoId == null || kakaoId.isEmpty) return 'unknown';
    final d = await db;
    final prefs = await SharedPreferences.getInstance();
    return d.transaction((tx) async {
      final rows = await tx.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [kakaoMemberMetaKey],
      );
      checkScope?.call();
      final owner = rows.isEmpty ? null : rows.single['value'] as String?;
      if (owner != null && owner.isNotEmpty) {
        return owner == kakaoId ? 'ok' : 'mismatch';
      }
      if (prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true) {
        return 'quarantined';
      }
      await tx.insert('sync_meta', {
        'key': kakaoMemberMetaKey,
        'value': kakaoId,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      checkScope?.call();
      return 'ok';
    });
  }

  /// 카카오 로그아웃(또는 다른 계정으로 시작)할 때: 신고 자료만 비운다. 남기는 것은 이전 DB 초기화와 같다
  /// (감시목록 `sync_meta['watchlist']`·지오코딩 캐시 — [legacyKept]). 데이터 주인 표시도 지워져 다음 로그인 계정이 새 주인이 된다
  /// ([thenOwner] 를 주면 비운 뒤 그 번호를 적는다). 백업은 만들지 않는다(사용자에게 지운다고 알린 자료).
  /// 동기화·지도 변환 중이면 거절(아무것도 지우지 않음). 커뮤니티 dataset 을 먼저 선회전해 지운 자료의 공유 대기 사본이 다음 계정으로 가지 않게 한다.
  static Future<Map<String, Object?>> wipeReportData(
    String reason, {
    String? thenOwner,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) async {
    _refuseDuringBackgroundWork('신고 내역을 지울');
    // 백업·복원과 같은 파일 배타 구간: 막 시작한 작업은 끝날 때까지 기다리고, 그동안 새 동기화·화면은 [db] 에서 기다린다
    // (지우는 도중이나 지운 뒤에 옛 작업이 신고를 다시 쓰지 않게 — Codex 검수 P1).
    return _withFileExclusive(
      () => _wipeReportDataLocked(reason, thenOwner, scopeRoot: scopeRoot),
    );
  }

  static Future<Map<String, Object?>> _wipeReportDataLocked(
    String reason,
    String? thenOwner, {
    String? scopeRoot,
  }) async {
    await _rotateCommunityDataset(reason, scopeRoot: scopeRoot);
    final d = await db;
    final cleared = await d.transaction(
      (txn) => _clearPersonalReportTables(txn, thenOwner),
    );
    _invalidateProjectRowsCache();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(AppPrefsKeys.communityOwnerQuarantined);
    return {'cleared': cleared, 'kept': legacyKept};
  }

  static Future<List<String>> _clearPersonalReportTables(
    Transaction txn,
    String? thenOwner, {
    bool keepAccountPhase = false,
  }) async {
    final cleared = <String>[];
    final virtualTables = [
      for (final r in await txn.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND sql LIKE 'CREATE VIRTUAL TABLE%'",
      ))
        r['name'] as String,
    ];
    final tables = [
      for (final r in await txn.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
      ))
        r['name'] as String,
    ];
    for (final name in tables) {
      if (name == 'geocode_cache' ||
          name == 'android_metadata' ||
          name == 'sync_meta') {
        continue;
      }
      // 가상 표(FTS)의 보조 표는 가상 표를 비우면 함께 비워진다 — 직접 건드리지 않는다
      if (virtualTables.any((v) => name != v && name.startsWith('${v}_'))) {
        continue;
      }
      await txn.delete(name);
      cleared.add(name);
    }
    await txn.delete(
      'sync_meta',
      where: keepAccountPhase ? 'key NOT IN (?, ?, ?)' : 'key != ?',
      whereArgs: keepAccountPhase
          ? ['watchlist', officialChangePendingKey, officialChangePhaseKey]
          : ['watchlist'],
    );
    if (thenOwner != null && thenOwner.isNotEmpty) {
      await txn.insert('sync_meta', {
        'key': kakaoMemberMetaKey,
        'value': thenOwner,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    return cleared;
  }

  /// 이전 버전 DB 를 비울 때 옮기는 코드 없이 남기는 자료: 감시목록(sync_meta 의 watchlist 값)과 지오코딩 캐시(구조가 같을 때만).
  /// 서버 LEGACY_KEEP_TABLES 의 감시목록·지오코딩 캐시와 같다(관리자·API 키는 서버 전용).
  static const legacyKept = ['watchlist', 'geocode_cache'];

  /// 버전 16 DB 를 17 로 제자리 변환한다(서버 database.migrate_schema 와 같은 뜻, 2026-10-11).
  /// 한 쓰기 트랜잭션: 버전 재확인 → 일관된 사본 `<db>.before_v17.<epoch ms>.bak` → `ssnpc_cd`·`ssnpc_type` 열 추가 →
  /// 신고마다 entry_value 로 category 다시 정하기([report_category.categoryOf]) → 중복 멤버의 category 사본 갱신 →
  /// 행 수·분류 외 값 대조 → 버전 17 → COMMIT. 대조가 어긋나면 되돌리고 예외(파일은 그대로).
  /// 반환: {from_version, backup, reports, moved_categories} (할 일이 없으면 null). SSNPC 코드는 다음 수집이 채운다.
  /// 17→18은 [migrate17To18] 이 이어서 한다([_open] 체인).
  @visibleForTesting
  static Future<Map<String, Object?>?> migrateInPlace(String path) async {
    if (!File(path).existsSync()) return null;
    final db = await openAppDatabase(
      path,
      singleInstance: false,
      busyTimeoutMs: 30000,
    );
    try {
      if (await db.getVersion() != inPlaceFrom) return null;
      Map<String, Object?>? info;
      await db.transaction((txn) async {
        final version =
            Sqflite.firstIntValue(await txn.rawQuery('PRAGMA user_version')) ??
            0;
        if (version != inPlaceFrom) return; // 다른 연결이 먼저 끝냈다
        final backup =
            '$path.before_v17.${DateTime.now().millisecondsSinceEpoch}.bak';
        await copyReadOnlyDatabaseSnapshot(path, backup, sourceSnapshot: txn);

        final before = await txn.rawQuery(
          'SELECT ID, category, entry_value FROM reports ORDER BY ID',
        );
        final digestBefore = await _reportDigest(txn);
        await addColumnIfMissing(txn, 'reports', 'ssnpc_cd', 'TEXT');
        await addColumnIfMissing(txn, 'reports', 'ssnpc_type', 'TEXT');
        var moved = 0;
        final batch = txn.batch();
        for (final row in before) {
          final category = report_category.categoryOf(
            null,
            null,
            row['entry_value'],
          );
          if (category != row['category']) {
            moved++;
            batch.update(
              'reports',
              {'category': category},
              where: 'ID = ?',
              whereArgs: [row['ID']],
            );
          }
        }
        await batch.commit(noResult: true);
        await txn.execute(
          'UPDATE ${DuplicateProjectionService.memberTable} SET category = COALESCE('
          '(SELECT category FROM reports r WHERE r.ID = ${DuplicateProjectionService.memberTable}.report_id), category)',
        );
        final after =
            Sqflite.firstIntValue(
              await txn.rawQuery('SELECT COUNT(*) FROM reports'),
            ) ??
            -1;
        if (after != before.length ||
            await _reportDigest(txn) != digestBefore) {
          throw StateError('앱 DB를 새 형식(17)으로 바꾼 결과가 맞지 않아 되돌렸어요. DB는 그대로예요.');
        }
        await txn.execute('PRAGMA user_version = 17');
        info = {
          'from_version': version,
          'backup': backup,
          'reports': before.length,
          'moved_categories': moved,
        };
      });
      return info;
    } finally {
      await db.close();
    }
  }

  /// 버전 17 DB 를 18 로 제자리 변환한다(2026-10-17 명세 2절, 서버 `_migrate_6_to_7` 과 같은 뜻).
  /// 추가만 하는 변환이라 신고·수정값·판단은 그대로 둔다.
  /// 한 쓰기 트랜잭션: 버전 재확인 → 일관된 사본 `<db>.before_v18.<epoch ms>.bak` →
  /// 상세 원본 표(report_detail_raw) 생성 → 표·열 대조 → 버전 18 → COMMIT.
  /// 대조가 어긋나거나 실패하면 되돌리고 예외(파일은 그대로).
  /// 반환: {from_version, backup} (할 일이 없으면 null). 올려 받은 예전 DB(모바일 17)의 원본 표는 비어 있다.
  @visibleForTesting
  static Future<Map<String, Object?>?> migrate17To18(String path) async {
    if (!File(path).existsSync()) return null;
    final db = await openAppDatabase(
      path,
      singleInstance: false,
      busyTimeoutMs: 30000,
    );
    try {
      if (await db.getVersion() != 17) return null;
      Map<String, Object?>? info;
      await db.transaction((txn) async {
        final version =
            Sqflite.firstIntValue(await txn.rawQuery('PRAGMA user_version')) ??
            0;
        if (version != 17) return; // 다른 연결이 먼저 끝냈다
        final backup =
            '$path.before_v18.${DateTime.now().millisecondsSinceEpoch}.bak';
        await copyReadOnlyDatabaseSnapshot(path, backup, sourceSnapshot: txn);
        await _createDetailRawTable(txn);
        final tables = (await txn.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='report_detail_raw'",
        ));
        if (tables.isEmpty) {
          throw StateError(
            '앱 DB를 새 형식(18)으로 바꾸지 못했어요. 상세 원본 표가 없어요. DB는 그대로예요.',
          );
        }
        final columns = (await txn.rawQuery(
          'PRAGMA table_info("report_detail_raw")',
        )).map((r) => r['name'] as String).toList()..sort();
        const expected = [
          'ID',
          'fetched_at',
          'raw_sha256',
          'raw_size',
          'raw_zlib',
          'source',
        ];
        if (columns.join(',') != expected.join(',')) {
          throw StateError(
            '앱 DB를 새 형식(18)으로 바꾼 결과가 맞지 않아요. 상세 원본 표의 열이 달라요. DB는 그대로예요.',
          );
        }
        await txn.execute('PRAGMA user_version = 18');
        info = {'from_version': version, 'backup': backup};
      });
      if (info != null) {
        _noteUpgrade('업그레이드 전 백업 완료(${info!['backup']})');
        _noteUpgrade('새 표 생성(스키마 18)');
        _noteUpgrade('버전 기록(17→18)');
      }
      return info;
    } finally {
      await db.close();
    }
  }

  /// 보완 첨부 두 칸만 추가한다. 기존 행은 NULL, 원본 첨부·원본 JSON은 그대로 둔다.
  /// Android와 Darwin 모두 공용 저장소 연결/교환 잠금 안에서 같은 Dart 변환을 쓴다.
  @visibleForTesting
  static Future<Map<String, Object?>?> migrate18To19(String path) async {
    if (!File(path).existsSync()) return null;
    final db = await openAppDatabase(
      path,
      singleInstance: false,
      busyTimeoutMs: 30000,
    );
    try {
      if (await db.getVersion() != 18) return null;
      Map<String, Object?>? info;
      await db.transaction((txn) async {
        final version =
            Sqflite.firstIntValue(await txn.rawQuery('PRAGMA user_version')) ??
            0;
        if (version != 18) return;
        final backup =
            '$path.before_v19.${DateTime.now().millisecondsSinceEpoch}.bak';
        await copyReadOnlyDatabaseSnapshot(path, backup, sourceSnapshot: txn);
        for (final column in const ['보완_첨부사진', '보완_첨부파일']) {
          await addColumnIfMissing(txn, 'reports', column, 'TEXT');
        }
        await txn.execute('PRAGMA user_version = 19');
        info = {'from_version': version, 'backup': backup};
      });
      if (info != null) {
        _noteUpgrade('업그레이드 전 백업 완료(${info!['backup']})');
        _noteUpgrade('보완 첨부 칸 추가(18→19)');
      }
      return info;
    } finally {
      await db.close();
    }
  }

  /// 분류(category·SSNPC) 외 신고 열 전부의 행별 문자열 — 변환 전후 대조용.
  static Future<String> _reportDigest(DatabaseExecutor db) async {
    final columns = [
      for (final r in await db.rawQuery('PRAGMA table_info("reports")'))
        if (!const {'category', 'ssnpc_cd', 'ssnpc_type'}.contains(r['name']))
          r['name'] as String,
    ]..sort();
    final quoted = columns.map((c) => 'quote("$c")').join(" || '|' || ");
    final rows = await db.rawQuery(
      'SELECT $quoted AS line FROM reports ORDER BY ID',
    );
    return rows.map((r) => r['line']).join('\n');
  }

  /// 이전 버전 DB(저장된 버전 1 이상, [inPlaceFrom] 미만)면 **파일을 바꾸지 않고 그 자리에서** 한 쓰기 트랜잭션(`BEGIN IMMEDIATE`)으로:
  /// 버전 재확인 → 남길 자료(감시목록 `sync_meta['watchlist']`, 열 구성이 같은 지오코딩 캐시) 읽기 → 잠금을 가진 원본 트랜잭션에서 읽어
  /// 일관된 사본 `<db>.legacy_v<옛 버전>.<epoch ms>.bak`([copyReadOnlyDatabaseSnapshot], WAL 쓰기·값·타입 보존, 구형 Android 가능) + 무결성 검사 → [beforeReset](기본: 커뮤니티 dataset 선회전,
  /// 실패하면 아무것도 바꾸지 않음) → 표·보기 전부 DROP → 지금 스키마 CREATE → 남길 자료·`sync_meta[legacy_reset]` 기록 → 버전 → COMMIT.
  /// 반환: {from_version, backup, kept, dropped, at} (이전 버전 DB 가 아니거나 다른 연결이 먼저 끝냈으면 null).
  /// 열린 DB 의 WAL 삭제·파일 이름 교체는 SQLite 가 손상 경로로 꼽으므로 하지 않는다(Sol 재검증 3). 다른 연결의 쓰기는 연결별 대기 한도 후 잠김 오류로 실패한다.
  /// 서버 database.reset_legacy_database 와 같은 규칙(잠금 안 재확인·한 트랜잭션).
  @visibleForTesting
  static Future<Map<String, Object?>?> resetLegacyDatabase(
    String path, {
    Future<void> Function()? beforeReset,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) async {
    if (!File(path).existsSync()) return null;
    final db = await openAppDatabase(
      path,
      singleInstance: false,
      busyTimeoutMs: 30000,
    );
    try {
      final first = await db.getVersion();
      if (first < 1 || first >= inPlaceFrom) return null;
      Map<String, Object?>? info;
      await db.transaction((txn) async {
        final version =
            Sqflite.firstIntValue(await txn.rawQuery('PRAGMA user_version')) ??
            0;
        if (version < 1 || version >= inPlaceFrom) {
          return; // 다른 연결이 먼저 끝냈거나 제자리 변환 대상
        }
        final oldTables = [
          for (final r in await txn.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
          ))
            r['name'] as String,
        ];
        Object? watchlist;
        if (oldTables.contains('sync_meta')) {
          final rows = await txn.rawQuery(
            "SELECT value FROM sync_meta WHERE key = 'watchlist' AND value IS NOT NULL",
          );
          if (rows.isNotEmpty) watchlist = rows.first['value'];
        }
        var geoInfo = const <Map<String, Object?>>[];
        var geoRows = const <Map<String, Object?>>[];
        if (oldTables.contains('geocode_cache')) {
          geoInfo = await txn.rawQuery('PRAGMA table_info("geocode_cache")');
          geoRows = await txn.query('geocode_cache');
        }

        final backup =
            '$path.legacy_v$version.${DateTime.now().millisecondsSinceEpoch}.bak';
        // Android's native transaction/ATTACH locking differs from desktop FFI.
        // Read through the transaction that already owns the source lock; the
        // separate destination never ATTACHes or reopens the locked source.
        await copyReadOnlyDatabaseSnapshot(path, backup, sourceSnapshot: txn);
        await (beforeReset ??
            () => _rotateCommunityDataset(
                  'legacy_reset',
                  scopeRoot: scopeRoot,
                ))();

        for (final r in await txn.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='view'",
        )) {
          await txn.execute('DROP VIEW "${r['name']}"');
        }
        // 가상 표(FTS 등)를 먼저 지운다 — 그 보조 표를 함께 지우므로 나머지는 IF EXISTS(Sol 재검증 5).
        final virtualTables = [
          for (final r in await txn.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND sql LIKE 'CREATE VIRTUAL TABLE%'",
          ))
            r['name'] as String,
        ];
        for (final name in virtualTables) {
          await txn.execute('DROP TABLE "$name"');
        }
        for (final name in oldTables) {
          await txn.execute('DROP TABLE IF EXISTS "$name"');
        }
        await _createSchema(txn);
        final kept = <String>[];
        if (watchlist != null) {
          await txn.insert('sync_meta', {
            'key': 'watchlist',
            'value': watchlist,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          kept.add('watchlist');
        }
        if (geoInfo.isNotEmpty &&
            _columnSignature(geoInfo) ==
                _columnSignature(
                  await txn.rawQuery('PRAGMA table_info("geocode_cache")'),
                )) {
          final batch = txn.batch();
          for (final row in geoRows) {
            batch.insert('geocode_cache', row);
          }
          await batch.commit(noResult: true);
          kept.add('geocode_cache');
        }
        final result = <String, Object?>{
          'from_version': version,
          'backup': backup,
          'kept': kept,
          'dropped': oldTables,
          'at': DateTime.now().toIso8601String(),
        };
        await txn.insert('sync_meta', {
          'key': legacyResetMetaKey,
          'value': jsonEncode(result),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await txn.execute('PRAGMA user_version = $dbVersion');
        info = result;
      });
      return info;
    } finally {
      await db.close();
    }
  }

  /// [sourcePath] 의 일관된 사본을 [target] 에 만든다 — `VACUUM INTO` 를 쓰지 않는다: 그 명령은 SQLite 3.27 부터라
  /// Android 7~10(API 24~29, 기본 SQLite 3.9~3.22)에서 실패한다(Sol 재검증 4). 대신 새 파일에 원본을 ATTACH 하고
  /// 한 읽기 트랜잭션(DEFERRED — 원본에는 읽기 잠금만)에서 원본 스키마(`sqlite_master.sql`)를 그대로 다시 만들고 표마다 `INSERT … SELECT *`,
  /// `sqlite_sequence`·`user_version` 도 옮긴다. 같은 트랜잭션이라 표 사이에도 같은 시점이고 WAL 에만 있던 쓰기도 들어간다.
  /// 끝나면 표별 행 수 비교와 `integrity_check`. 어긋나면 사본을 지우고 예외. 초기화 크롤링 사전 백업도 쓴다.
  static Future<void> copyDatabaseConsistent(
    String sourcePath,
    String target, {
    DatabaseExecutor? sourceSnapshot,
  }) async {
    Future<void> copy() async {
      final staging = await DatabaseFiles.temporary('db-snapshot-');
      try {
        final ready = File(join(staging.path, 'ready.db'));
        await copyReadOnlyDatabaseSnapshot(
          sourcePath,
          ready.path,
          sourceSnapshot: sourceSnapshot,
        );
        await DatabaseFiles.copy(ready, File(target));
      } finally {
        await DatabaseFiles.remove(staging, recursive: true);
      }
    }

    if (await DatabaseStorage.isExclusive(sourcePath)) {
      await copy();
    } else if (Platform.isIOS) {
      // The source is read through one managed SQLite read transaction, which
      // pins its snapshot/connection without draining live WAL readers. Only
      // the destination is physically replaced and needs an exchange lease.
      await DatabaseStorage.withExchange(target, copy);
    } else {
      if (_db != null &&
          File(_db!.path).absolute.path == File(sourcePath).absolute.path) {
        await closeDb();
      }
      await DatabaseStorage.withExchange(sourcePath, copy);
    }
  }

  /// 열 구성 비교용(PRAGMA table_info): 이름·타입·NOT NULL·기본값·기본키.
  static String _columnSignature(List<Map<String, Object?>> rows) => [
    for (final r in rows)
      '${r['name']}|${(r['type'] ?? '').toString().toUpperCase()}|${r['notnull']}|${r['dflt_value']}|${r['pk']}',
  ].join(',');

  /// 초기화 크롤링 판정용: (개인 DB 신고 수, 이전 DB 를 비운 기록). 열지 못하면 신고 수 null(새 설치로 보지 않음).
  /// DB 를 여는 김에 이전 버전 DB 비우기가 먼저 일어난다.
  static Future<({int? reports, Map<String, Object?>? legacyReset})>
  personalDbFacts() async {
    try {
      final d = await db;
      final count =
          Sqflite.firstIntValue(
            await d.rawQuery('SELECT COUNT(*) FROM reports'),
          ) ??
          0;
      final meta = await d.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [legacyResetMetaKey],
        limit: 1,
      );
      Map<String, Object?>? legacy;
      if (meta.isNotEmpty && meta.first['value'] != null) {
        try {
          final decoded = jsonDecode(meta.first['value'] as String);
          if (decoded is Map) legacy = Map<String, Object?>.from(decoded);
        } catch (_) {
          legacy = {'raw': meta.first['value']};
        }
      }
      return (reports: count, legacyReset: legacy);
    } catch (_) {
      return (reports: null, legacyReset: null);
    }
  }

  /// 목록 API 로 받은 값으로 이미 저장된 신고의 목록 값을 갱신한다(서버 database.title_to_sql 과 같은 규칙).
  /// 종결돼 상세를 다시 받지 않는 신고도 사이트에서 바뀐 상태·만족도(나중에 매긴 별점)가 반영된다.
  /// 새 값이 비면 기존 값 유지, '참여 완료' 는 되돌리지 않는다(결정 D-3). 반환: 갱신한 신고 수.
  static Future<int> updateTitlesFromList(
    List<Map<String, dynamic>> items,
  ) async {
    final d = await db;
    var updated = 0;
    await d.transaction((txn) async {
      final batch = txn.batch();
      for (final item in items) {
        final id = item['C_NO']?.toString() ?? '';
        if (id.isEmpty) continue;
        final t = titleFieldsFromListItem(item);
        batch.rawUpdate(
          '''
          UPDATE reports SET
            상태 = CASE WHEN ? = '' THEN 상태 ELSE ? END,
            신고번호 = CASE WHEN ? = '' THEN 신고번호 ELSE ? END,
            신고명 = CASE WHEN ? = '' THEN 신고명 ELSE ? END,
            신고일 = CASE WHEN ? = '' THEN 신고일 ELSE ? END,
            만족도조사여부 = CASE
              WHEN ? = '' THEN 만족도조사여부
              WHEN 만족도조사여부 = '참여 완료' THEN 만족도조사여부
              ELSE ? END
          WHERE ID = ?
          ''',
          [
            for (final k in ['상태', '신고번호', '신고명', '신고일', '만족도조사여부']) ...[
              t[k],
              t[k],
            ],
            id,
          ],
        );
      }
      final results = await batch.commit();
      updated = results.whereType<int>().fold(0, (a, b) => a + b);
    });
    if (updated > 0) invalidateCaches();
    return updated;
  }

  static const _pendingPhotoWhere =
      "(category = 'parking' OR COALESCE(entry_value, '') LIKE '%불법주정차신고%') AND 사진_촬영수 IS NULL AND COALESCE(첨부사진, '') LIKE 'http%' AND COALESCE(신고일, '') >= ?";

  static Future<int> pendingPhotoCount({String? cutoff}) async =>
      Sqflite.firstIntValue(
        await (await db).rawQuery(
          'SELECT COUNT(*) FROM reports WHERE $_pendingPhotoWhere',
          [cutoff ?? attachmentCutoff(DateTime.now())],
        ),
      )!;

  /// 같은 날짜 조건/내림차순을 사용하며 백그라운드 작업은 ID keyset으로
  /// 128건씩 읽는다. 한 번의 동기화 종료 재시도는 기존 30건 제한을 유지한다.
  static Future<List<({String id, String photos, String reportNumber})>>
  pendingPhotoRows({int? limit, String? beforeId, String? cutoff}) async {
    final d = await db;
    final rows = await PerformanceTrace.sql(
      'maintenance.photo_page',
      () => d.rawQuery(
        'SELECT ID,첨부사진,신고번호 FROM reports WHERE $_pendingPhotoWhere '
        '${beforeId == null ? '' : 'AND ID<?'} ORDER BY ID DESC ${limit == null ? '' : 'LIMIT ?'}',
        [cutoff ?? attachmentCutoff(DateTime.now()), ?beforeId, ?limit],
      ),
    );
    return [
      for (final r in rows)
        (
          id: r['ID'].toString(),
          photos: (r['첨부사진'] ?? '').toString(),
          reportNumber: (r['신고번호'] ?? '').toString(),
        ),
    ];
  }

  /// 상세 저장 전에 촬영 시각을 읽어야 하는지: 아직 없는 신고이거나 `사진_촬영수` 가 NULL(서버 `_prefetch_derived` 와 같음).
  static Future<bool> needsPhotoCapture(String id) async {
    final d = await db;
    final rows = await d.query(
      'reports',
      columns: ['사진_촬영수'],
      where: 'ID = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty || rows.first['사진_촬영수'] == null;
  }

  /// 이미 저장된 사진 촬영 시각(추정 과태료 입력, Astra fine-estimate 2026-10-12). 없으면 둘 다 null.
  /// capture 는 상세 저장 전(트랜잭션 밖)에 일어나므로, 이번에 새로 못 읽었으면(주정차가 아니거나
  /// 이미 읽어 둠) 직전 저장값을 그대로 쓴다 — PC `_prefetch_derived` 의 existing 시드와 같은 역할.
  static Future<({String? first, String? last})> getStoredPhotoCapture(
    String id,
  ) async {
    final d = await db;
    final rows = await d.query(
      'reports',
      columns: ['사진_첫촬영', '사진_끝촬영'],
      where: 'ID = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return (first: null, last: null);
    return (
      first: rows.first['사진_첫촬영'] as String?,
      last: rows.first['사진_끝촬영'] as String?,
    );
  }

  /// 재전송·사진 보충용 추정 판정 입력만 읽는다(범칙금_과태료 원문·위반법규 포함, PC BACKFILL_PERSONAL_FIELDS).
  /// 후보는 개인 DB의 금액 문구로 거르지 않는다 — 판정은 capture() 발급 트랜잭션에서 한다.
  static Future<List<Map<String, Object?>>> communityResendRows(
    List<String> ids,
  ) async {
    if (ids.isEmpty) return const [];
    final d = await db;
    final placeholders = List.filled(ids.length, '?').join(',');
    return d.query(
      'reports',
      columns: const [
        'ID',
        '신고명',
        '차량번호',
        '발생시각',
        'entry_value',
        'ssnpc_cd',
        'ssnpc_type',
        '사진_첫촬영',
        '사진_끝촬영',
        '범칙금_과태료',
        '위반법규',
      ],
      where: 'ID IN ($placeholders)',
      whereArgs: ids,
    );
  }

  /// 촬영 시각을 저장한다(아직 비어 있을 때만). 사이트 원본이 아니라 계산값이라 변경 알림·synced_at 과 무관.
  /// 실제로 저장했으면 true(PC `fill_one` 의 rowcount 검사와 같음).
  ///
  /// [attachedPhotos] = 촬영 시각을 읽은 첨부 원문. 지금 행의 첨부가 그것과 같을 때만 쓴다 — 네트워크를 기다리는 동안
  /// DB 복원·재동기화로 첨부가 바뀌었으면 다른 사진의 촬영 정보를 저장하게 되므로 버린다(PC `fill_one`, 기술일지 A2-02).
  /// 다음 훑기에서 새 첨부로 다시 시도한다.
  static Future<bool> setPhotoCapture(
    String id,
    PhotoCapture capture, {
    required String attachedPhotos,
  }) async {
    final d = await db;
    final n = await d.update(
      'reports',
      {
        '사진_첫촬영': capture.first,
        '사진_끝촬영': capture.last,
        '사진_촬영수': capture.count,
      },
      where: 'ID = ? AND 사진_촬영수 IS NULL AND 첨부사진 = ?',
      whereArgs: [id, attachedPhotos],
    );
    if (n > 0) invalidateCaches();
    return n > 0;
  }

  /// [setPhotoCapture] 로 방금 저장한 촬영 시각을 되돌린다(사진 보충 뒤 공유 갱신·재시도 의도가 모두 실패했을 때,
  /// PC `fill_one` 의 롤백과 같음). 그 사이 값·첨부가 바뀌었으면 건드리지 않는다.
  static Future<bool> clearPhotoCapture(
    String id,
    PhotoCapture capture, {
    required String attachedPhotos,
  }) async {
    final d = await db;
    final n = await d.update(
      'reports',
      {'사진_첫촬영': null, '사진_끝촬영': null, '사진_촬영수': null},
      where:
          'ID = ? AND 사진_첫촬영 IS ? AND 사진_끝촬영 IS ? AND 사진_촬영수 IS ? AND 첨부사진 = ?',
      whereArgs: [
        id,
        capture.first,
        capture.last,
        capture.count,
        attachedPhotos,
      ],
    );
    if (n > 0) invalidateCaches();
    return n > 0;
  }

  static const preUpgradeBackupKeep = 3;

  /// 앱 업데이트 뒤 처음 DB 를 열 때, 스키마를 올리기 전에 DB 파일을 복사해 둔다.
  /// 저장된 버전이 1 이상이고 [dbVersion] 보다 낮을 때만(새 설치·이미 최신은 건너뜀).
  /// 파일: `<db>.pre_v<옛 버전>.<epoch ms>.bak`, 최근 [preUpgradeBackupKeep] 개만 남긴다.
  /// 버전 없이 열어(마이그레이션 없음) WAL 을 본 파일에 합친 뒤 복사하므로 최근 쓰기도 들어간다.
  /// 되돌리기: 이 파일을 원래 이름으로 바꾸고 **그 버전의 앱**으로 연다(새 앱으로 열면 다시 올린다).
  @visibleForTesting
  static Future<String?> backupBeforeUpgrade(String path) async {
    final file = File(path);
    if (!file.existsSync()) return null;
    final probe = await openAppDatabase(path, singleInstance: false);
    int version;
    try {
      version = await probe.getVersion();
      if (version >= 1 && version < dbVersion) {
        await probe.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      }
    } finally {
      await probe.close();
    }
    if (version < 1 || version >= dbVersion) return null;
    final target =
        '$path.pre_v$version.${DateTime.now().millisecondsSinceEpoch}.bak';
    await copyDatabaseConsistent(path, target);
    final dir = file.parent;
    final name = file.uri.pathSegments.last;
    final olds = dir.listSync().whereType<File>().where((f) {
      final n = f.uri.pathSegments.last;
      return n.startsWith('$name.pre_v') && n.endsWith('.bak');
    }).toList()..sort((a, b) => _backupStamp(a).compareTo(_backupStamp(b)));
    for (final f in olds.take(
      olds.length > preUpgradeBackupKeep
          ? olds.length - preUpgradeBackupKeep
          : 0,
    )) {
      try {
        unawaited(DatabaseFiles.remove(f));
      } catch (_) {}
    }
    return target;
  }

  /// `<db>.pre_v<버전>.<epoch ms>.bak` 의 시각 부분(정렬용).
  static int _backupStamp(File f) {
    final parts = f.uri.pathSegments.last.split('.');
    return parts.length >= 2 ? int.tryParse(parts[parts.length - 2]) ?? 0 : 0;
  }

  /// 보완요청 마지막 round 1개 + 누적 횟수 + 요청자/일시 메타를 reports row 에 보존.
  /// 이전 빌드에서 잠시 존재했던 report_supplement_history 테이블은 정리한다.
  static Future<void> _addSupplementColumns(DatabaseExecutor db) async {
    for (final (col, type) in const [
      ('보완횟수', 'INTEGER DEFAULT 0'),
      ('보완_미응답', "TEXT DEFAULT 'N'"),
      ('보완_요청자', "TEXT DEFAULT ''"),
      ('보완_요청일시', "TEXT DEFAULT ''"),
      ('보완_완료일시', "TEXT DEFAULT ''"),
      ('보완_요청_내용', "TEXT DEFAULT ''"),
      ('보완_신고자_의견', "TEXT DEFAULT ''"),
    ]) {
      await addColumnIfMissing(db, 'reports', col, type);
    }
    await db.execute('DROP TABLE IF EXISTS report_supplement_history');
  }

  static Future<void> _addGeoColumns(DatabaseExecutor db) async {
    for (final (col, type) in const [
      ('주소정규화', "TEXT DEFAULT ''"),
      ('행정구역', "TEXT DEFAULT ''"),
      ('위도', 'REAL'),
      ('경도', 'REAL'),
      ('지오코딩상태', "TEXT DEFAULT ''"),
    ]) {
      await addColumnIfMissing(db, 'reports', col, type);
    }
  }

  /// 화면용 보기: 사이트 원본(reports) 위에 사용자 수정값(report_override)을 덮는다(결정 D-1, 저장 계층 재설계 R3).
  /// reports 는 원본을 담아 서버와 교환하고, 화면·통계는 이 보기를 읽는다(서버 merge 와 같은 뜻).
  /// 열이 추가될 수 있어 DB 를 열 때마다 다시 만든다. 주의: 이 보기가 참조하는 열은 DROP/RENAME 이 막히므로,
  /// 그런 마이그레이션은 먼저 `DROP VIEW IF EXISTS reports_effective` 를 해야 한다.
  static const effectiveReportsView = 'reports_effective';

  static Future<void> _ensureEffectiveView(DatabaseExecutor db) async {
    final columns = (await db.rawQuery(
      'PRAGMA table_info("reports")',
    )).map((r) => r['name'] as String).toList();
    final editable = EditorSchema.defaultDetailFields.toSet();
    // 사용자 수정 주소는 표시용이다. 좌표는 공식 신고 원본에서 읽은 값을 유지한다.
    final select = columns
        .map((c) {
          if (editable.contains(c)) {
            return 'COALESCE((SELECT o.value FROM report_override o WHERE o.ID = r.ID AND o.column_name = \'$c\'), r."$c") AS "$c"';
          }
          return 'r."$c" AS "$c"';
        })
        .join(', ');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sr_report_category_number ON reports(category, 신고번호 DESC, ID DESC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sr_report_answer ON reports(답변일)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sr_duplicate_report ON duplicate_member(report_id, group_id, is_representative)',
    );
    final indexTimer = Stopwatch()..start();
    final summaryIndex = await db.rawQuery(
      'PRAGMA index_info(sr_summary_cover)',
    );
    if (summaryIndex.isNotEmpty &&
        !summaryIndex.any((r) => r['name'] == '신고번호')) {
      await db.execute('DROP INDEX sr_summary_cover');
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sr_summary_cover ON reports(ID,category,처리상태,범칙금_과태료,감시목록,신고번호)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sr_report_watch ON reports(감시목록,ID)',
    );
    PerformanceTrace.record('db.read_index_prepare', indexTimer);
    await db.execute(
      'CREATE TEMP TABLE IF NOT EXISTS sr_read_revision(value INTEGER NOT NULL)',
    );
    await db.execute(
      'INSERT INTO temp.sr_read_revision SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM temp.sr_read_revision)',
    );
    for (final table in [
      'reports',
      'report_override',
      'duplicate_group',
      'duplicate_member',
      'sync_meta',
    ]) {
      for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
        await db.execute(
          'CREATE TEMP TRIGGER IF NOT EXISTS sr_revision_${table}_$operation AFTER $operation ON main.$table BEGIN UPDATE sr_read_revision SET value = value + 1; END',
        );
      }
    }
    // 같은 정의면 다시 만들지 않는다: 매번 DROP/CREATE 하면 열 때마다 본 DB 스키마 쓰기 잠금이 필요해,
    // 다른 연결(예: 없어진 engine이 남긴 미완료 쓰기)이 있으면 평상시 열기가 잠금 대기로 실패한다.
    final viewSql =
        'CREATE VIEW $effectiveReportsView AS SELECT $select FROM reports r';
    final existing = await db.rawQuery(
      "SELECT sql FROM sqlite_master WHERE type = 'view' AND name = ?",
      [effectiveReportsView],
    );
    if (existing.length == 1 && existing.single['sql'] == viewSql) return;
    await db.execute('DROP VIEW IF EXISTS $effectiveReportsView');
    await db.execute(viewSql);
  }

  /// v12(저장 계층 재설계 R1): 사용자 수정값·중복 판단 표. 서버 mysafety_report_override / mysafety_duplicate_decision 과 같은 구조.
  static Future<void> _createStorageTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS report_override (
        ID          TEXT NOT NULL,
        column_name TEXT NOT NULL,
        value       TEXT,
        updated_at  INTEGER NOT NULL,
        PRIMARY KEY (ID, column_name)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS duplicate_decision (
        group_id            TEXT PRIMARY KEY,
        status              TEXT NOT NULL,
        representative_mode TEXT NOT NULL,
        representative_id   TEXT,
        apply_globally      INTEGER NOT NULL,
        note                TEXT,
        updated_at          INTEGER NOT NULL
      )
    ''');
  }

  /// v13(저장 계층 재설계 R3, M-14): 옛 DB 의 처리상태·종결여부·보완_미응답 정규화를 한 번만 한다.
  /// 예전엔 DB 를 열 때마다 전 행에 돌고 오류를 삼켰다.
  /// 서버 database._normalize_processing_layers 와 같은 네 단계(NULL 은 '' 로 보고 비교 — 2026-09-25 동등성 검수로 맞춤).
  @visibleForTesting
  static Future<void> normalizeLegacyProcessingStatesForTest(
    DatabaseExecutor database,
  ) => _normalizeLegacyProcessingStates(database);

  static Future<void> _normalizeLegacyProcessingStates(
    DatabaseExecutor database,
  ) async {
    await database.execute("""
        UPDATE reports
        SET 처리상태 = 상태,
            종결여부 = 'Y',
            보완_미응답 = 'N'
        WHERE 상태 IN ('수용', '일부수용', '불수용', '기타', '답변완료', '취하', '이송')
          AND (처리상태 IS NULL OR 처리상태 IN ('', '진행', '진행중', '처리중', '검토중') OR 보완_미응답 = 'Y')
      """);
    await database.execute("""
        UPDATE reports
        SET 처리상태 = '보완요청',
            종결여부 = 'N',
            보완_미응답 = 'Y'
        WHERE 상태 = '보완요청'
          AND (처리상태 IS NULL OR 처리상태 IN ('', '진행', '진행중', '처리중', '검토중', '보완요청'))
      """);
    await database.execute("""
        UPDATE reports
        SET 처리상태 = '보완요청',
            종결여부 = 'N'
        WHERE 보완_미응답 = 'Y'
          AND IFNULL(상태, '') NOT IN ('수용', '일부수용', '불수용', '기타', '답변완료', '취하', '이송')
          AND IFNULL(처리상태, '') != '보완요청'
      """);
    await database.execute("""
        UPDATE reports
        SET 처리상태 = '처리중',
            종결여부 = 'N'
        WHERE IFNULL(상태, '') NOT IN ('수용', '일부수용', '불수용', '기타', '답변완료', '취하', '이송')
          AND IFNULL(보완_미응답, '') != 'Y'
          AND (처리상태 IS NULL OR 처리상태 IN ('', '진행', '진행중', '처리중', '검토중'))
      """);
  }

  // 죽은 코드: onUpgrade 에 물리지 않는다. 제자리 변환은 [_open] 의 체인([migrateInPlace]→[migrate17To18]→[migrate18To19])과
  // 가져오기·복원의 스테이징 올리기가 맡는다. 2026-10-17 규칙에 맞게 설명만 남기고 본체는 다음 스키마 변경 때까지 둔다.
  // ignore: unused_element
  static Future<void> _migrateLocalDatabase(
    Database db,
    int oldV,
    int newV,
  ) async {
    if (oldV < 4) {
      await addColumnIfMissing(db, 'reports', '별점', 'INTEGER');
      await addColumnIfMissing(db, 'reports', '별점사유', "TEXT DEFAULT ''");
    }
    if (oldV < 5) {
      await _createRawTable(db);
      await _migrateRawContentToSidecar(db);
    }
    if (oldV < 6) {
      await DuplicateProjectionService.createSchema(db);
    }
    if (oldV < 7) {
      await DuplicateProjectionService.createSchema(db);
    }
    if (oldV < 9) {
      await _addSupplementColumns(db);
    }
    if (oldV < 10) {
      await _addGeoColumns(db);
      await _createGeocodeCacheTable(db);
    }
    if (oldV < 11) {
      await _addPhotoCaptureColumns(db);
    }
    if (oldV < 12) {
      await _createStorageTables(db);
    }
    if (oldV < 13) {
      await _normalizeLegacyProcessingStates(db);
    }
    if (oldV < 14) {
      await _restoreReportContentFromRaw(db);
    }
    if (oldV < 15) {
      // 2026-09-25 서버↔모바일 동등성 검수: NULL 상태 보정을 서버와 같게 다시 적용하고,
      // 서버에서 가져온 예전 데이터의 차량번호(다음 줄이 붙은 값)를 서버 repair_car_numbers 와 같게 고친다.
      await _normalizeLegacyProcessingStates(db);
      await _repairCarNumbersFromRaw(db);
    }
  }

  /// 서버 maintenance_service.repair_car_numbers 와 같은 규칙: 차량번호에 `*` 가 들어간 신고를 저장된 본문 원문으로 다시 뽑는다.
  /// 예전 서버 파서는 칸이 비면 다음 줄(`* 발생일자 …`)을 번호로 가져갔다. 앱 파서는 그런 값을 만들지 않았지만
  /// 그 서버 DB 를 가져오면 들어온다. 네트워크 없음. 반환: 고친 건수.
  @visibleForTesting
  static Future<int> repairCarNumbersForTest(DatabaseExecutor db) =>
      _repairCarNumbersFromRaw(db);

  static Future<int> _repairCarNumbersFromRaw(DatabaseExecutor db) async {
    final hasRaw = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='report_raw'",
    )).isNotEmpty;
    if (!hasRaw) return 0;
    final rows = await db.rawQuery(
      'SELECT r.ID, r.차량번호, w.raw_content FROM reports r '
      'JOIN report_raw w ON w.ID = r.ID '
      "WHERE r.차량번호 LIKE '%*%'",
    );
    var fixed = 0;
    for (final row in rows) {
      final old = row['차량번호']?.toString() ?? '';
      final repaired = extractCarNumber(row['raw_content']?.toString() ?? '');
      if (repaired != old) {
        await db.update(
          'reports',
          {'차량번호': repaired},
          where: 'ID = ?',
          whereArgs: [row['ID']],
        );
        fixed++;
      }
    }
    return fixed;
  }

  /// v14(2026-09-25 파서 통일): 예전 앱은 신고내용에서 "본 신고는 안전신문고 … 신고입니다" 안내 문장을 지웠다.
  /// 서버와 같은 규칙(본문에서 `* 차량번호` 앞까지, 안내 문장 유지)으로 저장된 원문(report_raw)에서 다시 만든다. 네트워크 없음.
  /// 원문이 없는 신고는 그대로 둔다. 반환: 고친 건수.
  @visibleForTesting
  static Future<int> restoreReportContentFromRawForTest(DatabaseExecutor db) =>
      _restoreReportContentFromRaw(db);

  static Future<int> _restoreReportContentFromRaw(DatabaseExecutor db) async {
    final hasRaw = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='report_raw'",
    )).isNotEmpty;
    if (!hasRaw) return 0;
    final rows = await db.rawQuery('''
      SELECT r.ID, r.신고내용, w.raw_content FROM reports r
      JOIN report_raw w ON w.ID = r.ID
      WHERE COALESCE(w.raw_content, '') != ''
    ''');
    var fixed = 0;
    for (final row in rows) {
      final restored = reportContentOf(
        normalizeRawPayloadText(row['raw_content'] as String?),
      );
      final current = (row['신고내용'] ?? '').toString();
      // 예전 앱이 안내 문장만 지운 행만 고친다(서버에서 가져온 다른 경로의 값은 건드리지 않음).
      final withoutIntro = restored
          .replaceAll(
            RegExp(r'본 신고는 안전신문고 (?:앱의|포털의) .+? 메뉴로 접수된 신고입니다\.?\s*'),
            '',
          )
          .trim();
      if (restored == current || withoutIntro != current.trim()) continue;
      await db.update(
        'reports',
        {'신고내용': restored},
        where: 'ID = ?',
        whereArgs: [row['ID']],
      );
      fixed++;
    }
    return fixed;
  }

  /// 주정차 사진 EXIF 촬영 시각(서버 `services/photo_capture_time.py` 가 채움). 서버 detail/merge 와 같은 이름·형식.
  /// NULL = 아직 시도 안 함, 사진_촬영수 0 = 촬영 정보 없음. 서버↔모바일 교환 대상(PROJECT_RULES §3-1).
  static const photoCaptureColumns = ['사진_첫촬영', '사진_끝촬영', '사진_촬영수'];

  static Future<void> _addPhotoCaptureColumns(DatabaseExecutor db) async {
    await addColumnIfMissing(db, 'reports', '사진_첫촬영', 'TEXT');
    await addColumnIfMissing(db, 'reports', '사진_끝촬영', 'TEXT');
    await addColumnIfMissing(db, 'reports', '사진_촬영수', 'INTEGER');
  }

  static Future<void> _create(Database db, int version) => _createSchema(db);

  /// 지금 스키마의 표 전부(새 DB·이전 버전 DB 비우기가 같이 쓴다).
  static Future<void> _createSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE reports (
        ID              TEXT PRIMARY KEY,
        상태             TEXT,
        신고번호          TEXT,
        신고명            TEXT,
        신고일            TEXT,
        만족도조사여부     TEXT,
        별점             INTEGER,
        별점사유          TEXT DEFAULT '',
        감시목록          TEXT DEFAULT 'N',
        처리상태          TEXT,
        차량번호          TEXT,
        위반법규          TEXT,
        범칙금_과태료      TEXT,
        벌점             TEXT,
        처리기관          TEXT,
        처리기관코드        TEXT,
        담당자            TEXT,
        답변일            TEXT,
        발생일자          TEXT,
        발생시각          TEXT,
        위반장소          TEXT,
        주소정규화        TEXT DEFAULT '',
        행정구역          TEXT DEFAULT '',
        위도             REAL,
        경도             REAL,
        지오코딩상태      TEXT DEFAULT '',
        종결여부          TEXT DEFAULT 'N',
        신고내용          TEXT,
        처리내용          TEXT,
        지도             TEXT,
        첨부사진          TEXT,
        첨부파일          TEXT,
        보완_첨부사진       TEXT,
        보완_첨부파일       TEXT,
        category        TEXT,
        entry_value     TEXT DEFAULT '',
        ssnpc_cd        TEXT,
        ssnpc_type      TEXT,
        raw_content     TEXT DEFAULT '',
        synced_at       INTEGER,
        보완횟수         INTEGER DEFAULT 0,
        보완_미응답      TEXT DEFAULT 'N',
        보완_요청자      TEXT DEFAULT '',
        보완_요청일시    TEXT DEFAULT '',
        보완_완료일시    TEXT DEFAULT '',
        보완_요청_내용   TEXT DEFAULT '',
        보완_신고자_의견 TEXT DEFAULT '',
        사진_첫촬영       TEXT,
        사진_끝촬영       TEXT,
        사진_촬영수       INTEGER
      )
    ''');
    await _createRawTable(db);
    await _createDetailRawTable(db);
    await _createGeocodeCacheTable(db);
    await DuplicateProjectionService.createSchema(db);
    await _createStorageTables(db);
    await db.execute('''
      CREATE TABLE sync_meta (
        key   TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
  }

  static Future<void> _createRawTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS report_raw (
        ID          TEXT PRIMARY KEY,
        raw_content TEXT NOT NULL DEFAULT '',
        raw_type    TEXT NOT NULL DEFAULT '',
        saved_at    INTEGER
      )
    ''');
  }

  /// 상세 원본 표(2026-10-17 명세 1-2, 서버 mysafety_report_detail_raw 와 같은 열).
  /// 안전신문고 상세 API 응답 envelope 전체에서 result 의 신고자 키 5개만 뺀 정규 바이트를
  /// zlib 압축한 BLOB. 교환·백업은 BLOB 바이트를 그대로 옮긴다(재압축 금지).
  /// 신고 행과 1:1, 같은 ID 로 다시 받으면 덮어쓴다. 신고 행을 지우는 경로는 이 표도 같이 지운다.
  static Future<void> _createDetailRawTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS report_detail_raw (
        ID         TEXT PRIMARY KEY,
        raw_zlib   BLOB NOT NULL,
        raw_sha256 TEXT NOT NULL,
        raw_size   INTEGER NOT NULL,
        fetched_at TEXT NOT NULL,
        source     TEXT NOT NULL
      )
    ''');
  }

  static Future<void> _createGeocodeCacheTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS geocode_cache (
        주소정규화 TEXT PRIMARY KEY,
        원본주소   TEXT,
        행정구역   TEXT,
        위도      REAL,
        경도      REAL,
        상태      TEXT NOT NULL DEFAULT '',
        source    TEXT NOT NULL DEFAULT 'kakao',
        error_message TEXT DEFAULT '',
        updated_at INTEGER
      )
    ''');
  }

  static Future<void> _migrateRawContentToSidecar(Database db) async {
    try {
      await db.execute('''
        INSERT OR REPLACE INTO report_raw (ID, raw_content, raw_type, saved_at)
        SELECT ID, raw_content, '', synced_at
        FROM reports
        WHERE raw_content IS NOT NULL AND raw_content != ''
      ''');
      await db.execute(
        "UPDATE reports SET raw_content = '' WHERE raw_content IS NOT NULL AND raw_content != ''",
      );
    } catch (_) {
      // report_raw migration best-effort
    }
  }

  static int? _toEpochMillis(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    if (value is String) {
      if (value.trim().isEmpty) return null;
      return int.tryParse(value) ?? double.tryParse(value)?.toInt();
    }
    return null;
  }

  static String _stringify(dynamic value) => value?.toString() ?? '';

  static Future<Map<String, dynamic>?> _getRawPayload(
    DatabaseExecutor db,
    String reportId,
  ) async {
    final rows = await db.query(
      'report_raw',
      where: 'ID = ?',
      whereArgs: [reportId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  static Future<void> _replaceRawPayload(
    DatabaseExecutor db,
    String reportId, {
    required String rawContent,
    String rawType = '',
    int? savedAt,
  }) async {
    if (reportId.isEmpty) return;
    if (rawContent.isEmpty) {
      await db.delete('report_raw', where: 'ID = ?', whereArgs: [reportId]);
      return;
    }
    await db.insert('report_raw', {
      'ID': reportId,
      'raw_content': rawContent,
      'raw_type': rawType,
      'saved_at': savedAt,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static void _invalidateProjectRowsCache() {
    _statsCache.clear();
    _summaryCache.clear();
    _mapCache.clear();
    _mapMetaCache.clear();
    _mapEffectiveKeys.clear();
  }

  // Legacy export/detail callers still project originals. Retaining copies of
  // their full rows in a cache duplicated memory and missed status-only changes.
  static Future<List<Map<String, dynamic>>> _projectRows(
    DatabaseExecutor db,
    List<Map<String, dynamic>> rows, {
    required bool useRepresentativeRecords,
  }) => DuplicateProjectionService.projectReportRows(
    db,
    rows,
    useRepresentativeRecords: useRepresentativeRecords,
  );

  /// 계약 `change_tracked.columns` + category·entry_value(따로 비교) — 서버 CHANGE_TRACKED_COLUMNS 와 같아야 한다(테스트).
  @visibleForTesting
  static List<String> get syncedAtTrackedKeysForTest => _syncedAtTrackedKeys;

  static const _syncedAtTrackedKeys = <String>[
    '처리상태',
    '차량번호',
    '위반법규',
    '범칙금_과태료',
    '벌점',
    '처리기관',
    '처리기관코드',
    '담당자',
    '답변일',
    '발생일자',
    '발생시각',
    '위반장소',
    '종결여부',
    '신고내용',
    '처리내용',
    '지도',
    '첨부사진',
    '첨부파일',
    '보완_첨부사진',
    '보완_첨부파일',
    'category',
    'entry_value',
    '보완횟수',
    '보완_미응답',
    '보완_요청자',
    '보완_요청일시',
    '보완_완료일시',
    '보완_요청_내용',
    '보완_신고자_의견',
  ];

  // ── 신고 저장/업데이트 ─────────────────────────────────────────────────────

  /// 크롤링한 신고 1건을 저장한다(저장 계층 재설계 R3, 서버 core/storage/reports_repo.py 와 같은 규칙).
  /// - 기존 행은 사이트 열·계산 열만 UPDATE 한다. REPLACE 를 쓰지 않아 모델에 없는 열(사진 촬영 시각 등)이 지워지지 않는다.
  /// - 신고번호·신고명 같은 식별 정보는 빈 값으로 덮지 않는다.
  /// - 별점·사유·만족도조사여부는 [ratingLookup] 에 따라(결정 D-2·D-3): 사이트 값이 있으면 사이트, 조회 실패·미시도면 기존 유지,
  ///   '참여 완료' 는 되돌리지 않는다.
  /// - 변경 판정(synced_at): [_syncedAtTrackedKeys] + 본문, NULL 과 '' 는 같게. 본문·entry_value 는 이전 값이 있을 때만 비교.
  /// - 상세 원본([rawDetail]): 신고 행과 같은 트랜잭션에서 report_detail_raw 에 upsert 한다
  ///   (서버 reports_repo._save_one 과 같은 시점·같은 트랜잭션, 2026-10-17 명세 1-3).
  /// 반환: 새 신고인지, 저장으로 바뀌었는지(synced_at 을 갱신했는지 — 서버 reports_repo 의 "신규"/"변경" 판정과 같음), 저장된 synced_at.
  static Future<({bool isNew, bool changed, int syncedAt})> upsertReport(
    Report r,
    String category,
    String entryValue, {
    String rawContent = '',
    // 서버 parser 와 같게 상세 JSON 에서 뽑은 본문 원문의 종류는 'report_body'
    String rawType = 'report_body',
    RatingLookup ratingLookup = RatingLookup.notTried,
    PhotoCapture? photoCapture,
    String? ssnpcCd,
    String? ssnpcType,
    RawDetailUpsert? rawDetail,
    PersonalCaptureCommitWitness? captureCommitWitness,
  }) async {
    final d = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final code = report_category.normalizeCode(ssnpcCd, ssnpcType);
    var isNew = false;
    var changedResult = false;
    var syncedAtResult = now;
    await d.transaction((txn) async {
      final existingRows = await txn.query(
        'reports',
        where: 'ID = ?',
        whereArgs: [r.id],
        limit: 1,
      );
      final existing = existingRows.isEmpty
          ? null
          : Map<String, Object?>.from(existingRows.first);
      final watchlist = await _readWatchlist(txn);
      final geoPayload = officialGeoPayload(
        r.location,
        r.latitude,
        r.longitude,
      );

      String keepIfEmpty(String column, String value) =>
          value.isNotEmpty ? value : (existing?[column]?.toString() ?? value);

      // 분류(서버 reports_repo._classification 과 같은 규칙): 이번 응답에 코드가 없으면 저장된 코드를 지우지 않고,
      // 코드나 접수 메뉴가 있으면 5분류를 다시 정한다. 둘 다 없을 때만 호출자가 준 category 를 쓴다.
      final cd = code.ssnpcCd ?? existing?['ssnpc_cd']?.toString();
      final type = code.ssnpcCd != null
          ? code.ssnpcType
          : existing?['ssnpc_type']?.toString();
      final resolvedCategory = cd != null || entryValue.trim().isNotEmpty
          ? report_category.categoryOf(cd, type, entryValue)
          : category;

      final existingPoll = existing?['만족도조사여부']?.toString();
      final Object? rating;
      final Object? ratingCause;
      switch (ratingLookup) {
        case RatingLookup.found:
          rating = r.rating;
          ratingCause = r.ratingCause;
        case RatingLookup.failed:
          rating = r.rating ?? existing?['별점'];
          ratingCause = existing?['별점사유'] ?? r.ratingCause;
        case RatingLookup.notTried:
          rating = r.rating ?? existing?['별점'];
          ratingCause = existing == null ? r.ratingCause : existing['별점사유'];
        case RatingLookup.confirmedNone:
          rating = null;
          ratingCause = '';
      }
      // '참여 완료' 는 되돌리지 않는다 — 조회가 미참여를 확정했을 때만 예외(결정 D-3).
      final poll = ratingLookup == RatingLookup.confirmedNone
          ? '참여 가능'
          : existingPoll == '참여 완료' && r.pollStatus != '참여 완료'
          ? existingPoll
          : r.pollStatus;

      final siteRow = <String, Object?>{
        '상태': keepIfEmpty('상태', r.result),
        '신고번호': keepIfEmpty('신고번호', r.reportNumber),
        '신고명': keepIfEmpty('신고명', r.name),
        '신고일': keepIfEmpty('신고일', r.date),
        '만족도조사여부': poll,
        '별점': rating,
        '별점사유': ratingCause,
        '처리상태': r.status,
        '차량번호': r.carNumber,
        '위반법규': r.law,
        '범칙금_과태료': r.fineInfo,
        '벌점': r.penaltyPoints,
        '처리기관': r.agency,
        '처리기관코드': r.agencyCode,
        '담당자': r.manager,
        '답변일': r.responseDate,
        '발생일자': r.occurrenceDate,
        '발생시각': r.occurrenceTime,
        '위반장소': r.location,
        '종결여부': r.processingFinish,
        '신고내용': r.reportContent,
        '처리내용': r.processContent,
        '지도': r.mapImage,
        '첨부사진': r.attachedPhotos,
        '첨부파일': r.attachedFiles,
        '보완_첨부사진': r.supplementPhotos,
        '보완_첨부파일': r.supplementFiles,
        'category': resolvedCategory,
        'entry_value': entryValue,
        'ssnpc_cd': cd,
        'ssnpc_type': type,
        '보완횟수': r.supplementCount,
        '보완_미응답': r.supplementOpen ? 'Y' : 'N',
        '보완_요청자': r.supplementRequester,
        '보완_요청일시': r.supplementRequestedAt,
        '보완_완료일시': r.supplementCompletedAt,
        '보완_요청_내용': r.supplementRequest,
        '보완_신고자_의견': r.supplementOpinion,
        for (final e in geoPayload.entries) e.key: e.value,
        '감시목록': watchlist.contains(r.reportNumber) ? 'Y' : 'N',
        // 사진 촬영 시각: 트랜잭션 밖에서 읽어 온 값. 이미 있는 값은 이어받는다(변경 판정 대상 아님).
        if (photoCapture != null && existing?['사진_촬영수'] == null) ...{
          '사진_첫촬영': photoCapture.first,
          '사진_끝촬영': photoCapture.last,
          '사진_촬영수': photoCapture.count,
        },
      };

      int syncedAt = now;
      // 본문 원문: 서버 reports_repo._save_raw 와 같은 규칙 — 새 원문이 비면 기존 것을 그대로 두고(변경 아님),
      // 있으면 이전 원문과 내용·종류 중 하나라도 다를 때 변경.
      final existingRaw = await _getRawPayload(txn, r.id);
      final rawChanged =
          rawContent.trim().isNotEmpty &&
          existingRaw != null &&
          (_stringify(existingRaw['raw_content']) != rawContent ||
              _stringify(existingRaw['raw_type']) != rawType);
      if (existing != null) {
        final tracked = _syncedAtTrackedKeys.where(
          (k) => k != 'entry_value' && k != 'category',
        );
        final changed =
            tracked.any(
              (k) => _stringify(existing[k]) != _stringify(siteRow[k]),
            ) ||
            existing['category'] != resolvedCategory ||
            (_stringify(existing['entry_value']).isNotEmpty &&
                existing['entry_value'] != entryValue) ||
            // 처음 채워지는 코드는 변경 아님(17 변환 직후 가짜 변경 방지) — 이전 값이 있을 때만
            (existing['ssnpc_cd'] != null && existing['ssnpc_cd'] != cd) ||
            (existing['ssnpc_type'] != null &&
                existing['ssnpc_type'] != type) ||
            rawChanged;
        syncedAt = changed
            ? now
            : (_toEpochMillis(existing['synced_at']) ?? now);
        changedResult = changed;
        await txn.update(
          'reports',
          {...siteRow, 'synced_at': syncedAt},
          where: 'ID = ?',
          whereArgs: [r.id],
        );
      } else {
        isNew = true;
        changedResult = true;
        await txn.insert('reports', {
          'ID': r.id,
          ...siteRow,
          'raw_content': '',
          'synced_at': syncedAt,
        });
      }
      syncedAtResult = syncedAt;
      if (rawContent.trim().isNotEmpty) {
        final previousSavedAt = _toEpochMillis(existingRaw?['saved_at']);
        await _replaceRawPayload(
          txn,
          r.id,
          rawContent: rawContent,
          rawType: rawType,
          savedAt: existingRaw == null || rawChanged || previousSavedAt == null
              ? now
              : previousSavedAt,
        );
      }
      if (rawDetail != null) {
        await txn.insert('report_detail_raw', {
          'ID': r.id,
          'raw_zlib': rawDetail.zlib,
          'raw_sha256': rawDetail.sha256,
          'raw_size': rawDetail.size,
          'fetched_at': rawDetail.fetchedAt,
          'source': rawDetail.source,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      // D214: same fate as the original report/raw transaction. No witness
      // argument means the exact existing SQL path, including zero meta writes.
      final witness=captureCommitWitness;
      if(witness!=null) {
        if (witness.localDatasetId.isEmpty || witness.eventId.isEmpty) {
          throw const FormatException('capture_commit_witness_invalid');
        }
        await txn.insert('sync_meta',{'key':personalCaptureCommitKey(r.id),
          'value':jsonEncode({'local_dataset_id':witness.localDatasetId,'event_id':witness.eventId})},
          conflictAlgorithm:ConflictAlgorithm.replace);
      }
    });
    _invalidateProjectRowsCache();
    return (isNew: isNew, changed: changedResult, syncedAt: syncedAtResult);
  }

  /// 상세 원본 1건을 읽는다(없으면 null). zlib 해제·sha256 대조는 [raw_detail] 모듈이 맡는다.
  static Future<Map<String, Object?>?> getDetailRaw(String reportId) async {
    final rows = await (await db).query(
      'report_detail_raw',
      where: 'ID = ?',
      whereArgs: [reportId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Map<String, Object?>.from(rows.first);
  }

  /// DB 최적화 재파싱 저장 + 공유 캡처를 하나의 쓰기 잠금 안에서 수행한다
  /// (2026-10-17 명세 3-2, 서버 reports_repo.reparse_one·REPARSE_CAPTURE_TITLE_COLUMNS 와 같은 열 규칙).
  ///
  /// 공유 캡처 입력에 쓰는 목록 값(상태·신고번호·신고명·신고일·만족도조사여부·별점·별점사유 —
  /// 일반 동기화가 목록·만족도 조회로 채우는 열 전부)과 진행 상태(`상태`)는 같은 신고 처리
  /// 단위의 영속 lease 안에서 읽은 기존 행 스냅샷으로 채워 일반 동기화와 같은 adapter
  /// 입력이 되게 한다. 파서 출력에는
  /// 만족도 조회 값(별점·별점사유 등)이 없어 그대로 쓰면 같은 원본도 payload 가 달라져 새
  /// `completed_observation` 이 나가고 공유 최신값(특히 별점)을 덮는다.
  /// 사진 촬영 값도 lease 안에서 읽은 스냅샷을 쓴다(트랜잭션 밖에서 읽고 쓰지 않게 —
  /// 캡처(커뮤니티 쓰기)가 개인 DB 트랜잭션 밖에 있으므로 트랜잭션 안에서 다시 읽으면
  /// 캡처 입력과 달라질 수 있다).
  /// DB 목록 열 자체는 갱신하지 않는다(아래 UPDATE 에 없음 — 파서가 만드는 열만 갱신,
  /// 목록 열·사용자 override 유지, 바뀐 신고만 공유 `completed_observation`).
  ///
  /// 좌표 열(주소정규화·행정구역·위도·경도·지오코딩상태)은 파서가 만드는 값이라 일반 상세 저장
  /// ([upsertReport])과 같은 함수([officialGeoPayload])·같은 규칙으로 파싱 결과에서 계산해
  /// 쓰기 잠금(트랜잭션) 안에서 쓴다. 사진 촬영 시각 열은 읽지도 덮지도 않는다(다른 작업이 채움).
  /// 변경 판정도 [upsertReport]와 같게 좌표는 세지 않는다(쓰기는 하되 synced_at·공유 이벤트 판정 제외).
  /// 화면용 보기(reports_effective)가 수정값(report_override)을 그대로 다시 얹으므로 override 는 유지된다.
  /// [rawDetail] 이 있으면(원본 표에 없던 신고를 다시 받아온 경우) 같은 트랜잭션에서 원본 표에 upsert 한다.
  /// 반환: 바뀐 신고인지 + 공유 캡처 결과(서버 change dict·capture_result 와 같은 뜻).
  /// 신고 행이 없으면 [ReparseSkipped].
  /// DB 최적화 재파싱 기준 행(ID 행 전체, 7-4 재확인·캡처 제목용). 없으면 null.
  static Future<Map<String, Object?>?> readReparseBase(String id) async {
    final d = await db;
    final rows = await d.query(
      'reports',
      where: 'ID = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Map<String, Object?>.from(rows.first);
  }

  static Future<({bool changed, CaptureResult? cap})> reparseReportWithCapture(
    Report r,
    String category,
    String entryValue, {
    String rawContent = '',
    String rawType = 'report_body',
    String? ssnpcCd,
    String? ssnpcType,
    RawDetailUpsert? rawDetail,
    // 7-4 재확인 기준(lease 안에서 읽은 스냅샷). null 이면 여기서 읽는다.
    // 트랜잭션 안에서 다시 읽은 행의 답변일·처리내용·상태가 이 스냅샷과 다르면
    // [ReparseConflict] 를 던진다(덮지 않고 다음 회차, 시도 횟수 증가 없음).
    Map<String, Object?>? baseRow,
    required Future<CaptureResult?> Function(
      Report captureReport,
      String? photoFirst,
      String? photoLast,
    )
    capture,
  }) async {
    final d = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final code = report_category.normalizeCode(ssnpcCd, ssnpcType);
    var changedResult = false;
    CaptureResult? capResult;
    // 공유 캡처 입력의 목록 값·사진 촬영 값은 기존 행 스냅샷으로 채운다.
    // 개인 DB 트랜잭션을 잡은 채 커뮤니티 DB 에 쓰면 일반 동기화와 잠금 순서가
    // 반대가 되므로(교착 위험) 캡처(커뮤니티 쓰기)를 트랜잭션 밖에서 먼저 하고
    // 개인 DB 쓰기는 뒤 트랜잭션에서 한다 — 일반 저장과 같은 순서다.
    final base = baseRow != null
        ? Map<String, Object?>.from(baseRow)
        : await readReparseBase(r.id);
    if (base == null) throw ReparseSkipped('no_report');
    // 공유 캡처 입력의 목록 값·사진 촬영 값은 쓰기 잠금 안에서 읽은 기존 행으로 채운다 —
    // 잠금 전에 읽은 옛값·파서 기본값으로 payload 가 달라지지 않게(서버와 같음).
    final captureReport = _captureReportWithExistingTitles(r, base);
    capResult = await capture(
      captureReport,
      base['사진_첫촬영'] as String?,
      base['사진_끝촬영'] as String?,
    );
    await d.transaction((txn) async {
      final existingRows = await txn.query(
        'reports',
        where: 'ID = ?',
        whereArgs: [r.id],
        limit: 1,
      );
      if (existingRows.isEmpty) throw ReparseSkipped('no_report');
      final existing = Map<String, Object?>.from(existingRows.first);
      // 저장 직전 재확인(7-4, 서버도 같음): 다른 엔진이 그사이 이 행의
      // 답변일·처리내용·상태를 바꿨으면 저장하지 않고 다음 회차로 넘긴다.
      for (final key in const ['답변일', '처리내용', '상태']) {
        if (_stringify(existing[key]) != _stringify(base[key])) {
          throw ReparseConflict('row_changed:$key');
        }
      }
      // 목록 열은 일부러 읽지도 쓰지도 않는다 — 목록 크롤이 채운 값을 유지한다(서버와 같음).
      final cd = code.ssnpcCd ?? existing['ssnpc_cd']?.toString();
      final type = code.ssnpcCd != null
          ? code.ssnpcType
          : existing['ssnpc_type']?.toString();
      final resolvedCategory = cd != null || entryValue.trim().isNotEmpty
          ? report_category.categoryOf(cd, type, entryValue)
          : category;
      // 좌표는 파서 결과에서 계산한다 — 일반 저장과 같은 함수·같은 규칙(위 트랜잭션 안에서).
      final geoPayload = officialGeoPayload(
        r.location,
        r.latitude,
        r.longitude,
      );
      final siteRow = <String, Object?>{
        '처리상태': r.status,
        '차량번호': r.carNumber,
        '위반법규': r.law,
        '범칙금_과태료': r.fineInfo,
        '벌점': r.penaltyPoints,
        '처리기관': r.agency,
        '처리기관코드': r.agencyCode,
        '담당자': r.manager,
        '답변일': r.responseDate,
        '발생일자': r.occurrenceDate,
        '발생시각': r.occurrenceTime,
        '위반장소': r.location,
        '종결여부': r.processingFinish,
        '신고내용': r.reportContent,
        '처리내용': r.processContent,
        '지도': r.mapImage,
        '첨부사진': r.attachedPhotos,
        '첨부파일': r.attachedFiles,
        '보완_첨부사진': r.supplementPhotos,
        '보완_첨부파일': r.supplementFiles,
        'category': resolvedCategory,
        'entry_value': entryValue,
        'ssnpc_cd': cd,
        'ssnpc_type': type,
        '보완횟수': r.supplementCount,
        '보완_미응답': r.supplementOpen ? 'Y' : 'N',
        '보완_요청자': r.supplementRequester,
        '보완_요청일시': r.supplementRequestedAt,
        '보완_완료일시': r.supplementCompletedAt,
        '보완_요청_내용': r.supplementRequest,
        '보완_신고자_의견': r.supplementOpinion,
        for (final e in geoPayload.entries) e.key: e.value,
      };
      final existingRaw = await _getRawPayload(txn, r.id);
      final rawChanged =
          rawContent.trim().isNotEmpty &&
          existingRaw != null &&
          (_stringify(existingRaw['raw_content']) != rawContent ||
              _stringify(existingRaw['raw_type']) != rawType);
      bool cellChanged(String key) =>
          _stringify(existing[key]) != _stringify(siteRow[key]);
      // 처음 채워지는 코드는 변경 아님(서버 _classification_changed 와 같음).
      final classificationChanged =
          existing['category'] != resolvedCategory ||
          (_stringify(existing['entry_value']).isNotEmpty &&
              existing['entry_value'] != entryValue) ||
          (existing['ssnpc_cd'] != null && existing['ssnpc_cd'] != cd) ||
          (existing['ssnpc_type'] != null && existing['ssnpc_type'] != type);
      // 좌표는 쓰되 변경 판정에는 넣지 않는다 — 일반 저장([upsertReport]의
      // [_syncedAtTrackedKeys], 서버 CHANGE_TRACKED)와 같은 규칙.
      const geoKeys = {'주소정규화', '행정구역', '위도', '경도', '지오코딩상태'};
      final changed =
          classificationChanged ||
          siteRow.keys.where((k) => !geoKeys.contains(k)).any(cellChanged) ||
          rawChanged;
      changedResult = changed;
      await txn.update(
        'reports',
        {...siteRow, 'synced_at': changed ? now : existing['synced_at']},
        where: 'ID = ?',
        whereArgs: [r.id],
      );
      if (rawContent.trim().isNotEmpty) {
        final previousSavedAt = _toEpochMillis(existingRaw?['saved_at']);
        await _replaceRawPayload(
          txn,
          r.id,
          rawContent: rawContent,
          rawType: rawType,
          savedAt: existingRaw == null || rawChanged || previousSavedAt == null
              ? now
              : previousSavedAt,
        );
      }
      if (rawDetail != null) {
        await txn.insert('report_detail_raw', {
          'ID': r.id,
          'raw_zlib': rawDetail.zlib,
          'raw_sha256': rawDetail.sha256,
          'raw_size': rawDetail.size,
          'fetched_at': rawDetail.fetchedAt,
          'source': rawDetail.source,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      // D214 separate reparse hunk: the real capture callback produced this
      // nonce BEFORE the personal transaction; post-save marking must prove
      // this transaction too. Null/legacy test callbacks add no SQL.
      final eventId=capResult?.eventId, local=capResult?.localDatasetId;
      if(eventId!=null && local!=null) {
        if (eventId.isEmpty || local.isEmpty) {
          throw const FormatException('capture_commit_witness_invalid');
        }
        await txn.insert('sync_meta',{'key':personalCaptureCommitKey(r.id),
          'value':jsonEncode({'local_dataset_id':local,'event_id':eventId})},
          conflictAlgorithm:ConflictAlgorithm.replace);
      }
    });
    if (changedResult) _invalidateProjectRowsCache();
    return (changed: changedResult, cap: capResult);
  }

  /// 재파싱 공유 캡처 입력용 Report: 목록 열 7종은 기존 행의 비어 있지 않은 값만으로
  /// 채운다(서버 reports_repo.reparse_one·REPARSE_CAPTURE_TITLE_COLUMNS 와 같은 집합 —
  /// 상태·신고번호·신고명·신고일·만족도조사여부·별점·별점사유, 파서 title_fields 는 버림).
  /// 열별 규칙도 서버 community_capture.build_adapter_input 과 같게 한다:
  /// 별점은 기존 행에서만 읽어 비면 NULL(파서 점수로 메우지 않음), 신고일·신고번호는
  /// 기존이 비면 상세 값(재파싱 파서는 목록 없이 상세만으로 만드니 r.date·r.reportNumber 가
  /// 곧 상세 값), 신고명은 기존 행만(비면 빈 값), 진행 상태(`상태`)는 기존이 없으면 파서 값.
  /// 만족도조사여부·별점사유는 어댑터 입력에 쓰이지 않지만(서버도 읽지 않음) 같은 집합이라
  /// 기존 값만 둔다.
  static Report _captureReportWithExistingTitles(
    Report r,
    Map<String, Object?> existing,
  ) {
    String keptDetail(String column, String parsed) {
      final v = existing[column]?.toString() ?? '';
      return v.isNotEmpty ? v : parsed;
    }

    String keptExistingOnly(String column) {
      final v = existing[column]?.toString() ?? '';
      return v.isNotEmpty ? v : '';
    }

    int? keptRatingOnly() {
      final v = existing['별점'];
      if (v == null) return null;
      if (v.toString().trim().isEmpty) return null;
      return int.tryParse(v.toString().trim());
    }

    final rating = keptRatingOnly();
    return r.copyWith(
      result: keptDetail('상태', r.result),
      reportNumber: keptDetail('신고번호', r.reportNumber),
      name: keptExistingOnly('신고명'),
      date: keptDetail('신고일', r.date),
      pollStatus: keptExistingOnly('만족도조사여부'),
      rating: rating,
      clearRating: rating == null,
      ratingCause: keptExistingOnly('별점사유'),
    );
  }

  static Future<Set<String>> _readWatchlist(DatabaseExecutor db) async {
    final rows = await db.query(
      'sync_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: ['watchlist'],
    );
    final raw = rows.isEmpty ? '' : (rows.first['value']?.toString() ?? '');
    return raw
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
  }

  // ── 신고 조회 ─────────────────────────────────────────────────────────────

  /// 리스트 로드용 청크 조회.
  ///
  /// sqflite 는 쿼리 결과 전체를 하나의 연속 DirectByteBuffer 로 직렬화해
  /// MethodChannel 로 넘긴다. 신고가 수천~수만 건 쌓이면 이 단일 버퍼가 커져
  /// `OutOfMemoryError`(ByteBuffer.allocateDirect) 로 죽는다.
  /// ID(PRIMARY KEY) 기준 keyset 페이지네이션으로 나눠 읽어 Dart 리스트에 누적하면
  /// per-query 버퍼가 작게 유지된다. 최종 정렬/집계는 호출부에서 다시 하므로
  /// 여기서는 조회 순서(ID)만 유지해도 결과가 동일하다.
  static const int _kListChunkSize = 1000;

  static Future<List<Map<String, dynamic>>> _queryReportsChunked(
    DatabaseExecutor d, {
    String? where,
    List<dynamic>? whereArgs,
  }) async {
    final all = <Map<String, dynamic>>[];
    String? lastId;
    while (true) {
      final clauses = <String>[];
      final args = <dynamic>[];
      if (where != null && where.trim().isNotEmpty) {
        clauses.add('($where)');
        if (whereArgs != null) args.addAll(whereArgs);
      }
      if (lastId != null) {
        clauses.add('ID > ?');
        args.add(lastId);
      }
      final rows = await d.query(
        effectiveReportsView,
        where: clauses.isEmpty ? null : clauses.join(' AND '),
        whereArgs: args.isEmpty ? null : args,
        orderBy: 'ID',
        limit: _kListChunkSize,
      );
      all.addAll(rows);
      if (rows.length < _kListChunkSize) break;
      final next = rows.last['ID'];
      if (next is! String || next.isEmpty) break;
      lastId = next;
    }
    return all;
  }

  static String? _agencyLookupKey;
  static String? _dupPlateLookupKey;
  static Future<void> _ensureAgencyLookup(
    Database connection, {
    DatabaseExecutor? executor,
  }) async {
    Future<void> prepare(DatabaseExecutor d) async {
      final key =
          '${identityHashCode(connection)}:${await _readRevision(d)}:${identityHashCode(AgencyRegistry.cacheVersion)}';
      if (_agencyLookupKey == key) return;
      await d.execute(
        'CREATE TEMP TABLE IF NOT EXISTS sr_agencies(code TEXT, raw TEXT, display TEXT, stats_key TEXT, PRIMARY KEY(code,raw))',
      );
      await d.delete('sr_agencies');
      final rows = await d.rawQuery(
        "SELECT DISTINCT IFNULL(처리기관코드,'') AS code, IFNULL(처리기관,'') AS raw FROM $effectiveReportsView",
      );
      final batch = d.batch();
      for (final row in rows) {
        batch.insert('sr_agencies', {
          'code': row['code'],
          'raw': row['raw'],
          'display': registryDisplayAgency(row['code'], row['raw'] as String),
          'stats_key': registryKeyedAgency(
            row['code'],
            row['raw'] as String,
          ).key,
        });
      }
      await batch.commit(noResult: true);
      _agencyLookupKey = key;
    }

    try {
      if (executor != null) {
        await prepare(executor);
      } else {
        await connection.transaction(prepare);
      }
    } catch (_) {
      _agencyLookupKey = null;
      rethrow;
    }
  }

  /// Only distinct short metadata; raw_content and report bodies are not read.
  static Future<({List<String> statuses, List<String> laws})>
  getFilterOptions() => runBackgroundWork(() async {
    final d = await db;
    final statuses = await d.rawQuery(
      "SELECT DISTINCT trim(IFNULL(처리상태,'')) AS value FROM $effectiveReportsView",
    );
    final laws = await d.rawQuery(
      "SELECT DISTINCT trim(IFNULL(위반법규,'')) AS value FROM $effectiveReportsView",
    );
    return (
      statuses: statuses.map((r) => r['value'] as String).toList(),
      laws: [
        if (laws.any((r) => readLaws(r['value']).isEmpty)) '',
        ...availableLawValues(laws.map((r) => r['value'])),
      ],
    );
  });

  static Future<({List<Report> reports, int total})> getReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) => runBackgroundWork(() async {
    if (page < 0 || pageSize < 1 || pageSize > 200) {
      throw ArgumentError('잘못된 페이지');
    }
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final connection = await db;
    return connection
        .transaction((d) async {
          if (isCancelled?.call() == true) throw const QueryCancelled();
          var agencyExpression = "trim(IFNULL(처리기관,''))";
          if (filter.agencyKey.isNotEmpty ||
              filter.agency.isNotEmpty ||
              filter.onlyPolice ||
              filter.excludePolice) {
            await _ensureAgencyLookup(connection, executor: d);
            agencyExpression =
                "(SELECT display FROM temp.sr_agencies a WHERE a.code = IFNULL(r.처리기관코드,'') AND a.raw = IFNULL(r.처리기관,''))";
          }
          List<String>? lawValues;
          if (filter.law.isNotEmpty) {
            // Resolve inside the count/page read transaction. No persistent index,
            // no schema migration, and no filtering after LIMIT.
            final distinct = await d.rawQuery(
              'SELECT DISTINCT CAST(위반법규 AS BLOB) AS value FROM $effectiveReportsView',
            );
            lawValues = distinct
                .map((r) => lawSqlRawValue(r['value']))
                .where(
                  (value) => filter.lawExact
                      ? matchesLawKeys(value, filter.law)
                      : matchesLaws(value, filter.law),
                )
                .toList();
          }
          List<String>? managerValues;
          if (filter.managerExact) {
            final distinct = await d.rawQuery(
              'SELECT DISTINCT CAST(담당자 AS BLOB) AS value FROM $effectiveReportsView',
            );
            managerValues = distinct
                .map((r) => lawSqlRawValue(r['value']))
                .where(
                  (value) =>
                      ReportFilterSpec.matchesExactText(value, filter.manager),
                )
                .toList();
          }
          final displaySearch = ReportDisplaySearch(filter);
          final q = ReportQuery(
            displaySearch.rawFilter,
            agencyExpression: agencyExpression,
            lawValues: lawValues,
            managerValues: managerValues,
          );
          if (displaySearch.isActive) {
            await _ensureDisplaySearchLookup(
              connection,
              d,
              displaySearch,
              isCancelled: isCancelled,
            );
            q.clauses.add(
              'EXISTS (SELECT 1 FROM temp.sr_display_search_match m WHERE m.id=r.ID)',
            );
          }
          if (answerYear != null && answerYear != 'all') {
            q.clauses.add('r.답변일 LIKE ?');
            q.args.add('$answerYear%');
          }
          if (sort != ReportSort.defaults &&
              sort.field != ReportSortField.duplicateCount) {
            await _ensureReportSortLookup(connection, d);
          }
          if (scope == 'duplicates') {
            return _getDuplicatePage(
              connection,
              d,
              page,
              pageSize,
              excludeWithdraw,
              q,
              compact: compact,
              sort: sort,
              groupPage: groupPage,
            );
          }
          if (metric != null) {
            final condition = switch (metric) {
              final value when value.startsWith('stats:') =>
                ReportPolicy.sqlTableDisposition(value.substring(6)),
              '전체' => '1=1',
              // 대시보드 막대·타일과 같은 규칙(ReportPolicy, 서버 대시보드와 같음)
              '보완 요청' => ReportPolicy.sqlStatusIs(
                '처리상태',
                ReportPolicy.supplementStatus,
              ),
              '처리 중' => ReportPolicy.sqlListStatusFilter(
                '처리상태',
                ReportPolicy.processingLabel,
              ),
              '수용' => ReportPolicy.sqlStatusIs('처리상태', '수용'),
              '일부수용' => ReportPolicy.sqlStatusIs('처리상태', '일부수용'),
              '불수용/기타' => ReportPolicy.sqlListStatusFilter('처리상태', '불수용'),
              '취하' => ReportPolicy.sqlStatusIs(
                '처리상태',
                ReportPolicy.withdrawnStatus,
              ),
              'traffic:과태료' => ReportPolicy.sqlHasFine('범칙금_과태료'),
              'traffic:경고/범칙금' => ReportPolicy.sqlHasWarning('범칙금_과태료'),
              'traffic:불수용' => ReportPolicy.sqlListStatusFilter('처리상태', '불수용'),
              'traffic:과태료 미확인' => ReportPolicy.sqlFineUnknown(
                '범칙금_과태료',
                '처리상태',
              ),
              _ => throw ArgumentError('알 수 없는 요약 항목'),
            };
            q.clauses.add(condition);
          }
          q.clauses.add(_representativeWhere(useRepresentativeRecords));
          if (scope == 'watchlist') {
            q.clauses.add(_watchWhere(useRepresentativeRecords));
          }
          if (scope == 'missing') {
            await _ensureMissingLookup(connection, executor: d);
            q.clauses.add(
              'EXISTS (SELECT 1 FROM temp.sr_missing_addresses m WHERE m.ID=r.ID${missingAddress == null ? "" : " AND m.address_key = ?"})',
            );
            if (missingAddress != null) q.args.add(missingAddress);
          }
          if (scope == 'recent') {
            final today = DateTime.now();
            String date(DateTime t) =>
                '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
            q.clauses.add(
              "${ReportPolicy.sqlListStatusFilter('처리상태', '완료')} AND 답변일>=? AND 답변일<=?",
            );
            q.args.addAll([
              date(today.subtract(const Duration(days: 3))),
              '${date(today)} 99',
            ]);
          }
          if (scope == 'rating') {
            q.clauses.add("trim(IFNULL(만족도조사여부,'')) NOT IN ('참여 완료','참여 불가')");
            q.clauses.add(
              ReportPolicy.sqlNotIn(ReportPolicy.sqlNorm('처리상태'), const [
                '취하',
                '답변 대기',
                ...ReportPolicy.processingOrder,
              ]),
            );
          }
          if (category != 'all') {
            q.clauses.add('category = ?');
            q.args.add(category);
          }
          if (excludeWithdraw) {
            q.clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
          }
          final count = await PerformanceTrace.sql(
            'list.sql_count',
            () => d.rawQuery(
              'SELECT COUNT(*) AS n FROM $effectiveReportsView r WHERE ${q.where}',
              q.args,
            ),
          );
          final sortJoin = sort == ReportSort.defaults
              ? ''
              : 'LEFT JOIN temp.sr_report_sort sv ON sv.sort_id=r.ID';
          final order = sort == ReportSort.defaults
              ? (scope == 'recent'
                    ? 'CAST(synced_at AS INTEGER) DESC, 답변일 DESC, 신고번호 DESC, r.ID DESC'
                    : '신고번호 DESC, r.ID DESC')
              : sort.orderBy('sv.${sort.field.column}');
          final rows = await PerformanceTrace.sql(
            'list.sql_page',
            () => d.rawQuery(
              'SELECT ${compact ? _listCardSelect : 'r.*'} FROM $effectiveReportsView r $sortJoin WHERE ${q.where} ORDER BY $order LIMIT ? OFFSET ?',
              [...q.args, pageSize, page * pageSize],
            ),
          );
          return (
            reports: PerformanceTrace.sync(
              'list.report_objects',
              () => rows
                  .map((r) => _rowToReport(r, detailLoaded: !compact))
                  .toList(),
            ),
            total: count.first['n'] as int,
          );
        }, exclusive: false)
        .catchError((Object error, StackTrace stack) {
          // 뒤의 COUNT/정렬 조회가 실패해 TEMP 변경까지 rollback된 경우도
          // 완료 표시를 버린다. 다음 요청은 부분/이전 ID 표를 재사용하지 않는다.
          _displaySearchLookupKey = null;
          Error.throwWithStackTrace(error, stack);
        });
  });

  /// 목록 카드·선택 동작·별점 판정이 쓰는 열(SQ-P06). 긴 본문(신고내용·처리내용·보완 내용)과
  /// 첨부·지도 URL, 매핑하지 않는 원문 열은 읽지 않는다. 상세 시트는 열 때 한 건을 다시 읽는다
  /// ([Report.detailLoaded] false → `showReportDetailSheet` 가 [getReport] 로 채운다).
  static const listCardColumns = <String>[
    'ID',
    '신고번호',
    '신고명',
    '신고일',
    '답변일',
    '처리기관',
    '처리기관코드',
    '담당자',
    '처리상태',
    '상태',
    '범칙금_과태료',
    '벌점',
    '차량번호',
    '위반법규',
    '위반장소',
    '발생일자',
    '발생시각',
    '만족도조사여부',
    '종결여부',
    '별점',
    '별점사유',
    'category',
    // fine_estimate(row-estimate, 2026-10-12): 목록 카드의 추정 과태료 판정용(작은 텍스트 열만,
    // 본문·첨부·지도 URL 은 그대로 뺀다). stats_columns·exportReportColumns 와 같은 열.
    'entry_value',
    'ssnpc_cd',
    'ssnpc_type',
    '사진_첫촬영',
    '사진_끝촬영',
    'synced_at',
    '보완횟수',
    '보완_미응답',
    '보완_요청자',
    '보완_요청일시',
    '보완_완료일시',
  ];
  static final String _listCardSelect = listCardColumns
      .map((c) => 'r."$c"')
      .join(', ');

  static String? _sortLookupKey;

  static (int, String, String)? _displaySearchLookupKey;
  static Future<void> _ensureDisplaySearchLookup(
    Database connection,
    DatabaseExecutor d,
    ReportDisplaySearch search, {
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => closeRequested || (isCancelled?.call() ?? false);
    if (cancelled()) throw const QueryCancelled();
    final key = (
      identityHashCode(connection),
      await _readRevision(d),
      search.cacheKey,
    );
    if (_displaySearchLookupKey == key) return;
    // 실패·취소로 트랜잭션이 rollback돼도 예전 ID 표를 새 질의의 결과로
    // 재사용하지 않는다. 완료한 데이터 세대·질의에 대해서만 캐시를 게시한다.
    _displaySearchLookupKey = null;
    await rebuildDisplaySearchMatches(d, search, isCancelled: cancelled);
    if (cancelled()) throw const QueryCancelled();
    _displaySearchLookupKey = key;
  }

  static Future<void> _ensureReportSortLookup(
    Database connection,
    DatabaseExecutor d,
  ) async {
    final key = '${identityHashCode(connection)}:${await _readRevision(d)}';
    if (_sortLookupKey == key) return;
    await createReportSortTable(d, 'sr_report_sort', temporary: true);
    await d.delete('sr_report_sort');
    String? after;
    while (true) {
      final rows = await d.rawQuery(
        'SELECT $_listCardSelect FROM $effectiveReportsView r '
        '${after == null ? '' : 'WHERE r.ID>?'} ORDER BY r.ID LIMIT 1000',
        [?after],
      );
      if (rows.isEmpty) break;
      final batch = d.batch();
      for (final row in rows) {
        batch.insert('sr_report_sort', reportSortValues(row));
      }
      await batch.commit(noResult: true);
      after = rows.last['ID'].toString();
    }
    await indexReportSortTable(d, 'sr_report_sort', temporary: true);
    _sortLookupKey = key;
  }

  static const _dupPlateLookupTable = 'sr_dup_plate_lookup';

  /// `scope: 'duplicates'` 가 쓰는 번호판 그룹 lookup([_getDuplicatePage])을 [d] 위에 TEMP
  /// 테이블로 준비한다. 그룹핑 키는 `normalize_plate(차량번호)`(PC `_plate_group_key` 와 같은 뜻)인데,
  /// 그 사용자 정의 SQL 함수는 sqflite(FFI 포함) 연결에 등록할 공개 API가 없다(자세한 설명은
  /// [PlateGroupSql] docstring) — 그래서 함수가 등록된 보조 연결에서 한 번 계산한 뒤, **원문
  /// 차량번호 → 그룹 집계** 매핑만 평범한 TEMP 테이블로 복사해 온다. 이후 [d] 위의 쿼리는 전부
  /// `r.차량번호 = dv.$_colRawPlate`(일반 문자열 비교)로 조인하므로 [q.where] 의 기관 필터
  /// (`temp.sr_agencies`)·페이지네이션과 그대로 같은 트랜잭션에서 돈다.
  ///
  /// `_agencyLookupKey` 와 같은 캐시 규칙(연결 identity + 쓰기 revision + 조건)으로, 같은 조건의
  /// 반복 호출(페이지 넘기기)마다 전체 테이블을 다시 정규화하지 않는다.
  static const _colRawPlate = 'raw_plate';

  static Future<void> _ensureDuplicatePlateLookup(
    Database connection,
    DatabaseExecutor d,
    bool excludeWithdraw,
  ) async {
    final key =
        '${identityHashCode(connection)}:${await _readRevision(d)}:$excludeWithdraw';
    if (_dupPlateLookupKey == key) return;
    await d.execute(
      'CREATE TEMP TABLE IF NOT EXISTS $_dupPlateLookupTable('
      '$_colRawPlate TEXT PRIMARY KEY, plate_key TEXT NOT NULL, '
      'total_count INTEGER NOT NULL, valid_count INTEGER NOT NULL, '
      'max_report_no TEXT)',
    );
    await d.delete(_dupPlateLookupTable);
    final withdraw = excludeWithdraw
        ? "AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}"
        : '';
    final path = await getDbPath();
    final lookup = await PlateGroupSql.selectAsync(path, '''
      WITH dv AS (
        SELECT normalize_plate(차량번호) AS plate_key, COUNT(*) AS total_count,
          SUM(CASE WHEN ${ReportPolicy.sqlNotWithdrawn('처리상태')} THEN 1 ELSE 0 END) AS valid_count,
          MAX(신고번호) AS max_report_no FROM $effectiveReportsView
        WHERE 차량번호 != '' $withdraw GROUP BY plate_key HAVING COUNT(*) >= 2
      )
      SELECT DISTINCT r.차량번호 AS $_colRawPlate, dv.plate_key, dv.total_count,
        dv.valid_count, dv.max_report_no
      FROM $effectiveReportsView r
      JOIN dv ON normalize_plate(r.차량번호) = dv.plate_key
      WHERE r.차량번호 != '' $withdraw
    ''');
    final batch = d.batch();
    for (final row in lookup) {
      batch.insert(_dupPlateLookupTable, {
        _colRawPlate: row[_colRawPlate],
        'plate_key': row['plate_key'],
        'total_count': row['total_count'],
        'valid_count': row['valid_count'],
        'max_report_no': row['max_report_no'],
      });
    }
    await batch.commit(noResult: true);
    _dupPlateLookupKey = key;
  }

  static Future<({List<Report> reports, int total})> _getDuplicatePage(
    Database connection,
    DatabaseExecutor d,
    int page,
    int pageSize,
    bool excludeWithdraw,
    ReportQuery q, {
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) async {
    final withdraw = excludeWithdraw
        ? "AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}"
        : '';
    await _ensureDuplicatePlateLookup(connection, d, excludeWithdraw);
    final join =
        'JOIN temp.$_dupPlateLookupTable dv ON r.차량번호 = dv.$_colRawPlate';
    if (groupPage) {
      final sortJoin =
          sort == ReportSort.defaults ||
              sort.field == ReportSortField.duplicateCount
          ? ''
          : 'LEFT JOIN temp.sr_report_sort sv ON sv.sort_id=r.ID';
      final value = sort.field == ReportSortField.duplicateCount
          ? 'dv.total_count'
          : sort == ReportSort.defaults
          ? 'r.신고번호'
          : 'sv.${sort.field.column}';
      final cte =
          'WITH eligible AS (SELECT r.ID,dv.plate_key,dv.max_report_no, '
          'dv.total_count,dv.valid_count,$value AS row_value FROM $effectiveReportsView r '
          '$join $sortJoin WHERE ${q.where} $withdraw), '
          'groups AS (SELECT plate_key,MAX(max_report_no) AS default_no, '
          '${sort.ascending ? 'MIN' : 'MAX'}(row_value) AS sort_value FROM eligible GROUP BY plate_key)';
      final groupOrder = sort.orderBy(
        'sort_value',
        fallback: 'default_no DESC,plate_key ASC',
      );
      final count = await d.rawQuery(
        '$cte SELECT COUNT(*) AS n FROM groups',
        q.args,
      );
      final rows = await d.rawQuery(
        '$cte, picked AS (SELECT * FROM groups ORDER BY $groupOrder LIMIT ? OFFSET ?) '
        'SELECT ${compact ? _listCardSelect : 'r.*'},e.total_count,e.valid_count '
        'FROM picked g JOIN eligible e ON e.plate_key=g.plate_key JOIN $effectiveReportsView r ON r.ID=e.ID '
        'ORDER BY ${sort.orderBy('g.sort_value', fallback: 'g.default_no DESC,g.plate_key ASC')}, '
        '${sort.orderBy('e.row_value')}',
        [...q.args, pageSize, page * pageSize],
      );
      return (
        reports: rows
            .map((r) => _rowToReportWithCounts(r, detailLoaded: !compact))
            .toList(),
        total: count.single['n'] as int,
      );
    }
    final count = await d.rawQuery(
      'SELECT COUNT(*) AS n FROM $effectiveReportsView r $join WHERE ${q.where} $withdraw',
      q.args,
    );
    final rows = await d.rawQuery(
      'SELECT ${compact ? _listCardSelect : 'r.*'}, dv.total_count, dv.valid_count '
      'FROM $effectiveReportsView r $join WHERE ${q.where} $withdraw '
      'ORDER BY dv.max_report_no DESC, dv.plate_key ASC, r.신고번호 DESC, r.ID DESC LIMIT ? OFFSET ?',
      [...q.args, pageSize, page * pageSize],
    );
    return (
      reports: rows
          .map((r) => _rowToReportWithCounts(r, detailLoaded: !compact))
          .toList(),
      total: (count.first['n'] as int?) ?? 0,
    );
  }

  static Future<List<Report>> getReportsByCategory(
    String category, {
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final d = await db;
    var where = 'category = ?';
    final args = <dynamic>[category];
    if (excludeWithdraw) {
      where += ' AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}';
    }
    final rows = await _queryReportsChunked(d, where: where, whereArgs: args);
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  static Future<List<Report>> getAllReports({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final d = await db;
    final rows = await _queryReportsChunked(
      d,
      where: excludeWithdraw ? ReportPolicy.sqlNotWithdrawn('처리상태') : null,
    );
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  /// 엑셀 내보내기가 시트에 쓰는 값을 만드는 데 필요한 열(SQ-P03). 처리기관코드는 기관 표시명 해석에 쓴다.
  @visibleForTesting
  static const exportReportColumns = <String>[
    'ID',
    '상태',
    '신고번호',
    '신고명',
    '신고일',
    '처리상태',
    '차량번호',
    '위반법규',
    '범칙금_과태료',
    '벌점',
    '처리기관',
    '처리기관코드',
    '담당자',
    '답변일',
    '발생일자',
    '발생시각',
    '위반장소',
    '종결여부',
    '신고내용',
    '처리내용',
    '지도',
    '첨부사진',
    '첨부파일',
    '보완_첨부사진',
    '보완_첨부파일',
    '만족도조사여부',
    '별점',
    '별점사유',
    // fine_estimate(row-estimate, 2026-10-12): 엑셀/CSV의 "추정 금액"·"추정 근거" 열 계산용
    // (listCardColumns·_statsColumns 와 같은 열). 시트에 그대로 쓰지 않는다 — excelExportRowValues 가 소비.
    'category',
    'entry_value',
    'ssnpc_cd',
    'ssnpc_type',
    '사진_첫촬영',
    '사진_끝촬영',
  ];

  static String _exportWhere(bool excludeWithdraw) => excludeWithdraw
      ? 'category = ? AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}'
      : 'category = ?';

  /// 엑셀 내보내기 진행률의 분모. [readReportsForExport] 와 같은 조건이다.
  static Future<int> countReportsForExport(
    String category, {
    bool excludeWithdraw = false,
  }) => runBackgroundWork(() async {
    final d = await db;
    final rows = await d.rawQuery(
      'SELECT COUNT(*) AS n FROM $effectiveReportsView WHERE ${_exportWhere(excludeWithdraw)}',
      [category],
    );
    return (rows.first['n'] as int?) ?? 0;
  });

  /// 엑셀 내보내기 전용 페이지 읽기(SQ-P03).
  ///
  /// [getReportsByCategory] 와 같은 조건·같은 순서(ID 오름차순 keyset, [_kListChunkSize] 행)로 읽되,
  /// [exportReportColumns] 만 읽고 페이지마다 같은 변환([_rowToReport])을 거친 [Report] 를 [onPage] 로 넘긴다.
  /// 전체 목록을 만들지 않는다. 신고번호 정렬은 호출자가 모든 페이지를 받은 뒤 같은 비교로 한다.
  /// 내보내기는 대표건 투영을 쓰지 않는다(useRepresentativeRecords=false 이면 [_projectRows] 는 행을 그대로 돌려준다).
  /// 페이지 경계에서 [isCancelled] 또는 연결 닫기 요청이면 [QueryCancelled] 로 멈춘다.
  static Future<void> readReportsForExport(
    String category, {
    bool excludeWithdraw = false,
    required FutureOr<void> Function(List<Report> page) onPage,
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    final d = await db;
    final available = (await d.rawQuery(
      'PRAGMA table_info("$effectiveReportsView")',
    )).map((r) => r['name'] as String).toSet();
    // 예전 DB 에 없는 열은 SELECT * 에서처럼 NULL(→ 같은 기본값)로 둔다.
    final columns = [
      for (final c in exportReportColumns)
        if (available.contains(c)) '"$c"',
    ].join(', ');
    String? lastId;
    while (true) {
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      final rows = await d.rawQuery(
        'SELECT $columns FROM $effectiveReportsView '
        'WHERE (${_exportWhere(excludeWithdraw)})${lastId == null ? '' : ' AND ID > ?'} '
        'ORDER BY ID LIMIT ?',
        [category, ?lastId, _kListChunkSize],
      );
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      await onPage(rows.map(_rowToReport).toList(growable: false));
      if (rows.length < _kListChunkSize) break;
      final next = rows.last['ID'];
      if (next is! String || next.isEmpty) break;
      lastId = next;
    }
  });

  /// 동기화 엔진이 다시 받을 신고를 고를 때 쓰는 사이트 원본 상태(수정값 제외, 필요한 열만 — M-17).
  static Future<
    Map<String, ({String status, String finished, String supplementOpen})>
  >
  getSyncStates() async {
    final d = await db;
    final rows = await d.query(
      'reports',
      columns: ['ID', '처리상태', '종결여부', '보완_미응답'],
    );
    return {
      for (final r in rows)
        r['ID'] as String: (
          status: _stringify(r['처리상태']),
          finished: _stringify(r['종결여부']),
          supplementOpen: _stringify(r['보완_미응답']),
        ),
    };
  }

  static Future<Report?> getReport(String cNo) async {
    final d = await db;
    final rows = await d.query(
      effectiveReportsView,
      where: 'ID = ?',
      whereArgs: [cNo],
    );
    return rows.isEmpty ? null : _rowToReport(rows.first);
  }

  /// 신고번호(STTEMNT_NO, SPP-...)로 DB 조회. 단건 자동 sync 용.
  static Future<Report?> getReportByNumber(String reportNumber) async {
    final d = await db;
    final rows = await d.query(
      effectiveReportsView,
      where: '신고번호 = ?',
      whereArgs: [reportNumber],
      limit: 1,
    );
    return rows.isEmpty ? null : _rowToReport(rows.first);
  }

  static Future<void> updateReportRatingByNumber(
    String reportNumber, {
    required String pollStatus,
    int? rating,
    String? ratingCause,
  }) async {
    final d = await db;
    final values = <String, Object?>{'만족도조사여부': pollStatus};
    if (rating != null) values['별점'] = rating;
    if (ratingCause != null) values['별점사유'] = ratingCause;
    await d.update(
      'reports',
      values,
      where: '신고번호 = ?',
      whereArgs: [reportNumber],
    );
    _invalidateProjectRowsCache(); // 별점은 대표건 선정에 쓰인다(M-4)
  }

  static Future<int> getTotalCount() async {
    final d = await db;
    final r = await d.rawQuery('SELECT COUNT(*) as cnt FROM reports');
    return (r.first['cnt'] as int?) ?? 0;
  }

  // ── 동기화 메타 ───────────────────────────────────────────────────────────

  static Future<void> setMeta(String key, String value) async {
    final d = await db;
    await d.insert('sync_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<String?> getMeta(String key) async {
    final d = await db;
    final rows = await d.query('sync_meta', where: 'key = ?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  /// DB 최적화 보류 요청 등 1회성 표시를 지운다(시작 성공 뒤에만 지움 — 유실 금지).
  static Future<void> deleteMeta(String key) async {
    final d = await db;
    await d.delete('sync_meta', where: 'key = ?', whereArgs: [key]);
  }

  // ── 대시보드 요약 ─────────────────────────────────────────────────────────

  static final _summaryCache = <String, DashboardStats>{};

  static Future<DashboardStats> computeSummary({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final connection = await db;
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final revision = await _readRevision(connection);
    final now = DateTime.now();
    final key =
        '${identityHashCode(connection)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$excludeWithdraw:$useRepresentativeRecords:${now.year}-${now.month}-${now.day}';
    if (_summaryCache[key] != null) return _summaryCache[key]!;
    final result = await connection.transaction((d) async {
      if (isCancelled?.call() == true) throw const QueryCancelled();
      final representative = _representativeWhere(useRepresentativeRecords);
      final timer = Stopwatch()..start();
      // 하위 질의가 처리상태·범칙금_과태료·category 를 ReportPolicy.sqlNorm 으로 한 번 정규화한다
      // (서버 대시보드와 같은 규칙, contracts/report-policy-vectors.json).
      const traffic = "category = 'traffic'";
      final fields = <String, String>{
        'accept': "처리상태 = '수용'",
        'partial': "처리상태 = '일부수용'",
        'reject': ReportPolicy.sqlIn('처리상태', ReportPolicy.rejectOrder),
        'supplement': "처리상태 = '${ReportPolicy.supplementStatus}'",
        'processing': ReportPolicy.sqlIn('처리상태', ReportPolicy.processingOrder),
        'completed': ReportPolicy.sqlIn('처리상태', ReportPolicy.completedOrder),
        'withdraw': "처리상태 = '${ReportPolicy.withdrawnStatus}'",
        'fine': '$traffic AND ${ReportPolicy.sqlHasFine('범칙금_과태료')}',
        'penalty': '$traffic AND ${ReportPolicy.sqlHasWarning('범칙금_과태료')}',
        'traffic_reject':
            '$traffic AND ${ReportPolicy.sqlIn('처리상태', ReportPolicy.rejectOrder)}',
        'unconfirmed':
            "$traffic AND 범칙금_과태료 = '${ReportPolicy.fineUnknownText}' AND ${ReportPolicy.sqlNotIn('처리상태', ReportPolicy.rejectOrder)}",
      };
      final sums = fields.entries
          .map((e) => 'COUNT(CASE WHEN ${e.value} THEN 1 END) AS ${e.key}')
          .join(',');
      final counts = await PerformanceTrace.sql(
        'summary.sql_counts',
        () => d.rawQuery(
          'SELECT COUNT(*) AS total, $sums FROM ('
          'SELECT r.ID, ${ReportPolicy.sqlNorm('r.category')} AS category, '
          '${ReportPolicy.sqlNorm('COALESCE(s.value,r.처리상태)')} AS 처리상태, '
          '${ReportPolicy.sqlNorm('COALESCE(f.value,r.범칙금_과태료)')} AS 범칙금_과태료 FROM reports r '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          "LEFT JOIN report_override f ON f.ID=r.ID AND f.column_name='범칙금_과태료') r "
          'WHERE $representative',
        ),
      );
      int n(String field) => counts.first[field] as int;
      final today = DateTime.now();
      String date(DateTime t) =>
          '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
      final lower = date(today.subtract(const Duration(days: 3))),
          upper = '${date(today)} 99';
      final recent = await PerformanceTrace.sql(
        'summary.sql_recent',
        () => d.rawQuery(
          "SELECT r.* FROM $effectiveReportsView r WHERE $representative AND "
          "r.ID IN (SELECT ID FROM reports WHERE 답변일 >= ? AND 답변일 <= ? UNION SELECT ID FROM report_override WHERE column_name='답변일' AND value >= ? AND value <= ?) AND "
          "${ReportPolicy.sqlListStatusFilter('처리상태', '완료')} AND 답변일 >= ? AND 답변일 <= ? "
          'ORDER BY CAST(synced_at AS INTEGER) DESC, 답변일 DESC, 신고번호 DESC LIMIT 200',
          [lower, upper, lower, upper, lower, upper],
        ),
      );
      // The watch flag of ANY confirmed member applies to its representative.
      final watch = _watchWhere(useRepresentativeRecords);
      final watchWhere =
          '$representative AND $watch${excludeWithdraw ? " AND ${ReportPolicy.sqlNotWithdrawn('COALESCE(s.value,r.처리상태)')}" : ''}';
      final watchCount = await PerformanceTrace.sql(
        'summary.sql_watch_count',
        () => d.rawQuery(
          'SELECT COUNT(*) AS n FROM reports r INDEXED BY sr_summary_cover '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          'WHERE $representative AND $watch'
          '${excludeWithdraw ? " AND ${ReportPolicy.sqlNotWithdrawn('COALESCE(s.value,r.처리상태)')}" : ""}',
        ),
      );
      final watched = await PerformanceTrace.sql(
        'summary.sql_watchlist',
        () => d.rawQuery(
          'SELECT r.* FROM $effectiveReportsView r WHERE r.ID IN '
          '(SELECT r.ID FROM reports r INDEXED BY sr_summary_cover '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          'WHERE $watchWhere ORDER BY 신고번호 DESC LIMIT 200) '
          'ORDER BY 신고번호 DESC',
        ),
      );
      final recentReports = PerformanceTrace.sync(
        'summary.report_objects',
        () => recent.map(_rowToReport).toList(),
      );
      final watchReports = PerformanceTrace.sync(
        'summary.watch_objects',
        () => watched.map(_rowToReport).toList(),
      );
      PerformanceTrace.record('summary.total', timer);
      return DashboardStats(
        lastCrawlTime:
            (await d.query(
                  'sync_meta',
                  columns: ['value'],
                  where: 'key=?',
                  whereArgs: ['last_sync'],
                )).firstOrNull?['value']
                as String? ??
            '',
        total: n('total'),
        acceptCount: n('accept'),
        partialCount: n('partial'),
        rejectCount: n('reject'),
        supplementCount: n('supplement'),
        processingCount: n('processing'),
        completedCount: n('completed'),
        withdrawCount: n('withdraw'),
        withdrawRawCount: n('withdraw'),
        withdrawGraphCount: excludeWithdraw ? 0 : n('withdraw'),
        tFineCount: n('fine'),
        tPenaltyCount: n('penalty'),
        tRejectCount: n('traffic_reject'),
        tUnconfirmedCount: n('unconfirmed'),
        recentAnswers: recentReports,
        watchlist: watchReports,
        watchlistTotal: watchCount.first['n'] as int,
        excludeWithdraw: excludeWithdraw,
      );
    }, exclusive: false);
    if (await _readRevision(connection) == revision) {
      if (_summaryCache.length >= 4) _summaryCache.clear();
      _summaryCache[key] = result;
    }
    return result;
  });

  // ── 통계 집계 ─────────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> computeStats({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async =>
      (await computeStatsBundle(
            year: year,
            law: law,
            excludeWithdraw: excludeWithdraw,
            useRepresentativeRecords: useRepresentativeRecords,
          ))['stats']
          as Map<String, dynamic>;

  static Future<Map<String, dynamic>> computeStatsOverview({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async =>
      (await computeStatsBundle(
            year: year,
            law: law,
            excludeWithdraw: excludeWithdraw,
            useRepresentativeRecords: useRepresentativeRecords,
          ))['overview']
          as Map<String, dynamic>;

  // sqflite cannot interrupt a running CTAS. Serialize acquisition in Dart so
  // rapidly abandoned screens never enqueue another large native query each.
  static Future<void> _statsReadTail = Future<void>.value();

  static Future<T> _serializeStatsRead<T>(
    Future<T> Function() work,
    bool Function()? isCancelled,
  ) async {
    final predecessor = _statsReadTail;
    final released = Completer<void>();
    _statsReadTail = released.future;
    try {
      await predecessor;
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      return await work();
    } finally {
      released.complete();
    }
  }

  static int _statsQuerySerial = 0;
  static final _statsCache = <String, Map<String, dynamic>>{};

  /// Projection is evaluated in SQL, before grouping, with the same confirmed
  /// member selection as projectReportRows. No raw-content fingerprinting here.
  static String _representativeWhere(bool useRepresentativeRecords) =>
      !useRepresentativeRecords
      ? '1=1'
      : """
        r.ID NOT IN (
          SELECT m.report_id FROM duplicate_member m JOIN duplicate_group g USING (group_id)
          WHERE m.report_id IS NOT NULL AND g.status = 'confirmed_duplicate'
            AND IFNULL(m.is_representative, 0) != 1
        )
      """;

  static String _watchWhere(bool representative) => !representative
      ? "r.감시목록 = 'Y'"
      : """
    r.ID IN (
      SELECT ID FROM reports WHERE 감시목록 = 'Y'
      UNION
      SELECT me.report_id FROM duplicate_member me JOIN duplicate_group g USING(group_id)
      JOIN duplicate_member other USING(group_id) JOIN reports watched ON watched.ID = other.report_id
      WHERE g.status = 'confirmed_duplicate' AND watched.감시목록 = 'Y'
    )
  """;

  static const _statsColumns = [
    'category',
    '처리상태',
    '범칙금_과태료',
    '처리기관',
    '처리기관코드',
    '담당자',
    '별점',
    '신고일',
    '답변일',
    '신고명',
    '위반법규',
    'entry_value',
    '차량번호',
    '발생시각',
    '사진_첫촬영',
    '사진_끝촬영',
    // Astra 검토 항목 4(2026-10-11): fine_estimate.classify 가 SSNPC 코드로 세부 규칙(예: EP-03 소방차
    // 전용구역)을 가른다. 이 열이 없으면 추정기가 코드를 못 봐 일반 주정차로 떨어지고, 코드만
    // 다른 신고가 같은 그룹으로 합쳐질 수도 있다 — GROUP BY 도 이 목록을 그대로 쓴다.
    'ssnpc_cd',
    'ssnpc_type',
  ];

  /// 화면 "자료 변경" 판정용 쓰기 표시(SQ-P02): 연결 identity + TEMP 쓰기 revision + `PRAGMA data_version`.
  /// 읽기 캐시 키와 같은 재료다. 같으면 마지막으로 본 뒤 이 DB 에 쓰기가 없었다는 뜻이다.
  static Future<String> readDataStamp() async {
    final d = await db;
    return '${identityHashCode(d)}:${await _readRevision(d)}';
  }

  static Future<String> _readRevision(DatabaseExecutor d) async {
    final v = await d.rawQuery('PRAGMA data_version');
    final c = await d.rawQuery('SELECT value AS n FROM temp.sr_read_revision');
    return '${v.first.values.first}:${c.first['n']}';
  }

  /// One native GROUP BY, one bounded stream, one result for both statistics views.
  /// TEMP data never changes the exchange schema and is dropped even on cancel.
  static Future<Map<String, dynamic>> computeStatsBundle({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    bool Function()? isCancelled,
  }) => _serializeStatsRead(
    () => runBackgroundWork(() async {
      final d = await db;
      final revision = await _readRevision(d);
      final key =
          '${identityHashCode(d)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$year:$law:$excludeWithdraw:$useRepresentativeRecords';
      if (isCancelled?.call() == true) throw const QueryCancelled();
      final cached = _statsCache[key];
      if (cached != null) return cached;
      void checkCancel() {
        if (isCancelled?.call() == true) throw const QueryCancelled();
      }

      checkCancel();
      final table = 'sr_stats_${++_statsQuerySerial}';
      final args = <Object?>[];
      final clauses = [_representativeWhere(useRepresentativeRecords)];
      if (year != null) {
        clauses.add('답변일 LIKE ?');
        args.add('$year%');
      }
      if (excludeWithdraw) clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
      final columns = _statsColumns.map((c) => '"$c"').join(',');
      final cats = {
        for (final c in ['all', ...report_category.categories])
          c: _StatsCategoryAccumulator(),
      };
      final overview = {
        for (final c in ['all', ...report_category.categories])
          c: _OverviewAccumulator(),
      };
      final timer = Stopwatch()..start();
      try {
        // CTAS captures a consistent snapshot on the native SQLite worker. CPU and
        // the full result remain outside the UI isolate; only <=1000 groups cross.
        await d.execute(
          'CREATE TEMP TABLE $table AS SELECT $columns, COUNT(*) AS _weight '
          'FROM $effectiveReportsView r WHERE ${clauses.join(' AND ')} GROUP BY $columns',
          args,
        );
        PerformanceTrace.record('stats.sql_group', timer);
        var last = 0;
        while (true) {
          checkCancel();
          final rows = await PerformanceTrace.sql(
            'stats.sql_page',
            () => d.rawQuery(
              'SELECT rowid AS _cursor, * FROM $table WHERE rowid > ? ORDER BY rowid LIMIT 1000',
              [last],
            ),
          );
          if (rows.isEmpty) break;
          PerformanceTrace.sync('stats.registry_and_tables', () {
            for (final row in rows) {
              final cat = cats[row['category']];
              if (cat == null) continue;
              cat.addLaw(row);
              cats['all']!.addLaw(row);
              final rowLaw = row['위반법규']?.toString() ?? '';
              // 통계 법규 선택 = 저장 키 소속 판정(법규 막대 건수·서버 _apply_stats_law_filter 와 같은 함수).
              if (law != null && !matchesLawKeys(rowLaw, law)) {
                continue;
              }
              cat.add(row);
              cats['all']!.add(row);
            }
          });
          PerformanceTrace.sync('stats.chart_data', () {
            final selected = rows
                .where((r) {
                  final value = r['위반법규']?.toString() ?? '';
                  return law == null || matchesLawKeys(value, law);
                })
                .toList(growable: false);
            overview['all']!.add(selected);
            for (final c in report_category.categories) {
              overview[c]!.add(
                selected
                    .where((r) => r['category'] == c)
                    .toList(growable: false),
              );
            }
          });
          last = rows.last['_cursor'] as int;
          await Future<void>.delayed(Duration.zero);
        }
        checkCancel();
        final years = await d.rawQuery(
          'SELECT DISTINCT substr(답변일,1,4) AS y FROM $effectiveReportsView ORDER BY y DESC',
        );
        final result = <String, dynamic>{
          'stats': {
            for (final c in cats.keys) c: cats[c]!.toJson(),
            'available_years': years
                .map((r) => r['y'])
                .whereType<String>()
                .where((y) => RegExp(r'^\d{4}$').hasMatch(y))
                .toList(),
          },
          'overview': {
            for (final c in overview.keys) c: overview[c]!.toJson(),
            'year_basis': '답변일',
            'exclude_withdraw': excludeWithdraw,
          },
        };
        if (await _readRevision(d) == revision) {
          if (_statsCache.length >= 4) _statsCache.clear();
          _statsCache[key] = result;
        }
        return result;
      } finally {
        await d.execute('DROP TABLE IF EXISTS temp.$table');
        PerformanceTrace.record('stats.total', timer);
        // TEMP writes contribute to total_changes. Cache only a completed result
        // below, never a row list, and never while a dataset has changed.
      }
    }),
    isCancelled,
  );

  static const _overviewCompletedStatuses = ReportPolicy.completedStatuses;
  static const _overviewProcessingStatuses = ReportPolicy.processingStatuses;

  static DateTime? _parseOverviewDate(Object? value) {
    final text = (value?.toString() ?? '').trim();
    if (text.length < 10) return null;
    final m = RegExp(
      r'^(\d{4})-(\d{2})-(\d{2})$',
    ).firstMatch(text.substring(0, 10));
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final da = int.parse(m.group(3)!);
    final date = DateTime.utc(y, mo, da);
    // 2026-02-30 같은 값은 DateTime 이 넘겨 버리므로 거꾸로 확인한다.
    if (date.year != y || date.month != mo || date.day != da) return null;
    return date;
  }

  static String _monthKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

  /// 서버 `_summarize_overview_frame` 과 같은 정의. 평균 처리일은 기관 평균을 합치지 않고
  /// 완료 상태이면서 두 날짜가 모두 유효하고 차이 >= 0 인 신고만으로 직접 계산하며 표본 수를 함께 돌려준다.
  @visibleForTesting
  static Map<String, dynamic> summarizeOverviewRows(
    List<Map<String, dynamic>> rows, {
    bool includeInternal = false,
  }) {
    var completed = 0, accept = 0, partial = 0, reject = 0;
    var supplement = 0, processing = 0, withdraw = 0;
    var reversed = 0, undated = 0, daySum = 0, dayCount = 0;
    final reportedByMonth = <String, int>{};
    final answeredByMonth = <String, int>{};

    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      final status = ReportPolicy.norm(r['처리상태']);
      if (_overviewCompletedStatuses.contains(status)) completed += weight;
      if (status == '수용') accept += weight;
      if (status == '일부수용') partial += weight;
      if (ReportPolicy.rejectStatuses.contains(status)) reject += weight;
      if (status == ReportPolicy.supplementStatus) supplement += weight;
      if (_overviewProcessingStatuses.contains(status)) processing += weight;
      if (status == ReportPolicy.withdrawnStatus) withdraw += weight;

      final reported = _parseOverviewDate(r['신고일']);
      final answered = _parseOverviewDate(r['답변일']);
      if (reported == null) {
        undated += weight;
      } else {
        final key = _monthKey(reported);
        reportedByMonth[key] = (reportedByMonth[key] ?? 0) + weight;
      }
      if (answered != null) {
        final key = _monthKey(answered);
        answeredByMonth[key] = (answeredByMonth[key] ?? 0) + weight;
      }
      // S-10: 평균 처리기간은 완료 신고만(기관표와 같은 기준).
      if (_overviewCompletedStatuses.contains(status) &&
          reported != null &&
          answered != null) {
        final days = answered.difference(reported).inDays;
        if (days < 0) {
          reversed += weight;
        } else {
          daySum += days * weight;
          dayCount += weight;
        }
      }
    }

    List<Map<String, dynamic>> series(Map<String, int> source) {
      final keys = source.keys.toList()..sort();
      return [
        for (final k in keys) {'month': k, 'count': source[k]},
      ];
    }

    // 2026-09-28 통계 개편 추가 필드(서버 `_summarize_overview_frame` 과 같은 정의 — contracts/stats-overview-vectors.json).
    // 답변월 기준 과태료 건수: 월별 처리 추이 보조 계열(같은 답변일 기준).
    final answeredFineByMonth = <String, int>{};
    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      final answered = _parseOverviewDate(r['답변일']);
      final fine = r['범칙금_과태료']?.toString() ?? '';
      if (answered != null && fine.contains('과태료')) {
        final key = _monthKey(answered);
        answeredFineByMonth[key] = (answeredFineByMonth[key] ?? 0) + weight;
      }
    }

    return {
      'total': rows.fold<int>(
        0,
        (sum, r) => sum + ((r['_weight'] as int?) ?? 1),
      ),
      if (includeInternal) '_day_sum': daySum,
      'completed': completed,
      'accept': accept,
      'partial': partial,
      'reject': reject,
      'supplement': supplement,
      'processing': processing,
      'withdraw': withdraw,
      'avg_days': dayCount == 0
          ? null
          : double.parse((daySum / dayCount).toStringAsFixed(1)),
      'avg_days_count': dayCount,
      'reversed_date_count': reversed,
      'undated_report_count': undated,
      'monthly_reported': series(reportedByMonth),
      'monthly_answered': series(answeredByMonth),
      'monthly_answered_fine': series(answeredFineByMonth),
      ..._overviewExtras(rows),
    };
  }

  /// 카테고리 전체(기관 유무와 무관) 처분 분류·확정/추정 과태료·위반 유형. 서버 `_overview_disposition`·
  /// `_overview_fine_amount`·`_overview_report_types` 와 같은 규칙. 처분·금액은 기관표 행([_AgencyAgg])과 같은 계산을 쓴다.
  static Map<String, dynamic> _overviewExtras(List<Map<String, dynamic>> rows) {
    final agg = _AgencyAgg('', '');
    var decided = 0;
    var confirmedCount = 0;
    final typeCounts = <String, int>{};
    final lawCounts = <String, int>{};
    final lawUniverse = availableLawValues(rows.map((r) => r['위반법규'])).toSet();
    var resultUnknown = 0;
    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      agg.add(r);
      final fine = r['범칙금_과태료']?.toString() ?? '';
      final status = ReportPolicy.norm(r['처리상태']);
      final disposition = ReportPolicy.dashboardDisposition(r);
      if (!disposition['unconfirmed']!) decided += weight;
      if (fine.contains('과태료') && extractFineAmount(fine, r) > 0) {
        confirmedCount += weight;
      }
      final name = (r['신고명']?.toString() ?? '').trim();
      typeCounts[name] = (typeCounts[name] ?? 0) + weight;
      final memberships = lawMemberships(r['위반법규'], lawUniverse);
      for (final law in memberships.isEmpty ? [''] : memberships) {
        lawCounts[law] = (lawCounts[law] ?? 0) + weight;
      }
      if (status == ReportPolicy.answeredUnknownStatus) resultUnknown += weight;
    }
    final types = typeCounts.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        return byCount != 0 ? byCount : a.key.compareTo(b.key);
      });
    return {
      'result_distribution': {
        'accept': rows
            .where((r) => ReportPolicy.norm(r['처리상태']) == '수용')
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'partial': rows
            .where((r) => ReportPolicy.norm(r['처리상태']) == '일부수용')
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'reject': rows
            .where((r) => ReportPolicy.isReject(r['처리상태']))
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'unknown': resultUnknown,
      },
      'violation_laws': [
        for (final e
            in lawCounts.entries.toList()..sort((a, b) {
              final c = b.value.compareTo(a.value);
              return c != 0 ? c : a.key.compareTo(b.key);
            }))
          {
            'name': e.key,
            'filter': e.key.isEmpty ? '__없음__' : e.key,
            'count': e.value,
          },
      ],
      // overlap = 과태료+경고/범칙금+불수용 합 − 셋 중 하나 이상인 신고 수(한 신고에 겹친 수)
      'disposition': {
        'fines': agg.fines,
        'warnings': agg.warn,
        'rejects': agg.reject,
        'unconfirmed': agg.unconfirmed,
        'in_progress': agg.inProgress,
        'disposition_unknown': agg.dispositionUnknown,
        'no_penalty': agg.noPenalty,
        'unclassified': agg.unclassified,
        'overlap': agg.fines + agg.warn + agg.reject - decided,
      },
      // 확정·추정은 합치지 않는다(PROJECT_RULES §3-2)
      'fine_amount': {
        'confirmed_amount': agg.totalFine,
        'confirmed_count': confirmedCount,
        'unknown_count': agg.fineAmountUnknown,
        'estimated_amount': agg.estimatedFineAmount,
        'estimated_count': agg.estimatedFineCount,
      },
      'report_types': [
        for (final e in types) {'name': e.key, 'count': e.value},
      ],
    };
  }

  /// 신고 지도 핀 기준(2026-10-05, 서버 apply_pin_basis 와 같은 규칙).
  /// 'address' 외 모두 'coords' 로 정규화한다.
  /// 핀 기준 값 정규화([map_pin_basis.dart] 의 규칙).
  static String normalizeMapPinBasis(String? value) =>
      pin_rules.normalizeMapPinBasis(value);

  /// '이 주소의 전체 신고 보기'가 거르는 기존 목록 키(sr_missing_addresses 와 같은 계산).
  static String _missingListKey(Map<String, Object?> row) {
    final normalized = normalizeGeocodeAddress(row['주소정규화']?.toString());
    return normalized.isEmpty
        ? normalizeGeocodeAddress(row['위반장소']?.toString())
        : normalized;
  }

  static const mapStripCodePoints = pin_rules.mapStripCodePoints;
  static final _mapStripSql = 'char(${mapStripCodePoints.join(',')})';
  static String stripMapText(Object? value) => pin_rules.stripMapText(value);

  /// 핀 기준 주소키 = strip(주소정규화), 비면 strip(위반장소).
  static String mapPinBasisKey(Object? normalized, Object? location) {
    final primary = stripMapText(normalized);
    if (primary.isNotEmpty) return primary;
    return stripMapText(location);
  }

  /// 문자열을 유니코드 코드포인트 순서로 비교한다(서버 Python 비교·SQLite BINARY 와 같음).
  /// Dart `compareTo` 는 UTF-16 코드 단위 순서라 보조 평면 문자에서 달라진다(Sol 1차 L1).
  static int compareCodePoints(String a, String b) {
    final ar = a.runes.iterator, br = b.runes.iterator;
    while (true) {
      final an = ar.moveNext(), bn = br.moveNext();
      if (!an || !bn) return an == bn ? 0 : (an ? 1 : -1);
      final c = ar.current.compareTo(br.current);
      if (c != 0) return c;
    }
  }

  /// 지도 묶음 원(cluster) 이름(2026-10-05 후속 B, 벡터 description 이 정본).
  /// contracts/map-cluster-label-vectors.json 과 같은 규칙.
  /// rows: {'주소정규화','위반장소'} (값 null 허용).
  /// address_count = 비지 않은 주소키 종류 수.
  /// 대표 주소키 = 신고 수가 가장 많은 주소키(동률이면 코드포인트 순서로 작은 것).
  /// address = 대표 주소키 신고들의 비지 않은 trim(위반장소) 중 가장 작은 값,
  /// 없으면 대표 주소키, 주소키가 하나도 없으면 빈 문자열.
  /// region = 0곳 '주소 정보 없음' / 1곳 address / 2곳 이상 '{address} 외 {N-1}곳'.
  @visibleForTesting
  static ({String address, int addressCount, String region})
  resolveMapClusterLabel(List<Map<String, Object?>> rows) {
    final counts = <String, int>{};
    final minDisplay = <String, String>{};
    for (final row in rows) {
      final key = mapPinBasisKey(row['주소정규화'], row['위반장소']);
      if (key.isEmpty) continue;
      counts[key] = (counts[key] ?? 0) + 1;
      final display = stripMapText(row['위반장소']);
      if (display.isEmpty) continue;
      final prev = minDisplay[key];
      if (prev == null || compareCodePoints(display, prev) < 0) {
        minDisplay[key] = display;
      }
    }
    return clusterLabelFromKeyStats(counts, minDisplay);
  }

  /// 칸 집계(SQL 그룹 행)에서 모은 주소키별 건수·최소 표시문구로 같은 라벨을 낸다.
  /// counts: 비지 않은 주소키 → 그 키 신고 수. minDisplay: 키 → 그 키 신고들의
  /// 비지 않은 trim(위반장소) 중 가장 작은 값(없으면 항목 없음).
  @visibleForTesting
  static ({String address, int addressCount, String region})
  clusterLabelFromKeyStats(
    Map<String, int> counts,
    Map<String, String> minDisplay,
  ) {
    final nonEmpty = Map<String, int>.from(counts)
      ..removeWhere((key, _) => key.isEmpty);
    final addressCount = nonEmpty.length;
    if (addressCount == 0) {
      return (address: '', addressCount: 0, region: '주소 정보 없음');
    }
    var topKey = nonEmpty.entries.first.key;
    var topCount = nonEmpty.entries.first.value;
    for (final entry in nonEmpty.entries.skip(1)) {
      if (entry.value > topCount ||
          (entry.value == topCount &&
              compareCodePoints(entry.key, topKey) < 0)) {
        topKey = entry.key;
        topCount = entry.value;
      }
    }
    // 표시문구 항목이 없을 때만 키를 쓴다(칸 집계는 hex 키 대신 원문을 항상 넣는다).
    final address = minDisplay[topKey] ?? topKey;
    final region = addressCount == 1
        ? address
        : '$address 외 ${addressCount - 1}곳';
    return (address: address, addressCount: addressCount, region: region);
  }

  /// 지도 계산용 신고별 표(temp): 지도 칸 집계에 쓰는 열 + effective 좌표·주소키·장소 문구.
  /// 모두 SQLite 안에서 만든다(행을 Dart 로 올리지 않음, Sol 2차 중간2). 칸 집계·meta 는 이 표만 읽어
  /// ID 가 비거나 NULL 인 신고도 빠지지 않는다(Sol 2차 중간1). 주소키·문구는 [mapStripCodePoints] 로 strip.
  /// address 면 같은 주소키 신고들의 유효 공식 좌표 중 가장 많이 나온 쌍(동률이면 위도→경도 작은 것).
  /// DB revision·모집단·핀 기준이 같으면 다시 만들지 않는다. 트랜잭션이 되돌려지면 표도 되돌려지므로
  /// 호출자는 실패 때 [_mapEffectiveKeys] 를 비운다.
  static final _mapEffectiveKeys = <String, String>{};
  static const _mapEffectiveTable = 'sr_map_effective';
  static const _mapEffectiveMissingTable = 'sr_map_effective_missing';

  static Future<void> _ensureMapEffective(
    DatabaseExecutor d, {
    required String table,
    required String cacheKey,
    required String scope,
    required List<Object?> args,
    required String basis,
    bool Function()? isCancelled,
  }) async {
    if (_mapEffectiveKeys[table] == cacheKey) return;
    _mapEffectiveKeys.remove(table);
    void checkCancelled() {
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
    }

    final ws = _mapStripSql;
    final valid = validReportCoordinatesSql('r.위도', 'r.경도');
    final pairs = 'sr_map_pairs_${++_statsQuerySerial}';
    try {
      await d.execute('DROP TABLE IF EXISTS temp.$table');
      await PerformanceTrace.sql('map.sql_effective', () async {
        await d.execute(
          'CREATE TEMP TABLE $table AS SELECT r.ID AS ID, r.처리상태 AS 처리상태, '
          'r.범칙금_과태료 AS 범칙금_과태료, r.처리기관 AS 처리기관, r.처리기관코드 AS 처리기관코드, '
          'r.category AS category, r.위반장소 AS 위반장소, '
          "COALESCE(NULLIF(trim(IFNULL(r.주소정규화,''), $ws),''), trim(IFNULL(r.위반장소,''), $ws)) AS addr_key, "
          "trim(IFNULL(r.위반장소,''), $ws) AS addr_display, "
          'CASE WHEN $valid THEN CAST(r.위도 AS REAL) END AS own_lat, '
          'CASE WHEN $valid THEN CAST(r.경도 AS REAL) END AS own_lng, '
          'CASE WHEN $valid THEN CAST(r.위도 AS REAL) END AS lat, '
          'CASE WHEN $valid THEN CAST(r.경도 AS REAL) END AS lng '
          'FROM $effectiveReportsView r WHERE $scope',
          args,
        );
        return const <Map<String, Object?>>[];
      });
      checkCancelled();
      await d.execute('CREATE INDEX temp.${table}_key ON $table(addr_key)');
      await d.execute('CREATE INDEX temp.${table}_id ON $table(ID)');
      if (basis == 'address') {
        await d.execute(
          'CREATE TEMP TABLE $pairs AS SELECT addr_key, own_lat AS plat, own_lng AS plng, COUNT(*) AS n '
          "FROM temp.$table WHERE addr_key != '' AND own_lat IS NOT NULL GROUP BY addr_key, own_lat, own_lng",
        );
        await d.execute('CREATE INDEX temp.${pairs}_key ON $pairs(addr_key)');
        checkCancelled();
        // 주소키마다 승자 한 쌍을 한 번만 고른다(건수 최대 → 위도 최소 → 경도 최소). window 함수를 쓰지 않고
        // GROUP BY 세 단계로 고른 뒤 고유 인덱스로 각 신고에 적용한다(Sol 3차 중간2: 신고마다 후보 재탐색 제거).
        final best = 'sr_map_best_${++_statsQuerySerial}';
        try {
          await d.execute(
            'CREATE TEMP TABLE ${best}_n AS SELECT addr_key, MAX(n) AS mn FROM temp.$pairs GROUP BY addr_key',
          );
          await d.execute(
            'CREATE TEMP TABLE ${best}_lat AS SELECT p.addr_key AS addr_key, MIN(p.plat) AS mlat '
            'FROM temp.$pairs p JOIN temp.${best}_n w ON w.addr_key = p.addr_key AND p.n = w.mn GROUP BY p.addr_key',
          );
          await d.execute(
            'CREATE TEMP TABLE $best AS SELECT p.addr_key AS addr_key, w2.mlat AS plat, MIN(p.plng) AS plng '
            'FROM temp.$pairs p JOIN temp.${best}_n w ON w.addr_key = p.addr_key AND p.n = w.mn '
            'JOIN temp.${best}_lat w2 ON w2.addr_key = p.addr_key AND p.plat = w2.mlat GROUP BY p.addr_key',
          );
          await d.execute(
            'CREATE UNIQUE INDEX temp.${best}_key ON $best(addr_key)',
          );
          checkCancelled();
          await d.execute(
            "UPDATE temp.$table SET lat = (SELECT b.plat FROM temp.$best b WHERE b.addr_key = $table.addr_key), "
            'lng = (SELECT b.plng FROM temp.$best b WHERE b.addr_key = $table.addr_key) '
            "WHERE addr_key != ''",
          );
        } finally {
          for (final t in [best, '${best}_n', '${best}_lat']) {
            await d.execute('DROP TABLE IF EXISTS temp.$t');
          }
        }
      }
      checkCancelled();
      _mapEffectiveKeys[table] = cacheKey;
    } finally {
      await d.execute('DROP TABLE IF EXISTS temp.$pairs');
    }
  }

  /// 지도 집계 모집단 조건(연도·분류·중복 대표·철회 제외).
  static ({String scope, List<Object?> args}) _mapScope(
    String normalizedCategory,
    String? year,
    bool excludeWithdraw,
    bool useRepresentativeRecords,
  ) {
    final args = <Object?>[];
    final clauses = [_representativeWhere(useRepresentativeRecords)];
    if (normalizedCategory != 'all') {
      clauses.add('category = ?');
      args.add(normalizedCategory);
    }
    if (year != null && year != 'all' && year.isNotEmpty) {
      clauses.add('답변일 LIKE ?');
      args.add('$year%');
    }
    if (excludeWithdraw) clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
    return (scope: clauses.join(' AND '), args: args);
  }

  static Future<void> _ensureStatsMapEffective(
    DatabaseExecutor d,
    Database database,
    String normalizedCategory,
    String? year,
    bool excludeWithdraw,
    bool useRepresentativeRecords,
    String basis,
    bool Function()? isCancelled,
  ) async {
    final (:scope, :args) = _mapScope(
      normalizedCategory,
      year,
      excludeWithdraw,
      useRepresentativeRecords,
    );
    await _ensureMapEffective(
      d,
      table: _mapEffectiveTable,
      cacheKey:
          '${identityHashCode(database)}:${await _readRevision(d)}:$normalizedCategory:$year:$excludeWithdraw:$useRepresentativeRecords:$basis',
      scope: scope,
      args: args,
      basis: basis,
      isCancelled: isCancelled,
    );
  }

  /// 시험 전용: 지도 칸으로 묶기 직전의 (effective 위도, 경도, 주소키)별 건수.
  /// [computeReportMapStats] 와 같은 표·같은 모집단을 쓴다. 공용 벡터의 점 집합을
  /// 한 번의 조회로 비교하는 데 쓴다(Sol 1차 M5).
  @visibleForTesting
  static Future<List<Map<String, Object?>>> debugMapEffectivePoints({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    String pinBasis = 'coords',
  }) async {
    final database = await db;
    return database.transaction((d) async {
      await _ensureStatsMapEffective(
        d,
        database,
        _normalizeMapCategory(category),
        year,
        excludeWithdraw,
        useRepresentativeRecords,
        normalizeMapPinBasis(pinBasis),
        null,
      );
      return d.rawQuery(
        'SELECT lat, lng, addr_key, hex(addr_key) AS addr_key_hex, COUNT(*) AS total FROM temp.$_mapEffectiveTable '
        'WHERE lat IS NOT NULL GROUP BY lat, lng, addr_key',
      );
    });
  }

  /// 시험 전용: 신고별 effective 좌표·주소키(지도 집계와 같은 표).
  @visibleForTesting
  static Future<List<Map<String, Object?>>> debugMapEffectiveRows({
    String pinBasis = 'coords',
  }) async {
    final database = await db;
    return database.transaction((d) async {
      await _ensureStatsMapEffective(
        d,
        database,
        'all',
        null,
        false,
        false,
        normalizeMapPinBasis(pinBasis),
        null,
      );
      return d.rawQuery(
        'SELECT ID, lat, lng, addr_key, hex(addr_key) AS addr_key_hex FROM temp.$_mapEffectiveTable',
      );
    });
  }

  static final _mapCache = <String, Map<String, dynamic>>{};
  static final _mapMetaCache = <String, Map<String, dynamic>>{};
  static Future<Map<String, dynamic>> computeReportMapStats({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    List<double>? bounds,
    double zoom = 7,
    String pinBasis = 'coords',
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    final d = await db;
    if (isCancelled?.call() == true || closeRequested) {
      throw const QueryCancelled();
    }
    final basis = normalizeMapPinBasis(pinBasis);
    final revision = await _readRevision(d);
    final metaKey =
        '${identityHashCode(d)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$year:$category:$excludeWithdraw:$useRepresentativeRecords:$basis';
    final cacheKey = '$metaKey:${bounds?.join(',')}:$zoom';
    final cached = _mapCache[cacheKey];
    if (cached != null) return cached;
    final database = d;
    // Metadata and cell weights share a read snapshot, including while a sync
    // writer is queued. Pages still yield to navigation on the Dart isolate.
    try {
      return await d.transaction((d) async {
        // The transaction may have waited behind a native statistics snapshot.
        if (isCancelled?.call() == true || closeRequested) {
          throw const QueryCancelled();
        }
        final normalizedCategory = _normalizeMapCategory(category);
        final (:scope, :args) = _mapScope(
          normalizedCategory,
          year,
          excludeWithdraw,
          useRepresentativeRecords,
        );
        // 신고별 effective 좌표 표(핀 기준 적용, 주소키는 Dart trim). coords 면 좌표는 원값 그대로다.
        // revision·모집단·핀 기준이 같으면 다시 만들지 않는다(Sol 1차 M1·M6).
        const eff = _mapEffectiveTable;
        await _ensureStatsMapEffective(
          d,
          database,
          normalizedCategory,
          year,
          excludeWithdraw,
          useRepresentativeRecords,
          basis,
          isCancelled,
        );
        // Full population metadata is independent of the viewport. Retain this
        // small result even if a later viewport read is abandoned.
        final meta =
            _mapMetaCache[metaKey] ??
            await (() async {
              final metaRows = await PerformanceTrace.sql(
                'map.sql_meta',
                () => d.rawQuery(
                  'SELECT COUNT(*) AS total, COUNT(lat) AS geo, '
                  "COUNT(CASE WHEN lat IS NULL AND addr_display != '' THEN 1 END) AS missing, "
                  // 2026-10-05 후속 A(서버 정의가 정본): effective 좌표가 있는 신고의 서로 다른
                  // (위도, 경도, 주소키) 수. 실수는 문자열로 바꾸지 않고 숫자 그대로 비교한다(Sol 1차 M3).
                  '(SELECT COUNT(*) FROM (SELECT DISTINCT lat, lng, addr_key FROM temp.$eff WHERE lat IS NOT NULL)) AS address_groups '
                  'FROM temp.$eff',
                ),
              );
              final agencyRows = await d.rawQuery(
                'SELECT DISTINCT 처리기관코드, 처리기관 FROM $effectiveReportsView r WHERE $scope',
                args,
              );
              final agencyCount = agencyRows
                  .map(
                    (r) => registryKeyedAgency(
                      r['처리기관코드'],
                      r['처리기관']?.toString() ?? '',
                    ),
                  )
                  .where((a) => a.display.isNotEmpty)
                  .map((a) => a.key)
                  .toSet()
                  .length;
              final years = await d.rawQuery(
                'SELECT DISTINCT substr(답변일,1,4) AS y FROM $effectiveReportsView ORDER BY y DESC',
              );
              final meta = <String, dynamic>{
                'available_years': years
                    .map((r) => r['y'])
                    .whereType<String>()
                    .where((y) => y.isNotEmpty)
                    .toList(),
                'current_year': year ?? 'all',
                'selected_category': normalizedCategory,
                'dedupe_mode': useRepresentativeRecords ? 'canonical' : 'raw',
                'pin_basis': basis,
                'total_reports': metaRows.first['total'],
                'geocoded_reports': metaRows.first['geo'],
                'missing_reports': metaRows.first['missing'],
                'address_groups': metaRows.first['address_groups'],
                'agency_count': agencyCount,
              };
              if (await _readRevision(d) == revision) {
                if (_mapMetaCache.length >= 4) _mapMetaCache.clear();
                _mapMetaCache[metaKey] = meta;
              }
              return meta;
            })();
        if (isCancelled?.call() == true || closeRequested) {
          throw const QueryCancelled();
        }
        // All coordinates remain unmodified. Cell centroids are presentation only.
        final box = bounds ?? const [-90.0, -180.0, 90.0, 180.0];
        if (box.length != 4 ||
            box.any((n) => !n.isFinite) ||
            box[0] >= box[2] ||
            box[1] >= box[3]) {
          throw ArgumentError('잘못된 지도 범위');
        }
        final latStep = (box[2] - box[0]) / 32;
        final lngStep = (box[3] - box[1]) / 32;
        final table = 'sr_map_${++_statsQuerySerial}';
        final cells = <String, _MapCellAccumulator>{};
        final timer = Stopwatch()..start();
        try {
          await d.execute(
            'CREATE TEMP TABLE $table AS SELECT '
            'CAST((e.lat-?)/? AS INTEGER) AS cy, CAST((e.lng-?)/? AS INTEGER) AS cx, '
            'AVG(e.lat) AS lat, AVG(e.lng) AS lng, COUNT(*) AS _weight, '
            'e.처리상태 AS 처리상태, e.범칙금_과태료 AS 범칙금_과태료, e.처리기관 AS 처리기관, e.처리기관코드 AS 처리기관코드, '
            'e.category AS category, MIN(e.위반장소) AS address, hex(MIN(e.위반장소)) AS address_hex, '
            'COUNT(DISTINCT e.위반장소) AS addresses, MIN(e.lat) AS min_lat, MAX(e.lat) AS max_lat, MIN(e.lng) AS min_lng, MAX(e.lng) AS max_lng, '
            // 2026-10-05 후속 B: 칸 묶음 이름용 주소키별 건수·최소 표시문구(SQLite BINARY = 코드포인트 순서).
            // Dart UTF-8 디코더는 맨 앞 BOM 을 지우므로 키·문구 비교는 hex(바이트 = 코드포인트 순서)로 한다.
            "e.addr_key AS addr_key, hex(e.addr_key) AS addr_key_hex, "
            "MIN(CASE WHEN e.addr_display != '' THEN e.addr_display END) AS addr_display, "
            "hex(MIN(CASE WHEN e.addr_display != '' THEN e.addr_display END)) AS addr_display_hex "
            'FROM temp.$eff e '
            'WHERE e.lat IS NOT NULL AND e.lat >= ? AND e.lat < ? AND e.lng >= ? AND e.lng < ? '
            'GROUP BY cy, cx, e.처리상태, e.범칙금_과태료, e.처리기관, e.처리기관코드, e.category, e.addr_key',
            [box[0], latStep, box[1], lngStep, box[0], box[2], box[1], box[3]],
          );
          var last = 0;
          while (true) {
            if (isCancelled?.call() == true || closeRequested) {
              throw const QueryCancelled();
            }
            final rows = await PerformanceTrace.sql(
              'map.sql_page',
              () => d.rawQuery(
                'SELECT rowid AS cursor, * FROM $table WHERE rowid > ? ORDER BY rowid LIMIT 1000',
                [last],
              ),
            );
            if (rows.isEmpty) break;
            PerformanceTrace.sync('map.cell_data', () {
              for (final row in rows) {
                cells
                    .putIfAbsent(
                      '${row['cy']}:${row['cx']}',
                      _MapCellAccumulator.new,
                    )
                    .add(row);
              }
            });
            last = rows.last['cursor'] as int;
            await Future<void>.delayed(Duration.zero);
          }
          final points = cells.values.map((c) => c.toJson()).toList()
            ..sort((a, b) => (b['total'] as int).compareTo(a['total'] as int));
          final result = <String, dynamic>{
            'points': points,
            'meta': {
              ...meta,
              'rendered_cells': cells.length,
              'point_mode': 'spatial_cells',
              'viewport_reports': cells.values.fold<int>(
                0,
                (n, c) => n + c.total,
              ),
            },
          };
          if (isCancelled?.call() == true || closeRequested) {
            throw const QueryCancelled();
          }
          if (await _readRevision(d) == revision) {
            if (_mapCache.length >= 8) _mapCache.clear();
            _mapCache[cacheKey] = result;
          }
          return result;
        } finally {
          await d.execute('DROP TABLE IF EXISTS temp.$table');
          PerformanceTrace.record('map.total', timer, rows: cells.length);
        }
      }, exclusive: false);
    } catch (_) {
      // 되돌려진 트랜잭션은 temp 표 내용도 되돌린다. 다음 조회가 다시 만들게 한다.
      _mapEffectiveKeys.remove(_mapEffectiveTable);
      rethrow;
    }
  });

  static bool _validMapCoordinate(Object? lat, Object? lng) =>
      reportCoordinates(lat, lng) != null;

  static String? _missingLookupKey;
  static Future<void> _ensureMissingLookup(
    Database connection, {
    DatabaseExecutor? executor,
  }) async {
    Future<void> prepare(DatabaseExecutor d) async {
      final key = '${identityHashCode(connection)}:${await _readRevision(d)}';
      if (key == _missingLookupKey) return;
      await _buildMissingLookup(d, key, connection);
    }

    try {
      if (executor != null) {
        await prepare(executor);
      } else {
        await connection.transaction(prepare);
      }
    } catch (_) {
      _missingLookupKey = null;
      rethrow;
    }
  }

  static Future<void> _buildMissingLookup(
    DatabaseExecutor d,
    String key,
    Database connection,
  ) async {
    final snapshot = 'sr_missing_${++_statsQuerySerial}';
    await d.execute(
      'CREATE TEMP TABLE IF NOT EXISTS sr_missing_addresses(ID TEXT PRIMARY KEY, address_key TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS temp.sr_missing_address_key ON sr_missing_addresses(address_key)',
    );
    await d.execute('DELETE FROM temp.sr_missing_addresses');
    try {
      await d.execute(
        'CREATE TEMP TABLE $snapshot AS SELECT ID, 주소정규화, 위반장소, 위도, 경도 FROM $effectiveReportsView',
      );
      var last = 0;
      while (true) {
        if (closeRequested) throw const QueryCancelled();
        final rows = await d.rawQuery(
          'SELECT rowid AS cursor,* FROM $snapshot WHERE rowid > ? ORDER BY rowid LIMIT 1000',
          [last],
        );
        if (rows.isEmpty) break;
        final batch = d.batch();
        for (final row in rows) {
          if (_validMapCoordinate(row['위도'], row['경도'])) {
            continue;
          }
          final normalized = normalizeGeocodeAddress(row['주소정규화']?.toString());
          final address = normalized.isEmpty
              ? normalizeGeocodeAddress(row['위반장소']?.toString())
              : normalized;
          if (address.isNotEmpty) {
            batch.insert('sr_missing_addresses', {
              'ID': row['ID'],
              'address_key': address,
            });
          }
        }
        await batch.commit(noResult: true);
        last = rows.last['cursor'] as int;
        await Future<void>.delayed(Duration.zero);
      }
      if (key == '${identityHashCode(connection)}:${await _readRevision(d)}') {
        _missingLookupKey = key;
      }
    } finally {
      await d.execute('DROP TABLE IF EXISTS temp.$snapshot');
    }
  }

  static Future<Map<String, dynamic>> computeReportMapMissingGroups({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    int page = 0,
    String pinBasis = 'coords',
  }) => runBackgroundWork(() async {
    if (page < 0) throw ArgumentError('잘못된 페이지');
    final basis = normalizeMapPinBasis(pinBasis);
    final connection = await db;
    return connection.transaction((d) async {
      await _ensureMissingLookup(connection, executor: d);
      final q = ReportQuery(const ReportFilter(), agencyExpression: '처리기관');
      q.clauses.add(_representativeWhere(useRepresentativeRecords));
      if (category != 'all') {
        q.clauses.add('r.category = ?');
        q.args.add(category);
      }
      if (year != null && year != 'all') {
        q.clauses.add('r.답변일 LIKE ?');
        q.args.add('$year%');
      }
      if (excludeWithdraw) {
        q.clauses.add(ReportPolicy.sqlNotWithdrawn('r.처리상태'));
      }
      // 핀 기준이 address 면 같은 주소에 유효 좌표가 있는 신고는
      // effective 좌표가 생겨 목록에서 빠진다(지도 표와 같은 계산, ID 로 조인).
      var source =
          '$effectiveReportsView r JOIN temp.sr_missing_addresses m ON m.ID=r.ID WHERE ${q.where}';
      var groupKey = 'm.address_key';
      try {
        if (basis == 'address') {
          await _ensureMapEffective(
            d,
            table: _mapEffectiveMissingTable,
            cacheKey:
                '${identityHashCode(connection)}:${await _readRevision(d)}:$category:$year:$excludeWithdraw:$useRepresentativeRecords:$basis',
            scope: q.where,
            args: q.args,
            basis: basis,
          );
          // 묶음 기준도 지도와 같은 주소키(e.addr_key, strip 만)로 한다. coords 목록의 기존 키
          // (sr_missing_addresses, 내부 공백 합침)와 다르다(Sol 2차 중간3).
          source =
              '$effectiveReportsView r JOIN temp.$_mapEffectiveMissingTable e ON e.ID=r.ID '
              "WHERE ${q.where} AND e.lat IS NULL AND e.addr_key != ''";
          groupKey = 'e.addr_key';
        }
        final totals = await d.rawQuery(
          'SELECT COUNT(*) AS n, COUNT(DISTINCT $groupKey) AS groups FROM $source',
          q.args,
        );
        final groupRows = await d.rawQuery(
          'SELECT $groupKey AS address_key,hex($groupKey) AS key_hex,COUNT(*) AS n FROM $source GROUP BY $groupKey ORDER BY n DESC,$groupKey LIMIT 100 OFFSET ?',
          [...q.args, page * 100],
        );
        final groups = <Map<String, dynamic>>[];
        for (final group in groupRows) {
          final rows = await d.rawQuery(
            // 키는 hex 로 되찾는다(Dart 로 읽은 문자열은 맨 앞 BOM 을 잃는다).
            'SELECT r.* FROM $source AND hex($groupKey) = ? ORDER BY r.신고일 DESC,r.신고번호 LIMIT 10',
            [...q.args, group['key_hex']],
          );
          if (rows.isEmpty) throw StateError('missing_group_snapshot_changed');
          final first = rows.first;
          groups.add({
            'address': _stringify(first['위반장소']).trim().isEmpty
                ? group['address_key']
                : _stringify(first['위반장소']).trim(),
            // '이 주소의 전체 신고 보기'는 기존 목록 키(sr_missing_addresses, 내부 공백 합침)로 거른다.
            'normalized_address': groupKey == 'm.address_key'
                ? group['address_key']
                : _missingListKey(first),
            'region': _stringify(first['행정구역']).trim(),
            'report_count': group['n'],
            'reports': rows,
          });
        }
        return {
          'groups': groups,
          'meta': {
            'group_count': totals.first['groups'],
            'report_count': totals.first['n'],
            'page': page,
            'page_size': 100,
            'pin_basis': basis,
          },
        };
      } catch (_) {
        _mapEffectiveKeys.remove(_mapEffectiveMissingTable);
        rethrow;
      }
    }, exclusive: false);
  });

  static String _normalizeMapCategory(String value) {
    final normalized = value.trim().toLowerCase();
    return {'all', ...report_category.categories}.contains(normalized)
        ? normalized
        : 'all';
  }

  static const _unassignedPersonValues = {'', '미지정'};

  /// 한 카테고리의 기관별/담당자별 표. 서버 `_build_stats_tables` 와 같은 규칙(S-10).
  @visibleForTesting
  static Map<String, dynamic> buildStatsCategory(
    List<Map<String, dynamic>> rows,
    List<Map<String, dynamic>> lawScopeCatRows,
  ) {
    // 기관코드 registry 키로 같은 기관을 통합.
    // registry 가 로드됐으면 확인된 코드의 현행명·통계 키로 묶는다
    // (서버 `_build_stats_tables` 와 같음 — 묶음 기준은 이름이 아니라 agency_stat_key).
    ({String display, String key}) agencyKeyed(Object? code, String raw) {
      final t = raw.trim();
      return registryKeyedAgency(code, t);
    }

    // S-10: 표 포함 여부는 처리상태가 아니라 기관·담당자 값으로 정한다(서버 `_build_stats_tables` 와 동일).
    // 배정된 처리중 신고도 들어가고 `in_progress` 로 따로 센다. 기관이 비면 어느 표에도 넣지 않는다.
    // 2026-09-28 사용자 결정(S-10 대체): 표는 답변 완료 신고만(처리중·보완요청·이송·취하 제외). 서버 `_build_stats_tables` 와 같음.
    final answered = rows
        .where(
          (r) => _overviewCompletedStatuses.contains(
            (r['처리상태'] as String? ?? '').trim(),
          ),
        )
        .toList(growable: false);
    final agencyAgg = <String, _AgencyAgg>{};
    for (final r in answered) {
      final keyed = agencyKeyed(r['처리기관코드'], (r['처리기관'] as String? ?? ''));
      if (keyed.display.isEmpty) continue;
      agencyAgg.putIfAbsent(
        keyed.key,
        () => _AgencyAgg(keyed.display, '', keyed.key),
      );
      agencyAgg[keyed.key]!.add(r);
    }

    final allAgency = agencyAgg.values.map((a) => a.toJson()).toList()
      ..sort((a, b) {
        var c = (b['total'] as int).compareTo(a['total'] as int);
        if (c != 0) return c;
        c = (a['agency'] as String).compareTo(b['agency'] as String);
        if (c != 0) return c;
        return (a['agency_key'] as String).compareTo(b['agency_key'] as String);
      });

    final personAgg = <String, _AgencyAgg>{};
    for (final r in answered) {
      final keyed = agencyKeyed(r['처리기관코드'], (r['처리기관'] as String? ?? ''));
      final manager = ReportPolicy.norm(r['담당자']);
      if (keyed.display.isEmpty || _unassignedPersonValues.contains(manager)) {
        continue;
      }
      final key = '${keyed.key}\t$manager';
      personAgg.putIfAbsent(
        key,
        () => _AgencyAgg(keyed.display, manager, keyed.key),
      );
      personAgg[key]!.add(r);
    }

    final allPerson = personAgg.values.map((a) => a.toJson()).toList()
      ..sort((a, b) {
        var c = (b['total'] as int).compareTo(a['total'] as int);
        if (c != 0) return c;
        c = (a['agency'] as String).compareTo(b['agency'] as String);
        if (c != 0) return c;
        c = (a['person'] as String).compareTo(b['person'] as String);
        if (c != 0) return c;
        return (a['agency_key'] as String).compareTo(b['agency_key'] as String);
      });

    final policeAgency = allAgency
        .where((r) => (r['agency'] as String).contains('경찰'))
        .toList();
    final nonPoliceAgency = allAgency
        .where((r) => !(r['agency'] as String).contains('경찰'))
        .toList();
    final policePerson = allPerson
        .where((r) => (r['agency'] as String).contains('경찰'))
        .toList();
    final nonPolicePerson = allPerson
        .where((r) => !(r['agency'] as String).contains('경찰'))
        .toList();

    // 법규 목록은 카테고리 전체에서 추출 (필터 변경 시 다른 법규 선택지 유지)
    final allLaws = availableLawValues(lawScopeCatRows.map((r) => r['위반법규']));
    final hasEmptyLaw = lawScopeCatRows.any((r) => readLaws(r['위반법규']).isEmpty);

    int categoryTotalFine = 0;
    int categoryEstimatedFineAmount = 0;
    int categoryEstimatedFineCount = 0;
    final lawTables = _StatsCategoryAccumulator();
    for (final r in rows) {
      lawTables.add(r);
      final fine = r['범칙금_과태료'] as String? ?? '';
      final fineAmount = extractFineAmount(fine, r);
      categoryTotalFine += fineAmount;
      final est = fine_estimate.estimateIfUnknown(fine, r);
      if (est != null) {
        categoryEstimatedFineAmount += est['amount'] as int;
        categoryEstimatedFineCount++;
      }
    }

    return {
      'by_agency': allAgency,
      'by_person': allPerson,
      'police_by_agency': policeAgency,
      'police_by_person': policePerson,
      'other_by_agency': nonPoliceAgency,
      'other_by_person': nonPolicePerson,
      'by_law': lawTables.toJson()['by_law'],
      'available_laws': allLaws,
      'has_empty_law': hasEmptyLaw,
      'total_fine_amount': categoryTotalFine,
      'estimated_fine_amount': categoryEstimatedFineAmount,
      'estimated_fine_count': categoryEstimatedFineCount,
    };
  }

  // ── 중복차량 ─────────────────────────────────────────────────────────────

  /// 중복차량 — 서버 get_duplicate_records 와 동일 로직(2026-10-12: 정규화된 번호판으로 묶는다).
  ///
  /// 차량별 그룹의 모든 신고를 보여주되, 최근 신고가 있는 그룹부터 위로 오도록 정렬.
  /// 같은 차량끼리 붙어 보이도록 그룹 내에서는 신고번호 역순.
  ///
  /// 정렬 키 (서버 동일):
  ///   1. 그룹의 최근신고번호 DESC  → 최근 신고가 있는 차량 그룹이 위
  ///   2. 정규화된 번호판 ASC       → 같은 차량 행끼리 묶임(군더더기·표기 차이가 달라도 같은 그룹)
  ///   3. 개별 신고번호 DESC        → 그룹 내에서 최신 신고 우선
  ///
  /// excludeWithdraw 적용 후 단 1건만 남는 차량은 '중복' 의미가 없어 제외.
  ///
  /// `GROUP BY`/`JOIN` 키가 `normalize_plate(차량번호)`(PC `_plate_group_key` 와 같은 뜻)라 사용자
  /// 정의 SQL 함수가 등록된 [PlateGroupSql] 보조 연결에서 전부 돈다 — sqflite(FFI 포함) 연결에는
  /// 등록할 공개 API가 없다(자세한 설명은 그 클래스 docstring). 화면에 보이는 `차량번호` 열 값은
  /// 각 신고의 원문 그대로다(저장값은 바꾸지 않는다).
  ///
  /// `package:sqlite3` 직접 FFI 호출은 sqflite 의 MethodChannel 처럼 결과 전체를 하나의 연속
  /// 버퍼로 직렬화하지 않아([_queryReportsChunked] 의 OOM 사유가 적용되지 않음), 여기서는
  /// LIMIT/OFFSET 청크 없이 한 번에 읽는다.
  static Future<List<Report>> getDuplicateVehicleReports({
    bool excludeWithdraw = false,
  }) => runBackgroundWork(() async {
    await db; // 메인 연결이 스키마를 만들고 WAL 로 전환한 뒤에야 보조 연결을 연다.
    final path = await getDbPath();
    final withdrawFilter = excludeWithdraw
        ? 'AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}'
        : '';
    final rows = await PlateGroupSql.selectAsync(path, '''
      WITH dup_vehicles AS (
        SELECT normalize_plate(차량번호)                                   AS plate_key,
               COUNT(*)                                                 AS total_count,
               SUM(CASE WHEN ${ReportPolicy.sqlNotWithdrawn('처리상태')} THEN 1 ELSE 0 END)        AS valid_count,
               MAX(신고번호)                                              AS max_report_no
        FROM $effectiveReportsView
        WHERE 차량번호 != '' $withdrawFilter
        GROUP BY plate_key
        HAVING COUNT(*) >= 2
      )
      SELECT r.*,
             dv.total_count,
             dv.valid_count
      FROM $effectiveReportsView r
      INNER JOIN dup_vehicles dv ON normalize_plate(r.차량번호) = dv.plate_key
      WHERE r.차량번호 != '' $withdrawFilter
      ORDER BY dv.max_report_no DESC, dv.plate_key ASC, r.신고번호 DESC
    ''');
    return rows.map((r) => _rowToReportWithCounts(r)).toList();
  });

  static Report _rowToReportWithCounts(
    Map<String, dynamic> r, {
    bool detailLoaded = true,
  }) {
    // 같은 변환 두 벌을 하나로(M-30): 기본 변환 + 중복 건수만 덧붙인다.
    return _rowToReport(r, detailLoaded: detailLoaded).copyWith(
      totalCount: (r['total_count'] as num?)?.toInt() ?? 0,
      validCount: (r['valid_count'] as num?)?.toInt() ?? 0,
    );
  }

  // ── 감시목록 ──────────────────────────────────────────────────────────────

  static Future<Set<String>> getWatchlistNumbers() async {
    final raw = await getMeta('watchlist') ?? '';
    if (raw.isEmpty) return {};
    return raw.split(',').where((s) => s.isNotEmpty).toSet();
  }

  /// Existing "clear all" action needs identities, never full Report bodies.
  static Future<List<String>> getDisplayedWatchlistNumbers({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) => runBackgroundWork(() async {
    final d = await db;
    final rows = await d.rawQuery(
      'SELECT r.신고번호 FROM $effectiveReportsView r WHERE ${_representativeWhere(useRepresentativeRecords)} AND ${_watchWhere(useRepresentativeRecords)}${excludeWithdraw ? " AND ${ReportPolicy.sqlNotWithdrawn('r.처리상태')}" : ""}',
    );
    return rows.map((r) => _stringify(r['신고번호'])).toList(growable: false);
  });

  static Future<void> setWatchlistNumbers(Set<String> numbers) async {
    final d = await db;
    await d.transaction((txn) => _writeWatchlist(txn, numbers));
    _invalidateProjectRowsCache();
  }

  /// DB 에 있는 현재 목록을 읽어 더하거나 뺀다(화면 메모리의 옛 목록으로 덮지 않음 — M-7). 결과 목록을 돌려준다.
  static Future<Set<String>> changeWatchlist({
    Iterable<String> add = const [],
    Iterable<String> remove = const [],
  }) async {
    final d = await db;
    late Set<String> next;
    await d.transaction((txn) async {
      next = {...await _readWatchlist(txn), ...add}..removeAll(remove);
      await _writeWatchlist(txn, next);
    });
    _invalidateProjectRowsCache();
    return next;
  }

  /// 감시목록의 원천은 sync_meta 'watchlist'. reports.감시목록 은 거기서 계산한 표시값이다. 한 트랜잭션으로 쓴다(M-6).
  static Future<void> _writeWatchlist(
    Transaction txn,
    Set<String> numbers,
  ) async {
    await txn.insert('sync_meta', {
      'key': 'watchlist',
      'value': numbers.join(','),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await txn.rawUpdate(
      "UPDATE reports SET 감시목록 = 'N' WHERE 감시목록 != 'N' OR 감시목록 IS NULL",
    );
    final list = numbers.toList();
    for (var i = 0; i < list.length; i += 500) {
      final chunk = list.sublist(i, (i + 500).clamp(0, list.length));
      final marks = List.filled(chunk.length, '?').join(',');
      await txn.rawUpdate(
        "UPDATE reports SET 감시목록 = 'Y' WHERE 신고번호 IN ($marks)",
        chunk,
      );
    }
  }

  static Future<List<Report>> getWatchlistReports({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final numbers = await getWatchlistNumbers();
    if (numbers.isEmpty) return [];
    final d = await db;
    final placeholders = numbers.map((_) => '?').join(',');
    final withdrawFilter = excludeWithdraw
        ? ' AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}'
        : '';
    final rows = await d.rawQuery(
      'SELECT * FROM $effectiveReportsView WHERE 신고번호 IN ($placeholders)$withdrawFilter ORDER BY 신고일 DESC',
      numbers.toList(),
    );
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  // ── 검색 ─────────────────────────────────────────────────────────────────

  static Future<List<Report>> searchReports(
    String query, {
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final d = await db;
    final q = '%$query%';
    var where =
        '(신고명 LIKE ? OR 신고번호 LIKE ? OR 차량번호 LIKE ? OR 처리기관 LIKE ? OR 위반법규 LIKE ?)';
    final args = <dynamic>[q, q, q, q, q];
    if (excludeWithdraw) {
      where += ' AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}';
    }
    final rows = await d.query(
      effectiveReportsView,
      where: where,
      whereArgs: args,
      orderBy: '신고일 DESC',
    );
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  /// 전체 재동기화에서 사이트 목록에 없는 신고를 정리한다. 수정값·원본도 함께 지운다(신고가 사라졌으므로).
  static Future<int> removeReportsNotIn(Set<String> keepIds) async {
    if (keepIds.isEmpty) return 0;
    final d = await db;
    final existing = (await d.query(
      'reports',
      columns: ['ID'],
    )).map((r) => r['ID'] as String).toList();
    final stale = existing.where((id) => !keepIds.contains(id)).toList();
    if (stale.isEmpty) return 0;
    await d.transaction((txn) async {
      for (var i = 0; i < stale.length; i += 500) {
        final chunk = stale.sublist(i, (i + 500).clamp(0, stale.length));
        final marks = List.filled(chunk.length, '?').join(',');
        for (final table in [
          'reports',
          'report_raw',
          'report_detail_raw',
          'report_override',
        ]) {
          await txn.delete(table, where: 'ID IN ($marks)', whereArgs: chunk);
        }
      }
    });
    _invalidateProjectRowsCache();
    return stale.length;
  }

  // ── 전체 삭제 ─────────────────────────────────────────────────────────────

  static Future<void> clearAll() async {
    final d = await db;
    _invalidateProjectRowsCache();
    await d.delete('report_raw');
    await d.delete('report_detail_raw');
    try {
      await d.delete('geocode_cache');
    } catch (_) {}
    try {
      await d.delete(DuplicateProjectionService.memberTable);
      await d.delete(DuplicateProjectionService.groupTable);
    } catch (_) {}
    await d.delete('reports');
    await d.delete('sync_meta');
  }

  /// 모든 사용자가 볼 수 있는 합성 예시 신고 100건. 별도 DB만 비우고 다시 채운다.
  static Future<void> seedPlayReviewDemo() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.standaloneDemoMode, true);
    await closeDb();
    _invalidateProjectRowsCache();
    await clearAll();
    final d = await db;
    final now = DateTime.now();
    final syncedAt = now.millisecondsSinceEpoch;
    final seededAt = now.toIso8601String();
    // 2026-10-11: 화면쪽 5분류 전환과 함께 데모도 5분류로 늘렸다(known_defects_test.dart 의
    // trafficReports+parkingReports+safetyReports+livingReports+otherReports==100 단언도 같이 고쳤다).
    const categories = ['traffic', 'parking', 'safety', 'living', 'other'];
    const titles = [
      '신호 위반',
      '횡단보도 주정차',
      '보도 위 적치물',
      '중앙선 침범',
      '소화전 주변 주정차',
      '쓰레기 무단투기',
      '안전모 미착용',
      '버스 정류장 주정차',
      '시설물 파손',
      '차로 변경 위반',
    ];
    const agencies = [
      '예시 교통 담당 기관',
      '예시 주차 담당 기관',
      '예시 안전신고 담당 기관',
      '예시 생활불편 담당 기관',
      '예시 기타 담당 기관',
    ];
    const places = [
      ('서울특별시', 37.5665, 126.9780),
      ('부산광역시', 35.1796, 129.0756),
      ('대구광역시', 35.8714, 128.6014),
      ('광주광역시', 35.1595, 126.8526),
      ('대전광역시', 36.3504, 127.3845),
      ('울산광역시', 35.5384, 129.3114),
      ('인천광역시', 37.4563, 126.7052),
      ('제주특별자치도', 33.4996, 126.5312),
    ];
    String date(DateTime value) =>
        '${value.year.toString().padLeft(4, '0')}-'
        '${value.month.toString().padLeft(2, '0')}-'
        '${value.day.toString().padLeft(2, '0')}';

    await d.transaction((txn) async {
      for (var index = 0; index < 100; index++) {
        final number = index + 1;
        final day = now.subtract(Duration(days: index * 3 + 2));
        final categoryIndex = index % categories.length;
        // 2026-10-11: categories.length 가 5가 되면서 index % 5(분류)와 옛 index % 5(답변 여부)가
        // 같은 나머지가 되어 분류마다 답변 상태가 고정돼 버렸다(교통위반만 전부 처리중 등). 분류 안에서도
        // 답변완료/처리중이 고루 섞이도록 "같은 분류 안에서 몇 번째인지"(index ~/ length)로 나머지를 낸다.
        final answered = (index ~/ categories.length) % 5 != 0;
        final place = places[index % places.length];
        final reportNumber = 'DEMO-${number.toString().padLeft(4, '0')}';
        final address =
            '${place.$1} 예시 위치 ${number.toString().padLeft(3, '0')}';
        await txn.insert('reports', {
          'ID': 'demo-$reportNumber',
          '상태': answered ? '답변완료' : '처리중',
          '신고번호': reportNumber,
          '신고명': '${titles[index % titles.length]} (예시)',
          '신고일': date(day),
          '만족도조사여부': answered ? (index % 4 == 0 ? '참여 완료' : '참여 가능') : '답변 대기',
          '별점': answered && index % 4 == 0 ? (index % 5) + 1 : null,
          '별점사유': '',
          '감시목록': index % 20 == 0 ? 'Y' : 'N',
          '처리상태': answered ? (index % 7 == 0 ? '불수용' : '수용') : '처리중',
          // traffic·parking 만 차량번호가 있다(실제 fixture 와 같은 규칙, 2026-10-11 5분류).
          '차량번호': categoryIndex >= 2 ? '' : '12가${1000 + index % 18}',
          '위반법규': '',
          '범칙금_과태료': answered && index % 3 == 0 ? '과태료: 40,000원' : '',
          '벌점': '',
          // 실제 자료처럼 처리중(답변 전) 신고에는 처리기관·담당자가 아직 없다.
          '처리기관': answered ? agencies[categoryIndex] : '',
          '담당자': answered ? '예시 담당자' : '',
          '답변일': answered ? date(day.add(const Duration(days: 2))) : '',
          '발생일자': date(day),
          '발생시각': '${(8 + index % 12).toString().padLeft(2, '0')}:30',
          '위반장소': address,
          '주소정규화': address,
          '행정구역': place.$1,
          '위도': place.$2 + (index % 5) * 0.0001,
          '경도': place.$3 + (index % 5) * 0.0001,
          '지오코딩상태': 'ok',
          '종결여부': answered ? 'Y' : 'N',
          '신고내용': '기능을 살펴보기 위한 가상 신고 내용입니다. 실제 신고가 아닙니다.',
          '처리내용': answered ? '예시 처리 결과입니다. 실제 기관의 답변이 아닙니다.' : '',
          '지도': '',
          '첨부사진': '',
          '첨부파일': '',
          '보완_첨부사진': null,
          '보완_첨부파일': null,
          'category': categories[categoryIndex],
          'entry_value': '',
          'raw_content': '',
          'synced_at': syncedAt,
        });
      }
      await txn.insert('sync_meta', {
        'key': 'last_sync',
        'value': seededAt,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert('sync_meta', {
        'key': 'watchlist',
        'value': 'DEMO-0001,DEMO-0021,DEMO-0041,DEMO-0061,DEMO-0081',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    await DuplicateProjectionService.refreshDuplicateGroups(d);
  }

  /// 업로드/선택된 .db 파일의 종류 판별.
  /// - server: mysafety_report(스키마 6~7) 서버 DB(이전 버전 mysafetymerge_* 도 server — 가져오기가 버전으로 거절)
  /// - mobile: reports + category 컬럼을 가진 모바일 standalone DB
  /// - unknown: 알 수 없음
  static Future<String> detectDbKind(String dbPath) async {
    final src = File(dbPath);
    if (!src.existsSync()) return 'unknown';

    final preparedDbPath = await _prepareExternalDbSnapshot(dbPath);
    final extDb = await openAppDatabase(preparedDbPath, readOnly: true);
    try {
      final tables = await extDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      );
      final tableNames = tables
          .map((r) => r['name']?.toString() ?? '')
          .where((s) => s.isNotEmpty)
          .toSet();

      if (tableNames.contains('reports') &&
          !tableNames.contains('mysafety') &&
          !tableNames.contains('mysafety_report')) {
        try {
          final cols = await extDb.rawQuery("PRAGMA table_info(reports)");
          final colNames = cols
              .map((r) => r['name']?.toString() ?? '')
              .where((s) => s.isNotEmpty)
              .toSet();
          if (colNames.contains('category')) {
            return 'mobile';
          }
        } catch (_) {}
      }

      // 스키마 6~7 서버 DB. 이전 버전(mysafety + mysafetymerge_*)도 server 로 알아보고 가져오기의 버전 검사가 거절한다.
      if (tableNames.contains('mysafety_report') ||
          (tableNames.contains('mysafety') &&
              (tableNames.contains('mysafetymerge_traffic') ||
                  tableNames.contains('mysafetymerge_parking') ||
                  tableNames.contains('mysafetymerge_other')))) {
        return 'server';
      }

      return 'unknown';
    } finally {
      await extDb.close();
      await _cleanupPreparedSnapshot(preparedDbPath);
    }
  }

  /// 현재 standalone DB를 백업 파일로 내보낸다.
  /// sqflite가 WAL을 사용할 수 있어 main .db만 그대로 복사하면 최신 변경이 누락될 수 있으므로
  /// 먼저 DB를 닫아 체크포인트/flush를 유도한 뒤 복사한다.
  static Future<void> exportBackup(String targetPath) =>
      DbExportDiagnostics.run(DbExportStep.personalBackup, () async {
        _refuseDuringBackgroundWork('백업');
        await _withFileExclusive(() => _exportBackupLocked(targetPath));
      });

  static Future<void> _exportBackupLocked(String targetPath) async {
    if (!await Directory(dirname(targetPath)).exists()) {
      throw FileSystemException(
        '저장 폴더를 찾지 못했어요.',
        targetPath,
        const OSError('not_found', 2),
      );
    }
    final dbPath = await getDbPath();
    final src = File(dbPath);
    if (!src.existsSync()) {
      throw Exception('휴대폰의 DB 파일을 찾지 못했어요: $dbPath');
    }
    await copyDatabaseConsistent(dbPath, targetPath);
  }

  static Future<String> _prepareExternalDbSnapshot(String sourceDbPath) async {
    final src = File(sourceDbPath);
    if (!src.existsSync()) {
      throw Exception('DB 파일을 찾지 못했어요: $sourceDbPath');
    }

    final tmpDir = await DatabaseFiles.temporary('mysafetyreport_import_');
    final preparedDbPath = join(tmpDir.path, basename(sourceDbPath));
    try {
      // Read all tables from one SQLite snapshot, including committed WAL rows.
      // Never drop a required sidecar or turn an open/checkpoint failure into success.
      await copyReadOnlyDatabaseSnapshot(sourceDbPath, preparedDbPath);
    } catch (_) {
      await _cleanupPreparedSnapshot(preparedDbPath);
      rethrow;
    }

    return preparedDbPath;
  }

  static Future<void> _cleanupPreparedSnapshot(String preparedDbPath) async {
    final dir = Directory(dirname(preparedDbPath));
    if (!dir.existsSync()) return;
    try {
      await DatabaseFiles.remove(dir, recursive: true);
    } catch (_) {}
  }

  static Future<void> _commitImportedDatabaseLocked(
    String importedDbPath, {
    String? destination,
  }) async {
    final dbPath = destination ?? await getDbPath();
    await closeDb();
    _invalidateProjectRowsCache();
    await DatabaseFiles.atomicPublish(File(importedDbPath), File(dbPath));
  }

  static const importBackupKeep = 3;

  /// 가져오기·복원 직전 사본 `<db>.before_import.<epoch ms>.bak` 은 최근 [importBackupKeep] 개만 남긴다.
  static Future<void> _pruneImportBackups(String dbPath) async {
    final file = File(dbPath);
    final name = file.uri.pathSegments.last;
    try {
      final olds = file.parent.listSync().whereType<File>().where((f) {
        final n = f.uri.pathSegments.last;
        return n.startsWith('$name.before_import.') && n.endsWith('.bak');
      }).toList()..sort((a, b) => _backupStamp(a).compareTo(_backupStamp(b)));
      for (final f in olds.take(
        olds.length > importBackupKeep ? olds.length - importBackupKeep : 0,
      )) {
        try {
          await DatabaseFiles.remove(f);
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 가장 최근 가져오기·복원 직전 사본으로 되돌린다(감사 SOL-05). 되돌리기도 복원이라
  /// 일회용 티켓이 필요하다. 사본이 없으면 false.
  /// [ticket]은 반드시 넘긴다(생략 불가). 없거나 무효하면 거절한다.
  /// 취소했으면 호출하지 말고 조용히 끝낸다. FLOW가 verifyForImport로 받아서 넘긴다.
  static Future<bool> revertToPreviousImport({
    required ImportOwnerTicket? ticket,
  }) async {
    final latest = await latestImportBackup();
    if (latest == null) return false;
    await replaceFromBackup(
      latest,
      ticket: ticket,
      purpose: ImportPurpose.revertPrevious,
    );
    return true;
  }

  /// 가장 최근 가져오기·복원 직전 사본(없으면 null) — 설정 화면의 되돌리기 버튼이 쓴다.
  static Future<String?> latestImportBackup() async {
    final dbPath = await getDbPath();
    final file = File(dbPath);
    final name = file.uri.pathSegments.last;
    if (!file.parent.existsSync()) return null;
    final list = file.parent.listSync().whereType<File>().where((f) {
      final n = f.uri.pathSegments.last;
      return n.startsWith('$name.before_import.') && n.endsWith('.bak');
    }).toList()..sort((a, b) => _backupStamp(a).compareTo(_backupStamp(b)));
    return list.isEmpty ? null : list.last.path;
  }

  static Future<Database> _createImportTargetDb(String path) async {
    final database = await openAppDatabase(
      path,
      version: dbVersion,
      onCreate: _create,
      // 가져오기·복원은 스테이징 사본을 미리 올려 받는다(17→[migrate17To18]).
      // 체인을 거치지 않고 여기까지 옛 버전으로 오는 경로는 멈춘다.
      // onUpgrade: _migrateLocalDatabase,
      onUpgrade: _refuseLegacyUpgrade,
    );
    await _ensureEffectiveView(database);
    return database;
  }

  static Future<void> _validateServerDbSchema(Database serverDb) async {
    final tableRows = await serverDb.rawQuery(
      'SELECT name FROM sqlite_master WHERE type = \'table\'',
    );
    final tableNames = tableRows
        .map((r) => r['name']?.toString() ?? '')
        .where((name) => name.isNotEmpty)
        .toSet();

    if (!tableNames.contains('mysafety_report')) {
      throw Exception('서버 DB가 아니에요. 신고 표(mysafety_report)가 없어요.');
    }
    final columns = await serverDb.rawQuery(
      'PRAGMA table_info(mysafety_report)',
    );
    final columnNames = columns
        .map((c) => c['name']?.toString() ?? '')
        .where((name) => name.isNotEmpty)
        .toSet();
    if (!columnNames.containsAll(const {'ID', '신고번호', '위반장소', 'category'})) {
      throw Exception('서버 DB의 신고 표(mysafety_report) 형식이 올바르지 않아요.');
    }

    // A supported, authenticated zero-row snapshot is valid.
  }

  /// Reject rows the converter could silently omit or replace.
  /// 앱에는 상세까지 받은 신고(category 가 있는 행)만 둘 자리가 있다. 목록에서만 본 신고(category NULL — 서버 크롤링이
  /// 상세를 아직 못 받은 행)가 있으면 옮기면 사라지므로 가져오기를 거절한다(Astra 재검수 검토 항목 1, 예전 앱의
  /// '목록에 대응하는 상세 행이 없습니다' 거절과 같은 규칙). 분류는 5분류만, 본문 행은 가져올 신고가 있어야 한다.
  static Future<void> _preflightServerPopulation(
    Database serverDb,
    Set<String> tables,
  ) async {
    final listOnly =
        Sqflite.firstIntValue(
          await serverDb.rawQuery(
            'SELECT count(*) FROM mysafety_report WHERE category IS NULL',
          ),
        ) ??
        0;
    if (listOnly > 0) {
      throw FormatException(
        '서버에서 상세를 아직 받지 않은 신고(목록만 있는 신고) $listOnly건이 있어 그대로 옮길 수 없어요. '
        '서버의 동기화가 끝난 뒤 DB를 다시 받아 주세요.',
      );
    }
    const source =
        'SELECT ID, category FROM mysafety_report WHERE category IS NOT NULL';
    final invalid = await serverDb.rawQuery(
      "SELECT 1 FROM ($source) WHERE ID IS NULL OR typeof(ID)!='text' OR trim(ID)='' OR trim(ID)!=ID LIMIT 1",
    );
    if (invalid.isNotEmpty) {
      throw const FormatException('신고 ID가 없거나 형식이 올바르지 않아요.');
    }
    final marks = List.filled(report_category.categories.length, '?').join(',');
    final unknown = await serverDb.rawQuery(
      'SELECT ID, category FROM ($source) WHERE category NOT IN ($marks) LIMIT 5',
      report_category.categories,
    );
    if (unknown.isNotEmpty) {
      throw FormatException(
        '이 앱이 모르는 신고 분류가 있어요 (category): '
        '${unknown.map((r) => '${r['ID']}=${r['category']}').join(', ')}',
      );
    }
    if (tables.contains('mysafety_report_body')) {
      final orphan = await serverDb.rawQuery(
        'SELECT 1 FROM mysafety_report_body b WHERE NOT EXISTS '
        '(SELECT 1 FROM ($source) r WHERE r.ID=b.ID) LIMIT 1',
      );
      if (orphan.isNotEmpty) {
        throw const FormatException(
          '서버 DB에 신고 원문(mysafety_report_body)은 있는데 짝이 되는 신고가 없어 가져올 수 없어요.',
        );
      }
    }
    // 상세 원본도 보존할 신고가 있어야 한다 — 없으면 옮기다 조용히 사라지므로 거절한다(본문 원문과 같은 규칙).
    // 표가 없으면(서버 6) 검사가 필요 없다.
    if (tables.contains('mysafety_report_detail_raw')) {
      final orphan = await serverDb.rawQuery(
        'SELECT 1 FROM mysafety_report_detail_raw d WHERE NOT EXISTS '
        '(SELECT 1 FROM ($source) r WHERE r.ID=d.ID) LIMIT 1',
      );
      if (orphan.isNotEmpty) {
        throw const FormatException('상세 원본은 있는데 짝이 되는 신고가 없어 가져올 수 없어요.');
      }
    }
  }

  static Future<void> _verifyImportedTable(
    Database source,
    Set<String> sourceTables,
    Database target,
    String sourceTable,
    String targetTable,
  ) async {
    if (!sourceTables.contains(sourceTable)) return;
    final info = await target.rawQuery('PRAGMA table_info("$targetTable")');
    final keys = info
        .where((r) => (r['pk'] as int) > 0)
        .map((r) => r['name'] as String)
        .toList();
    final types = await _columnTypes(target, targetTable);
    if (keys.isEmpty) throw FormatException('$targetTable 확인용 키가 없어요.');
    await for (final rows in _readServerTablePages(
      source,
      sourceTables,
      sourceTable,
    )) {
      final expectedRows = [
        for (final row in rows)
          {
            for (final entry in row.entries)
              if (types.containsKey(entry.key))
                entry.key: _coerceForColumn(entry.value, types[entry.key]),
          },
      ];
      final args = <Object?>[];
      for (final row in expectedRows) {
        args.addAll(keys.map((k) => row[k]));
      }
      final actualRows = await target.query(
        targetTable,
        where: List.filled(
          rows.length,
          '(${keys.map((k) => '"$k" IS ?').join(' AND ')})',
        ).join(' OR '),
        whereArgs: args,
      );
      String key(Map<String, Object?> row) =>
          jsonEncode(keys.map((k) => row[k]).toList());
      final actual = {for (final row in actualRows) key(row): row};
      if (actual.length != expectedRows.length) {
        throw FormatException('$targetTable의 원본 키를 그대로 옮기지 못했어요.');
      }
      for (final expected in expectedRows) {
        final row = actual[key(expected)];
        if (row == null) {
          throw FormatException('$targetTable의 원본 키를 그대로 옮기지 못했어요.');
        }
        _verifyCells(targetTable, expected, row);
      }
    }
  }

  static void _verifyCells(
    String table,
    Map<String, Object?> expected,
    Map<String, Object?> actual,
  ) {
    for (final entry in expected.entries) {
      final value = actual[entry.key];
      final expectedValue = entry.value;
      final equal = expectedValue is List<int> && value is List<int>
          ? listEquals(expectedValue, value)
          : value == expectedValue;
      final sameType =
          (expectedValue == null && value == null) ||
          (expectedValue is int && value is int) ||
          (expectedValue is double && value is double) ||
          (expectedValue is String && value is String) ||
          (expectedValue is List<int> && value is List<int>);
      if (!equal || !sameType) {
        throw FormatException('$table.${entry.key} 값을 그대로 옮기지 못했어요.');
      }
    }
  }

  /// 서버 DB 의 표를 원시 값 그대로 읽는다. 표가 없으면(구서버) 빈 목록, 그 밖의 읽기 오류는 그대로 올린다
  /// (예전처럼 삼키면 조용히 빈 값이 들어갔다 — M-28). 가져오기는 임시 DB 에서 하므로 실패해도 기존 데이터는 그대로다.
  static Future<List<Map<String, Object?>>> _readServerTable(
    Database serverDb,
    Set<String> serverTables,
    String table,
  ) async {
    if (!serverTables.contains(table)) return const [];
    return serverDb.query(table);
  }

  /// 서버 표 하나를 rowid 순서로 128행씩 읽는다.
  static Stream<List<Map<String, Object?>>> _readServerTablePages(
    Database serverDb,
    Set<String> serverTables,
    String table,
  ) async* {
    if (!serverTables.contains(table)) return;
    int? cursor;
    while (true) {
      final rows = await PerformanceTrace.sql(
        'exchange.table_page',
        () => serverDb.rawQuery(
          'SELECT rowid AS _sr_cursor, * FROM "$table" ${cursor == null ? "" : "WHERE rowid>?"} ORDER BY rowid LIMIT 128',
          cursor == null ? [] : [cursor],
        ),
      );
      if (rows.isEmpty) return;
      cursor = rows.last['_sr_cursor'] as int;
      yield rows
          .map((r) => Map<String, Object?>.from(r)..remove('_sr_cursor'))
          .toList();
    }
  }

  /// 서버 신고 행을 **원본**(mysafety_report — 목록·상세·분류)에서 읽는다. 상세까지 받은 행(category 있음)만.
  /// 서버 화면용 표(mysafety_report_effective)에는 사용자 수정값과 "6개월 초과" 첨부 가림이 덮여 있어서, 그걸 앱 원본으로 저장하면
  /// 다시 서버로 복원할 때 사이트 원본이 사라진다(저장 계층 재설계 R2). 수정값은 report_override 로 따로 온다.
  static Stream<List<Map<String, Object?>>> _readServerReportRows(
    Database serverDb,
    Set<String> serverTables,
  ) async* {
    final hasBody = serverTables.contains('mysafety_report_body');
    int? cursor;
    while (true) {
      final rows = await PerformanceTrace.sql(
        'exchange.report_page',
        () => serverDb.rawQuery(
          'SELECT d.rowid AS _sr_cursor, d.*, '
          '${hasBody ? 'rr.ID' : 'NULL'} AS _sr_raw_present, '
          '${hasBody ? 'rr.raw_content' : 'NULL'} AS _sr_raw_content, '
          '${hasBody ? 'rr.raw_type' : 'NULL'} AS _sr_raw_type, '
          '${hasBody ? 'rr.saved_at' : 'NULL'} AS _sr_saved_at '
          'FROM mysafety_report d '
          '${hasBody ? 'LEFT JOIN mysafety_report_body rr ON rr.ID=d.ID ' : ''}'
          'WHERE d.category IS NOT NULL'
          '${cursor == null ? "" : " AND d.rowid>?"} ORDER BY d.rowid LIMIT 128',
          cursor == null ? [] : [cursor],
        ),
      );
      if (rows.isEmpty) return;
      cursor = rows.last['_sr_cursor'] as int;
      yield rows;
    }
  }

  /// 계약 타입(integer/real)에 맞춘다. 숫자 문자열은 숫자로, 빈 문자열은 NULL 로(숫자 열에 '' 는 잘못된 값).
  static Object? _coerceForColumn(Object? value, String? declaredType) {
    final type = (declaredType ?? '').toUpperCase();
    if (value is num) {
      if (!value.isFinite || (type.contains('INT') && value != value.toInt())) {
        throw const FormatException('숫자 열에 그대로 옮길 수 없는 값이 있어요.');
      }
      return value;
    }
    if (value is! String) return value;
    if (type.contains('INT')) {
      if (value.trim().isEmpty) return null;
      final integer = int.tryParse(value.trim());
      if (integer != null) return integer;
      final number = double.tryParse(value.trim());
      if (number != null && number.isFinite && number == number.toInt()) {
        return number.toInt();
      }
      throw const FormatException('정수 열에 그대로 옮길 수 없는 값이 있어요.');
    }
    if (type.contains('REAL')) {
      if (value.trim().isEmpty) return null;
      final number = double.tryParse(value.trim());
      if (number == null || !number.isFinite) {
        throw const FormatException('실수 열에 그대로 옮길 수 없는 값이 있어요.');
      }
      return number;
    }
    return value;
  }

  static Future<Map<String, String>> _columnTypes(
    DatabaseExecutor db,
    String table,
  ) async => {
    for (final r in await db.rawQuery('PRAGMA table_info("$table")'))
      r['name'] as String: (r['type'] as String?) ?? '',
  };

  /// 서버 DB 에서 읽는 표에 이 앱이 모르는 열이 있고 그 열에 NULL 아닌 값('' 포함)이 있으면 교체 전에 멈춘다.
  /// 그대로 가져오면 그 값이 조용히 사라진다(PROJECT_RULES 3-1, 감사 SOL-02 — PC exchange.UnknownColumns 와 같은 규칙).
  /// 아는 열 = 이 앱의 대상 표 열(계약 storage-contract.json 과 같음 — test/storage/storage_contract_test.dart).
  static Future<void> _refuseUnknownServerColumns(
    Database serverDb,
    Set<String> serverTables,
    DatabaseExecutor localDb,
  ) async {
    final reportColumns = (await _columnTypes(localDb, 'reports')).keys.toSet();
    final known = <String, Set<String>>{
      'mysafety_report': reportColumns,
      'mysafety_report_body': (await _columnTypes(
        localDb,
        'report_raw',
      )).keys.toSet(),
      'mysafety_report_detail_raw': (await _columnTypes(
        localDb,
        'report_detail_raw',
      )).keys.toSet(),
      'mysafety_sync_meta': const {'key', 'value'},
      'mysafety_watchlist': const {'신고번호'},
      'mysafety_geocode_cache': (await _columnTypes(
        localDb,
        'geocode_cache',
      )).keys.toSet(),
      'mysafety_duplicate_group': (await _columnTypes(
        localDb,
        DuplicateProjectionService.groupTable,
      )).keys.toSet(),
      'mysafety_duplicate_member': (await _columnTypes(
        localDb,
        DuplicateProjectionService.memberTable,
      )).keys.toSet(),
      'mysafety_report_override': (await _columnTypes(
        localDb,
        'report_override',
      )).keys.toSet(),
      'mysafety_duplicate_decision': (await _columnTypes(
        localDb,
        'duplicate_decision',
      )).keys.toSet(),
    };
    final problems = <String>[];
    for (final entry in known.entries) {
      if (!serverTables.contains(entry.key)) continue;
      for (final col in (await _columnTypes(serverDb, entry.key)).keys) {
        if (entry.value.contains(col)) continue;
        final n =
            Sqflite.firstIntValue(
              await serverDb.rawQuery(
                'SELECT COUNT(*) FROM "${entry.key}" WHERE "$col" IS NOT NULL',
              ),
            ) ??
            0;
        if (n > 0) problems.add('${entry.key}.$col($n행)');
      }
    }
    if (problems.isNotEmpty) {
      throw UnknownColumnsException(problems);
    }
  }

  // ── 서버 DB → 모바일 DB 변환 ────────────────────────────────────────────────

  /// 서버 DB(스키마 6~7: mysafety_report + mysafety_report_body + 사용자 표 + mysafety_watchlist)를 읽어
  /// 모바일 DB(같은 열의 reports 표)로 옮긴다. 6은 같은 업그레이드 로직으로 올려서 받는다(원본 표는 비어 있다).
  /// 상세 원본(mysafety_report_detail_raw → report_detail_raw)은 BLOB 바이트 그대로 옮긴다(재압축 금지).
  ///
  /// [serverDbPath] 서버에서 받은 .db 파일의 절대 경로.
  /// 반환: 임포트한 신고 건수.
  /// 모바일 일원화(Client 사용자 전환): PC DB를 실제로 가져오기 **전에** 같은 검사를 미리 돌린다.
  /// 스키마 버전 범위·스키마 구조·행 사전 점검·모르는 열 거절을 임시 사본과 임시 대상 DB로만 확인하고,
  /// 개인 DB·설정은 건드리지 않는다. 카카오 계정 소유자 확인은 로그인 뒤 [importFromServerDb] 가 한다.
  /// 문제가 있으면 [importFromServerDb] 와 같은 예외를 던진다.
  static Future<void> preflightServerDbImport(String serverDbPath) async {
    final preparedDbPath = await _prepareExternalDbSnapshot(serverDbPath);
    Database? serverDb;
    Directory? stagingDir;
    Database? target;
    try {
      serverDb = await openAppDatabase(preparedDbPath, readOnly: true);
      _refuseOutOfRangeVersion(
        await serverDb.getVersion(),
        min: serverMinSupportedSchema,
        max: serverSchemaVersion,
        label: '서버',
      );
      await _validateServerDbSchema(serverDb);
      final serverTables = (await serverDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      )).map((r) => r['name'] as String).toSet();
      await _preflightServerPopulation(serverDb, serverTables);
      stagingDir = await DatabaseFiles.temporary('mysafetyreport_preflight_');
      target = await _createImportTargetDb(
        join(stagingDir.path, 'preflight_target.db'),
      );
      await _refuseUnknownServerColumns(serverDb, serverTables, target);
    } finally {
      await target?.close();
      await serverDb?.close();
      if (stagingDir != null) {
        try {
          await DatabaseFiles.remove(stagingDir, recursive: true);
        } catch (_) {}
      }
      await _cleanupPreparedSnapshot(preparedDbPath);
    }
  }

  /// [ticket]이 없거나 무효하면 거절한다. FLOW가 verifyForImport로 받아서 넘긴다.
  static Future<int> importFromServerDb(
    String serverDbPath, {
    required ImportOwnerTicket? ticket,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) async {
    requireProductionSource();
    _refuseDuringBackgroundWork('서버 DB 가져오기를');
    try {
      return await _withFileExclusive(
        () => _importFromServerDbLocked(
          serverDbPath,
          ticket: ticket,
          scopeRoot: scopeRoot,
        ),
      );
    } finally {
      // 파일 잠금이 풀린 뒤 — 성공·실패 공통 종료에서 새 DB 의 최적화를 재판단한다.
      _notifyDatabaseReplaced();
    }
  }

  static Future<int> _importFromServerDbLocked(
    String serverDbPath, {
    required ImportOwnerTicket? ticket,
    String? scopeRoot,
  }) async {
    final destination = await getDbPath();
    final owner = await currentKakaoId();
    final preferences = await SharedPreferences.getInstance();
    final generation = preferences.getInt('native_config_generation') ?? 0;
    final preparedDbPath = await _prepareExternalDbSnapshot(serverDbPath);
    final serverDb = await openAppDatabase(preparedDbPath, readOnly: true);
    Directory? stagingDir;
    Database? localDb;

    try {
      // 지원 범위(서버 6~7) 밖의 서버 DB 는 가져오지 않는다 — 무엇이든 바꾸기 전에.
      // 6은 원본 표 없이 그대로 받는다(서버가 같은 업그레이드 로직으로 올리면 채운다).
      _refuseOutOfRangeVersion(
        await serverDb.getVersion(),
        min: serverMinSupportedSchema,
        max: serverSchemaVersion,
        label: '서버',
      );
      // 다른 카카오 계정(또는 주인을 모르는) 서버 DB 는 가져오지 않는다 — 무엇이든 바꾸기 전에
      final fileOwner = await _refuseForeignOwner(
        serverDb,
        'mysafety_sync_meta',
      );
      // 직전 직접 확인의 일회용 티켓을 파일 잠금 안에서 검증·소모한다.
      await _claimImportTicket(
        ticket: ticket,
        purpose: ImportPurpose.serverImport,
        entryPath: serverDbPath,
        stagedDbPath: preparedDbPath,
        fileOwner: fileOwner,
      );
      await _validateServerDbSchema(serverDb);

      stagingDir = await DatabaseFiles.temporary(
        'mysafetyreport_import_staged_',
      );
      final stagedDbPath = join(
        stagingDir.path,
        'standalone_reports_import.db',
      );
      localDb = await _createImportTargetDb(stagedDbPath);

      final serverTables = (await serverDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      )).map((r) => r['name'] as String).toSet();
      final reportTypes = await _columnTypes(localDb, 'reports');

      await _preflightServerPopulation(serverDb, serverTables);

      // 서버 sync_meta 의 'watchlist' 는 구서버의 낡은 사본일 수 있어 쓰지 않는다(S-15). 원천은 mysafety_watchlist.
      final syncMetaRows =
          (await _readServerTable(serverDb, serverTables, 'mysafety_sync_meta'))
              // 'legacy_reset' 은 PC 서버가 자기 DB 를 비웠던 기록(PC 컨테이너 백업 경로 포함)이라 이 기기와 무관하다 —
              // 가져오면 앱이 '이 기기 DB 를 비웠다'는 안내를 잘못 띄운다(2026-10-25 사용자 결정: 가져오지 않는다).
              .where(
                (r) =>
                    r['key'] != 'map_backfill_state' &&
                    r['key'] != 'watchlist' &&
                    r['key'] != legacyResetMetaKey,
              )
              .toList();
      final watchNumbers =
          (await _readServerTable(serverDb, serverTables, 'mysafety_watchlist'))
              .map((r) => r['신고번호']?.toString() ?? '')
              .where((s) => s.isNotEmpty)
              .toSet();

      await _refuseUnknownServerColumns(serverDb, serverTables, localDb);
      int imported = 0;

      await localDb.transaction((txn) async {
        // 행마다 insert 를 기다리면 Android 에서 행마다 플랫폼 채널 왕복이 생긴다 → 500개씩 묶어 보낸다(M-27).
        var batch = txn.batch();
        var queued = 0;
        Future<void> flush() async {
          if (queued == 0) return;
          await batch.commit(noResult: true);
          batch = txn.batch();
          queued = 0;
        }

        Future<void> put(String table, Map<String, Object?> row) async {
          batch.insert(table, row, conflictAlgorithm: ConflictAlgorithm.abort);
          if (++queued >= 500) await flush();
        }

        await for (final rows in _readServerReportRows(
          serverDb,
          serverTables,
        )) {
          for (final row in rows) {
            final reportId = row['ID']?.toString() ?? '';
            if (reportId.isEmpty) throw const FormatException('신고 ID가 비어 있어요.');
            // 값은 바꾸지 않는다(NULL 은 NULL). 모바일에 있는 열만, 계약 타입에 맞춰. category·entry_value·SSNPC 도 서버 행 그대로.
            final importedRow = <String, Object?>{
              for (final e in row.entries)
                if (reportTypes.containsKey(e.key))
                  e.key: _coerceForColumn(e.value, reportTypes[e.key]),
              'raw_content': '',
            };
            importedRow['감시목록'] = watchNumbers.contains(importedRow['신고번호'])
                ? 'Y'
                : 'N';
            await put('reports', importedRow);
            if (row['_sr_raw_present'] != null) {
              await put('report_raw', {
                'ID': reportId,
                'raw_content': row['_sr_raw_content'],
                'raw_type': row['_sr_raw_type'],
                'saved_at': row['_sr_saved_at'],
              });
            }
            imported++;
          }
        }

        for (final row in syncMetaRows) {
          await put('sync_meta', row);
        }
        // 감시목록은 비어 있어도 기록한다(키가 없으면 앱이 예전 값을 남길 수 있음 — M-8).
        await put('sync_meta', {
          'key': 'watchlist',
          'value': watchNumbers.join(','),
        });

        const copied = {
          'mysafety_geocode_cache': 'geocode_cache',
          'mysafety_duplicate_group': DuplicateProjectionService.groupTable,
          'mysafety_duplicate_member': DuplicateProjectionService.memberTable,
          'mysafety_report_override': 'report_override',
          'mysafety_duplicate_decision': 'duplicate_decision',
          'mysafety_report_detail_raw': 'report_detail_raw',
        };
        for (final pair in copied.entries) {
          final types = await _columnTypes(txn, pair.value);
          await for (final rows in _readServerTablePages(
            serverDb,
            serverTables,
            pair.key,
          )) {
            for (final row in rows) {
              await put(pair.value, {
                for (final e in row.entries)
                  if (types.containsKey(e.key))
                    e.key: _coerceForColumn(e.value, types[e.key]),
              });
            }
          }
        }
        await flush();
      });

      await for (final rows in _readServerReportRows(serverDb, serverTables)) {
        final ids = rows.map((r) => r['ID']).toList();
        final marks = List.filled(ids.length, '?').join(',');
        final actualReports = {
          for (final r in await localDb.query(
            'reports',
            where: 'ID IN ($marks)',
            whereArgs: ids,
          ))
            r['ID']: r,
        };
        final actualRaw = {
          for (final r in await localDb.query(
            'report_raw',
            where: 'ID IN ($marks)',
            whereArgs: ids,
          ))
            r['ID']: r,
        };
        for (final row in rows) {
          final expected = <String, Object?>{
            for (final e in row.entries)
              if (reportTypes.containsKey(e.key))
                e.key: _coerceForColumn(e.value, reportTypes[e.key]),
            'raw_content': '',
            '감시목록': watchNumbers.contains(row['신고번호']) ? 'Y' : 'N',
          };
          final actual = actualReports[row['ID']];
          if (actual == null) {
            throw const FormatException('신고 원본 키를 그대로 옮기지 못했어요.');
          }
          _verifyCells('reports', expected, actual);
          if (row['_sr_raw_present'] != null) {
            final raw = actualRaw[row['ID']];
            if (raw == null) {
              throw const FormatException('신고 원문 키를 그대로 옮기지 못했어요.');
            }
            _verifyCells('report_raw', {
              'ID': row['ID'],
              'raw_content': row['_sr_raw_content'],
              'raw_type': row['_sr_raw_type'],
              'saved_at': row['_sr_saved_at'],
            }, raw);
          }
        }
      }
      for (final pair in const {
        'mysafety_geocode_cache': 'geocode_cache',
        'mysafety_duplicate_group': DuplicateProjectionService.groupTable,
        'mysafety_duplicate_member': DuplicateProjectionService.memberTable,
        'mysafety_report_override': 'report_override',
        'mysafety_duplicate_decision': 'duplicate_decision',
        'mysafety_report_detail_raw': 'report_detail_raw',
      }.entries) {
        await _verifyImportedTable(
          serverDb,
          serverTables,
          localDb,
          pair.key,
          pair.value,
        );
      }
      for (final row in syncMetaRows) {
        final actual = await localDb.query(
          'sync_meta',
          where: 'key=?',
          whereArgs: [row['key']],
        );
        if (actual.length != 1) {
          throw const FormatException('앱 정보(메타데이터) 키를 그대로 옮기지 못했어요.');
        }
        _verifyCells('sync_meta', row, actual.single);
      }
      await _refuseForeignOwner(serverDb, 'mysafety_sync_meta');
      final duplicateGroupCount =
          Sqflite.firstIntValue(
            await localDb.rawQuery(
              'SELECT COUNT(*) FROM ${DuplicateProjectionService.groupTable}',
            ),
          ) ??
          0;

      final hasLastSync = syncMetaRows.any(
        (row) => (row['key']?.toString() ?? '') == 'last_sync',
      );
      if (!hasLastSync) {
        await localDb.insert('sync_meta', {
          'key': 'last_sync',
          'value': DateTime.now().toIso8601String(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      if (duplicateGroupCount == 0) {
        await DuplicateProjectionService.refreshDuplicateGroups(localDb);
      }

      final reportCountRows = await localDb.rawQuery(
        'SELECT COUNT(*) AS cnt FROM reports',
      );
      if (reportCountRows.single['cnt'] != imported) {
        throw const FormatException('가져온 결과의 신고 수가 원본과 달라요.');
      }

      // 이미 새 분류 기준으로 모은 PC 자료인가: 스키마 7 이상(상세 원본 저장은 2026-10-17 부터)이고
      // 모든 신고에 PC 3.1.0 출시 뒤에 받은 상세 원본이 있다 → 1회 다시 불러오기를 건너뛴다.
      final standardRows = await localDb.rawQuery(
        'SELECT COUNT(*) AS n, '
        'SUM(CASE WHEN d.fetched_at >= ? THEN 1 ELSE 0 END) AS current '
        'FROM reports r LEFT JOIN report_detail_raw d ON d.ID = r.ID',
        [pcSourceStandardSince],
      );
      final standardTotal = (standardRows.single['n'] as int?) ?? 0;
      final pcCurrentStandard =
          await serverDb.getVersion() >= 7 &&
          standardTotal > 0 &&
          standardRows.single['current'] == standardTotal;

      await localDb.close();
      localDb = null;
      // 개인 DB 교체 직전 커뮤니티 dataset 선회전 — 실패하면 교체하지 않는다(H-02).
      await _publishDatabaseExchange(
        stagedDbPath,
        'server_import',
        destination: destination,
        owner: owner,
        generation: generation,
        scopeRoot: scopeRoot,
      );
      _invalidateProjectRowsCache();
      if (pcCurrentStandard) {
        // 표시를 못 남겨도 가져오기는 끝났다 — 그 경우 예전처럼 다시 불러오기를 한 번 한다.
        try {
          final store = await CommunityStore.open(scopeRoot: scopeRoot);
          await store.setMeta(
            '$pcImportCurrentMetaPrefix${await store.localDatasetId()}',
            pcImportStandardVersion,
          );
        } catch (_) {}
      }
      return imported;
    } finally {
      await serverDb.close();
      if (localDb != null) {
        try {
          await localDb.close();
        } catch (_) {}
      }
      if (stagingDir != null) {
        try {
          await DatabaseFiles.remove(stagingDir, recursive: true);
        } catch (_) {}
      }
      await _cleanupPreparedSnapshot(preparedDbPath);
    }
  }

  static Future<void> _publishDatabaseExchange(
    String prepared,
    String reason, {
    required String destination,
    required String? owner,
    required int generation,
    String? scopeRoot,
  }) async {
    Future<void> checkScope() async {
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      if ((preferences.getInt('native_config_generation') ?? 0) != generation ||
          owner == null ||
          await currentKakaoId() != owner ||
          await getDbPath() != destination) {
        throw ForeignDatabaseException(
          'DB를 준비하는 동안 계정이나 저장 위치가 바뀌었어요. 자료는 바꾸지 않았어요.',
        );
      }
    }

    await checkScope();
    await closeDb();
    final store = await CommunityStore.open(scopeRoot: scopeRoot);
    await LocalDatabaseExchange.recover(destination, store: store);
    final pendingUndo = File(
      '$destination.import-undo-pending-${newUuidV4()}.db',
    );
    String? previousHash;
    try {
      if (await File(destination).exists()) {
        final checkpoint = await openAppDatabase(
          destination,
          singleInstance: false,
        );
        Future<void> flushWal() async {
          final result = await checkpoint.rawQuery(
            'PRAGMA wal_checkpoint(TRUNCATE)',
          );
          if (result.length != 1 || result.single.values.length != 3) {
            throw DbBusyException('자료 저장이 끝나기를 기다려 주세요.');
          }
          final values = result.single.values.toList();
          if (values[0] != 0 ||
              values[1] != values[2] ||
              !const [0, -1].contains(values[1])) {
            throw DbBusyException('자료 저장이 끝나기를 기다려 주세요.');
          }
        }

        try {
          await flushWal();
          await checkpoint.transaction(
            (tx) => copyReadOnlyDatabaseSnapshot(
              destination,
              pendingUndo.path,
              sourceSnapshot: tx,
            ),
          );
          await flushWal();
        } finally {
          await checkpoint.close();
        }
        await DatabaseFiles.requireCheckpointedClosed(destination);
        previousHash = await DatabaseFiles.hash(File(destination));
      }
      await LocalDatabaseExchange.publish(
        destination: destination,
        prepared: prepared,
        reason: reason,
        store: store,
        commit: () async {
          await checkScope();
          await _commitImportedDatabaseLocked(
            prepared,
            destination: destination,
          );
        },
      );
      if (await pendingUndo.exists()) {
        var stamp = DateTime.now().millisecondsSinceEpoch;
        var undo = File('$destination.before_import.$stamp.bak');
        while (await undo.exists()) {
          undo = File('$destination.before_import.${++stamp}.bak');
        }
        await DatabaseFiles.rename(pendingUndo, undo);
        await _pruneImportBackups(destination);
      }
    } finally {
      // Failed attempts never enter the three real undo slots. Preserve an
      // unlabelled durable recovery snapshot if the old main is no longer proven.
      if (await pendingUndo.exists() &&
          previousHash != null &&
          await File(destination).exists() &&
          await DatabaseFiles.hash(File(destination)) == previousHash) {
        await DatabaseFiles.removeFamily(pendingUndo.path);
      }
    }
  }

  /// 커뮤니티 dataset 선회전 (보수적): 개인 DB 파일을 교체하기 직전에 호출한다.
  /// 교체가 실패해도 되돌리지 않는다(초기화 1회 추가 비용). 저장소를 열지 못하면 중단한다.
  /// 개인 DB 를 다른 데이터셋으로 바꾸기 직전: 커뮤니티 dataset 을 선회전한다(S-20, PC exchange.restore 와 같은 규칙).
  /// 실패하면 교체하지 않는다 — 옛 journal 과 새 개인 DB 신고가 섞이는 것을 막는다(Sol 통합 검토 H-02).
  static Future<void> _rotateCommunityDataset(
    String reason, {
    String? scopeRoot,
  }) async {
    try {
      final store = await CommunityStore.open(scopeRoot: scopeRoot);
      await store.deactivateContext(reason);
      await store.rotateDataset(reason);
    } catch (e) {
      throw Exception(
        '커뮤니티 공유 정보를 준비하지 못해 DB를 바꾸지 않았어요. ($reason) 다시 시도해 주세요. [$e]',
      );
    }
  }

  /// DB 교체(백업 복원·서버 DB 가져오기·되돌리기) 완료 뒤 부르는 훅(성공·실패 공통 종료).
  /// 새 DB 의 최적화 메타를 재판단한다. `ReportProvider` 가 Standalone 일 때
  /// 최적화를 다시 판단하는 함수로 등록한다(main 시작 때 1회). 없으면 아무 것도 안 한다.
  /// `DbOptimize` 를 직접 import 하지 않고 콜백으로 받는다(순환 import 방지).
  static void Function()? onDatabaseReplaced;

  static void _notifyDatabaseReplaced() {
    try {
      onDatabaseReplaced?.call();
    } catch (_) {}
  }

  /// 모바일 백업 .db 로 현재 DB 를 바꾼다(저장 계층 재설계 R1d, M-11).
  /// 임시 사본에서 종류·버전 확인 → 마이그레이션 → 무결성 검사를 마친 뒤 `_commitImportedDatabase` 로 교체한다
  /// (기존 DB 는 `<db>.before_import.<시각>.bak` 으로 남기고(최근 3개) 실패하면 되돌린다). 서버 DB 는 importFromServerDb 를 쓴다.
  /// [ticket]이 없거나 무효하면 거절한다. FLOW가 verifyForImport로 받아서 넘긴다.
  static Future<void> replaceFromBackup(
    String backupDbPath, {
    required ImportOwnerTicket? ticket,
    ImportPurpose purpose = ImportPurpose.backupRestore,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) async {
    _refuseDuringBackgroundWork('백업 복원을');
    try {
      await _withFileExclusive(
        () => _replaceFromBackupLocked(
          backupDbPath,
          ticket: ticket,
          purpose: purpose,
          scopeRoot: scopeRoot,
        ),
      );
      return;
    } finally {
      // 파일 잠금이 풀린 뒤 — 성공·실패 공통 종료에서 새 DB 의 최적화를 재판단한다.
      _notifyDatabaseReplaced();
    }
  }

  static Future<void> _replaceFromBackupLocked(
    String backupDbPath, {
    required ImportOwnerTicket? ticket,
    required ImportPurpose purpose,
    String? scopeRoot,
  }) async {
    final destination = await getDbPath();
    final owner = await currentKakaoId();
    final preferences = await SharedPreferences.getInstance();
    final generation = preferences.getInt('native_config_generation') ?? 0;
    _invalidateProjectRowsCache();
    if (!File(backupDbPath).existsSync()) {
      throw Exception('백업 파일을 찾지 못했어요: $backupDbPath');
    }
    final kind = await detectDbKind(backupDbPath);
    if (kind != 'mobile') {
      throw Exception('이 앱의 백업 파일이 아니에요. ($kind) 서버 DB는 서버 DB 가져오기로 가져와 주세요.');
    }
    final preparedDbPath = await _prepareExternalDbSnapshot(backupDbPath);
    Directory? stagingDir;
    Database? staged;
    try {
      stagingDir = await DatabaseFiles.temporary(
        'mysafetyreport_restore_staged_',
      );
      final stagedPath = join(stagingDir.path, 'standalone_reports_restore.db');
      await DatabaseFiles.copy(File(preparedDbPath), File(stagedPath));
      for (final ext in ['-wal', '-shm']) {
        final side = File('$preparedDbPath$ext');
        if (side.existsSync()) {
          await DatabaseFiles.copy(side, File('$stagedPath$ext'));
        }
      }

      final probe = await openAppDatabase(
        stagedPath,
        readOnly: true,
        singleInstance: false,
      );
      final version = await probe.getVersion();
      String? probeError;
      if (version >= mobileMinSupportedSchema && version <= dbVersion) {
        // 다른 카카오 계정(또는 주인을 모르는) 백업은 복원하지 않는다(직전 DB 되돌리기도 이 경로) — 무엇이든 바꾸기 전에
        try {
          final fileOwner = await _refuseForeignOwner(probe, 'sync_meta');
          // 직전 직접 확인의 일회용 티켓을 파일 잠금 안에서 검증·소모한다.
          await _claimImportTicket(
            ticket: ticket,
            purpose: purpose,
            entryPath: backupDbPath,
            stagedDbPath: stagedPath,
            fileOwner: fileOwner,
          );
        } on ForeignDatabaseException catch (e) {
          probeError = e.message;
        }
      }
      await probe.close();
      if (probeError != null) throw ForeignDatabaseException(probeError);
      if (version <= 0) {
        throw Exception('백업 파일의 DB 버전을 알 수 없어요.');
      }
      // 지원 범위(모바일 17~19) 밖은 거절한다(2026-10-17 명세 2절).
      // 범위 안의 예전 백업(17)은 아래에서 같은 업그레이드 로직으로 올려서 받는다(원본 표는 비어 있다).
      _refuseOutOfRangeVersion(
        version,
        min: mobileMinSupportedSchema,
        max: dbVersion,
        label: '앱',
      );
      if (version < dbVersion) {
        await migrate17To18(stagedPath);
        final upgraded = await migrate18To19(stagedPath);
        if (upgraded == null) {
          throw Exception(
            '예전 백업을 새 형식으로 바꾸지 못했어요. (DB 버전 $version) DB는 바꾸지 않았어요.',
          );
        }
      }

      staged = await _createImportTargetDb(stagedPath);
      await staged.delete(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['map_backfill_state'],
      );
      await DuplicateProjectionService.refreshDuplicateGroups(staged);
      final integrity = (await staged.rawQuery(
        'PRAGMA integrity_check',
      )).first.values.first;
      if (integrity != 'ok') {
        throw Exception('백업 파일 검사에서 문제가 발견됐어요: $integrity');
      }
      // 서버 DB 가져오기의 면제 조건과 같은 조건(현행 스키마·원본 기준)으로 판정한다.
      // 상세 원본 표는 스키마 18부터 있으므로 그 이전 백업은 여기서 걸러진다.
      // 옛 백업·원본 기준 미달 백업은 면제하지 않는다 — 그대로 다시 불러오기가 필요하다.
      final standardRows = await staged.rawQuery(
        'SELECT COUNT(*) AS n, '
        'SUM(CASE WHEN d.fetched_at >= ? THEN 1 ELSE 0 END) AS current '
        'FROM reports r LEFT JOIN report_detail_raw d ON d.ID = r.ID',
        [pcSourceStandardSince],
      );
      final standardTotal = (standardRows.single['n'] as int?) ?? 0;
      final restoreCurrentStandard =
          version >= 18 &&
          standardTotal > 0 &&
          standardRows.single['current'] == standardTotal;
      await staged.close();
      staged = null;
      // 개인 DB 교체 직전 커뮤니티 dataset 선회전 — 실패하면 교체하지 않는다(H-02).
      await _publishDatabaseExchange(
        stagedPath,
        'restore',
        destination: destination,
        owner: owner,
        generation: generation,
        scopeRoot: scopeRoot,
      );
      _invalidateProjectRowsCache();
      if (restoreCurrentStandard) {
        // 표시를 못 남겨도 복원은 끝났다 — 그 경우 예전처럼 다시 불러오기를 한 번 한다.
        try {
          final store = await CommunityStore.open(scopeRoot: scopeRoot);
          await store.setMeta(
            '$pcImportCurrentMetaPrefix${await store.localDatasetId()}',
            pcImportStandardVersion,
          );
        } catch (_) {}
      }
    } finally {
      if (staged != null) {
        try {
          await staged.close();
        } catch (_) {}
      }
      if (stagingDir != null) {
        try {
          await DatabaseFiles.remove(stagingDir, recursive: true);
        } catch (_) {}
      }
      await _cleanupPreparedSnapshot(preparedDbPath);
    }
  }

  static Future<Map<String, dynamic>?> getEditableRecord(
    String reportId,
  ) async {
    final d = await db;
    final rows = await d.query(
      effectiveReportsView,
      where: 'ID = ?',
      whereArgs: [reportId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Map<String, dynamic>.from(rows.first);
  }

  /// 사용자가 고친 필드 → 안전신문고 원본 값(편집 화면의 "수정됨"·원본 보기·되돌리기용, R4).
  static Future<Map<String, String?>> getSiteValuesOfEditedFields(
    String reportId,
  ) async {
    final d = await db;
    final edited = await d.query(
      'report_override',
      columns: ['column_name'],
      where: 'ID = ?',
      whereArgs: [reportId],
    );
    if (edited.isEmpty) return const {};
    final site = await d.query(
      'reports',
      where: 'ID = ?',
      whereArgs: [reportId],
      limit: 1,
    );
    if (site.isEmpty) return const {};
    return {
      for (final row in edited)
        row['column_name'] as String: site.first[row['column_name']]
            ?.toString(),
    };
  }

  static Future<bool> updateEditableRecord(
    String reportId,
    Map<String, dynamic> values,
  ) async {
    // 편집값은 사용자 수정값 표에 저장한다(결정 D-1, M-12). 사이트 원본(reports)은 그대로라 재조회가 편집을 되돌리지 않는다.
    // 보낸 필드만 다루고, 원본과 같아지면(앞뒤 공백 무시) 수정값을 지워 원본으로 되돌린다(M-13).
    final d = await db;
    final siteRows = await d.query(
      'reports',
      where: 'ID = ?',
      whereArgs: [reportId],
      limit: 1,
    );
    if (siteRows.isEmpty) return false;
    final site = siteRows.first;
    final editable = EditorSchema.defaultDetailFields.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;
    await d.transaction((txn) async {
      for (final entry in values.entries) {
        if (!editable.contains(entry.key)) continue;
        final value = entry.value?.toString();
        if (value == '6개월 초과') continue; // 화면용 가림 글자는 수정값이 아니다
        await txn.delete(
          'report_override',
          where: 'ID = ? AND column_name = ?',
          whereArgs: [reportId, entry.key],
        );
        final siteValue = _stringify(site[entry.key]);
        if ((value ?? '') != siteValue &&
            (value ?? '').trim() != siteValue.trim()) {
          await txn.insert('report_override', {
            'ID': reportId,
            'column_name': entry.key,
            'value': value,
            'updated_at': now,
          });
        }
      }
    });
    _invalidateProjectRowsCache();
    return true;
  }

  // ── 내부 변환 ─────────────────────────────────────────────────────────────

  static Report _rowToReport(
    Map<String, dynamic> r, {
    bool detailLoaded = true,
  }) {
    final agency = registryDisplayAgency(
      r['처리기관코드'],
      r['처리기관'] as String? ?? '',
    );
    return Report(
      id: r['ID'] as String? ?? '',
      reportNumber: r['신고번호'] as String? ?? '',
      name: r['신고명'] as String? ?? '',
      date: r['신고일'] as String? ?? '',
      responseDate: r['답변일'] as String? ?? '',
      agency: agency,
      // NULL 보존: DB NULL 을 '' 로 바꾸면 다시 저장할 때 '' 가 된다(REVIEW2 중간-3).
      agencyCode: r['처리기관코드'] as String?,
      manager: r['담당자'] as String? ?? '',
      status: r['처리상태'] as String? ?? '',
      result: r['상태'] as String? ?? '',
      fineInfo: r['범칙금_과태료'] as String? ?? '',
      penaltyPoints: r['벌점'] as String? ?? '',
      carNumber: r['차량번호'] as String? ?? '',
      // fine_estimate(row-estimate, 2026-10-12): 목록·상세·내보내기가 같은 추정 판정을 쓰려면
      // 이 네 열도 compact 목록·내보내기 열 목록에 함께 있어야 한다(listCardColumns·exportReportColumns).
      ssnpcCd: r['ssnpc_cd'] as String?,
      ssnpcType: r['ssnpc_type'] as String?,
      entryValue: r['entry_value'] as String? ?? '',
      photoFirstCapture: r['사진_첫촬영'] as String?,
      photoLastCapture: r['사진_끝촬영'] as String?,
      law: r['위반법규'] as String? ?? '',
      location: r['위반장소'] as String? ?? '',
      occurrenceDate: r['발생일자'] as String? ?? '',
      occurrenceTime: r['발생시각'] as String? ?? '',
      reportContent: r['신고내용'] as String? ?? '',
      processContent: r['처리내용'] as String? ?? '',
      attachedPhotos: r['첨부사진'] as String? ?? '',
      attachedFiles: r['첨부파일'] as String? ?? '',
      supplementPhotos: r['보완_첨부사진'] as String? ?? '',
      supplementFiles: r['보완_첨부파일'] as String? ?? '',
      mapImage: r['지도'] as String? ?? '',
      pollStatus: r['만족도조사여부'] as String? ?? '답변 대기',
      processingFinish: r['종결여부'] as String? ?? 'N',
      rating: (r['별점'] as num?)?.toInt(),
      ratingCause: r['별점사유'] as String? ?? '',
      category: r['category'] as String? ?? '',
      syncedAt: _toEpochMillis(r['synced_at']),
      supplementCount: (r['보완횟수'] as num?)?.toInt() ?? 0,
      supplementCountKnown: r['보완횟수'] != null,
      supplementOpen: (r['보완_미응답'] as String? ?? 'N') == 'Y',
      supplementRequester: r['보완_요청자'] as String? ?? '',
      supplementRequestedAt: r['보완_요청일시'] as String? ?? '',
      supplementCompletedAt: r['보완_완료일시'] as String? ?? '',
      supplementRequest: r['보완_요청_내용'] as String? ?? '',
      supplementOpinion: r['보완_신고자_의견'] as String? ?? '',
      detailLoaded: detailLoaded,
    );
  }
}

// ── 집계 헬퍼 ────────────────────────────────────────────────────────────────
