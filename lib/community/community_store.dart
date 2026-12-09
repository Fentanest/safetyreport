import 'auth/fence_facts.dart';
import 'backfill_store.dart' show backfillSchema;
import 'creation_scope.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'creation_scope_record.dart';
import 'lease_liveness.dart';
// 커뮤니티 공유용 로컬 저장소 `community.db` (contracts/community-ingest/local-store.md).
//
// 개인 DB와 별도 파일이다. 일반 DB 백업·복원·clearAll은 이 파일을 건드리지 않는다.
// 공유 기록 내보내기는 별도 진단 사본만 만들며 복원하거나 연결을 활성화하지 않는다.
// 앱 isolate 와 Workmanager 백그라운드 isolate 가 함께 열 수 있다 → WAL + busy_timeout, 쓰기는 짧은 트랜잭션,
// 동시 업로드·초기화는 leases 표로 막는다. 비밀(토큰·연결 비밀)은 여기에 두지 않는다(secure storage).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
// The app pins sqflite_common with its SQLite backend.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/batch.dart' show SqfliteBatchMixin;
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;
import '../services/sqlite_connection.dart';
import '../services/file_storage.dart';
import '../services/database_snapshot.dart';
import '../services/db_export_diagnostics.dart';

part 'community_creation.dart';
part 'community_store_connection.dart';

const int communityStoreSchemaVersion = 5;
const String communityStoreFileName = 'community.db';

const List<String> _schema = [
  '''CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)''',
  '''CREATE TABLE IF NOT EXISTS context (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  state TEXT NOT NULL CHECK (state IN ('active','inactive')),
  contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER, dataset_key TEXT,
  consent_grant_id TEXT, policy_version TEXT, consent_text_sha256 TEXT, source_app TEXT, source_mode TEXT,
  verified_at TEXT, inactive_reason TEXT)''',
  '''CREATE TABLE IF NOT EXISTS source_journal (
  event_id TEXT PRIMARY KEY,
  project_namespace TEXT NOT NULL, local_dataset_id TEXT NOT NULL, dataset_key TEXT,
  source_report_id TEXT NOT NULL, source_revision INTEGER NOT NULL,
  event_type TEXT NOT NULL, captured_at TEXT NOT NULL, capture_trigger TEXT NOT NULL,
  rebuild_run_id TEXT, schema_version INTEGER NOT NULL, parser_version TEXT NOT NULL,
  payload_json TEXT NOT NULL, payload_sha256 TEXT NOT NULL, eligible INTEGER NOT NULL,
  contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER, consent_grant_id TEXT,
  personal_save_state TEXT NOT NULL DEFAULT 'pending' CHECK (personal_save_state IN ('pending','saved','failed')),
  ack_status TEXT, receipt_id TEXT, acked_at TEXT, projection_status TEXT, blocked_reason TEXT,
  UNIQUE (local_dataset_id, source_revision))''',
  '''CREATE INDEX IF NOT EXISTS source_journal_report ON source_journal(local_dataset_id, source_report_id, source_revision)''',
  '''CREATE TABLE IF NOT EXISTS outbox (
  event_id TEXT PRIMARY KEY REFERENCES source_journal(event_id),
  state TEXT NOT NULL CHECK (state IN ('pending','in_flight','retry_wait','auth_required','blocked','dead_letter')),
  attempt_count INTEGER NOT NULL DEFAULT 0, next_retry_at TEXT, lease_owner TEXT, lease_until TEXT,
  last_error_code TEXT, last_request_id TEXT, enqueued_trigger TEXT NOT NULL, enqueued_at TEXT NOT NULL)''',
  '''CREATE INDEX IF NOT EXISTS outbox_due ON outbox(state, next_retry_at)''',
  '''CREATE TABLE IF NOT EXISTS report_latest (
  local_dataset_id TEXT NOT NULL, source_report_id TEXT NOT NULL, event_id TEXT NOT NULL,
  payload_sha256 TEXT NOT NULL, eligible INTEGER NOT NULL, source_generation INTEGER NOT NULL,
  PRIMARY KEY (local_dataset_id, source_report_id))''',
  '''CREATE TABLE IF NOT EXISTS report_latest_staging (
  run_id TEXT NOT NULL, source_report_id TEXT NOT NULL, event_id TEXT NOT NULL,
  payload_sha256 TEXT NOT NULL, eligible INTEGER NOT NULL, PRIMARY KEY (run_id, source_report_id))''',
  '''CREATE TABLE IF NOT EXISTS detail_status (
  local_dataset_id TEXT NOT NULL, source_report_id TEXT NOT NULL, c_now_label TEXT NOT NULL, observed_at TEXT NOT NULL,
  PRIMARY KEY (local_dataset_id, source_report_id))''',
  '''CREATE TABLE IF NOT EXISTS server_completed (
  dataset_key TEXT NOT NULL, key_prefix TEXT NOT NULL, fetched_at TEXT NOT NULL, PRIMARY KEY (dataset_key, key_prefix))''',
  '''CREATE TABLE IF NOT EXISTS upload_runs (
  run_id TEXT PRIMARY KEY, trigger TEXT NOT NULL, schedule_key TEXT, contributor_fingerprint TEXT,
  started_at TEXT NOT NULL, finished_at TEXT,
  result TEXT CHECK (result IN ('running','no_change','success','partial','auth_required','consent_required',
                                'connection_required','offline','failed','deferred')),
  counts_json TEXT NOT NULL DEFAULT '{}', request_ids TEXT NOT NULL DEFAULT '[]', error_code TEXT)''',
  '''CREATE TABLE IF NOT EXISTS schedule_runs (
  project_namespace TEXT NOT NULL, contributor_fingerprint TEXT NOT NULL, local_dataset_id TEXT NOT NULL,
  writer_epoch INTEGER NOT NULL, schedule_key TEXT NOT NULL, scheduled_date_kst TEXT NOT NULL, due_at_utc TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('due','running','succeeded','deferred','failed')),
  attempts INTEGER NOT NULL DEFAULT 0, last_attempt_at TEXT, finished_at TEXT, deferred_reason TEXT,
  lease_owner TEXT, lease_until TEXT, run_id TEXT,
  PRIMARY KEY (project_namespace, contributor_fingerprint, local_dataset_id, writer_epoch, schedule_key))''',
  '''CREATE TABLE IF NOT EXISTS leases (name TEXT PRIMARY KEY, owner TEXT NOT NULL, until TEXT NOT NULL)''',
  '''CREATE TABLE IF NOT EXISTS rebuild_jobs (
  run_id TEXT PRIMARY KEY, required_version TEXT NOT NULL, local_dataset_id TEXT NOT NULL,
  source_account_namespace TEXT NOT NULL, state TEXT NOT NULL, phase TEXT, confirmed_at TEXT,
  started_at TEXT, updated_at TEXT NOT NULL, completed_at TEXT, list_complete INTEGER NOT NULL DEFAULT 0,
  counts_json TEXT NOT NULL DEFAULT '{}', backup_ref TEXT, backup_check TEXT, last_error TEXT,
  source_generation INTEGER, gaps_accepted_at TEXT)''',
  '''CREATE UNIQUE INDEX IF NOT EXISTS rebuild_one_active ON rebuild_jobs(required_version, local_dataset_id, source_account_namespace)
  WHERE state NOT IN ('completed','completed_with_gaps','abandoned')''',
  '''CREATE TABLE IF NOT EXISTS rebuild_items (
  run_id TEXT NOT NULL, source_report_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('pending','fetched','failed_retryable','failed_permanent')),
  attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT, event_id TEXT, last_list_label TEXT,
  PRIMARY KEY (run_id, source_report_id))''',
];

// 번호 붙은 단계(v → 문장 목록). 한 단계는 한 트랜잭션, 기존 행 보존(community.db 를 지우지 않는다). PC community_store._MIGRATIONS 와 같다.
const String _uploadRunResults =
    "'running','no_change','success','partial','auth_required','consent_required','connection_required',"
    "'offline','failed','deferred','sent','no_pending','not_due','cooldown','busy_other_run',"
    "'needs_auth','needs_consent','blocked_gate','more_pending'";
const Map<int, List<String>> _migrations = {
  5: [
    'CREATE TABLE upload_runs_v5 (run_id TEXT PRIMARY KEY, trigger TEXT NOT NULL, schedule_key TEXT,'
        ' contributor_fingerprint TEXT, started_at TEXT NOT NULL, finished_at TEXT,'
        " result TEXT CHECK (result IN ($_uploadRunResults,'writer_superseded')), "
        " counts_json TEXT NOT NULL DEFAULT '{}', request_ids TEXT NOT NULL DEFAULT '[]', error_code TEXT)",
    'INSERT INTO upload_runs_v5 SELECT * FROM upload_runs',
    'DROP TABLE upload_runs',
    'ALTER TABLE upload_runs_v5 RENAME TO upload_runs',
    'CREATE INDEX IF NOT EXISTS upload_runs_started ON upload_runs(started_at)',
  ],
  4: ['ALTER TABLE source_journal ADD COLUMN raw_event_json TEXT'],
  3: ['ALTER TABLE source_journal ADD COLUMN report_number TEXT'],
  // v2 (2026-09-27 업로드 장애 대응 UC-1): 영속 전송 제어 표, upload_runs 결과 코드 확장(표 재생성·행 보존)
  2: [
    "CREATE TABLE IF NOT EXISTS upload_control (scope TEXT PRIMARY KEY,"
        " state TEXT NOT NULL CHECK (state IN ('ready','cooling_down','probing')),"
        ' next_attempt_at TEXT, consecutive_failures INTEGER NOT NULL DEFAULT 0, last_error_code TEXT,'
        ' updated_at TEXT NOT NULL)',
    'CREATE TABLE upload_runs_v2 (run_id TEXT PRIMARY KEY, trigger TEXT NOT NULL, schedule_key TEXT,'
        ' contributor_fingerprint TEXT, started_at TEXT NOT NULL, finished_at TEXT,'
        ' result TEXT CHECK (result IN ($_uploadRunResults)),'
        " counts_json TEXT NOT NULL DEFAULT '{}', request_ids TEXT NOT NULL DEFAULT '[]', error_code TEXT)",
    'INSERT INTO upload_runs_v2 SELECT run_id, trigger, schedule_key, contributor_fingerprint, started_at,'
        ' finished_at, result, counts_json, request_ids, error_code FROM upload_runs',
    'DROP TABLE upload_runs',
    'ALTER TABLE upload_runs_v2 RENAME TO upload_runs',
    'CREATE INDEX IF NOT EXISTS upload_runs_started ON upload_runs(started_at)',
    'CREATE INDEX IF NOT EXISTS journal_ack ON source_journal(acked_at)',
  ],
};

const List<String> contextFields = [
  'contributor_fingerprint',
  'connection_id',
  'writer_epoch',
  'dataset_key',
  'consent_grant_id',
  'policy_version',
  'consent_text_sha256',
  'source_app',
  'source_mode',
];

String isoUtc(DateTime t) {
  final u = t.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}T${two(u.hour)}:${two(u.minute)}:${two(u.second)}.${three(u.millisecond)}Z';
}

/// `leases.owner`·`leases.until` as the text this store writes.
///
/// Both columns are `TEXT NOT NULL`. SQLite applies TEXT affinity, so an
/// inserted number is stored as its decimal text and null is refused; only a
/// BLOB (a copied, restored or tampered database) stays non-text. Such a row
/// is not a lease this store can judge, so name it and fail closed instead of
/// letting a bare `as String` throw an untyped cast error.
({String owner, String until}) leaseRowText(Map<String, Object?> row) {
  final owner = row['owner'];
  final until = row['until'];
  if (owner is! String || until is! String) {
    throw StateError('lease_row_malformed');
  }
  return (owner: owner, until: until);
}

/// 공개 설정의 Supabase URL 로 만든 네임스페이스(PC `project_namespace` 와 같은 규칙).
String projectNamespace(String? supabaseUrl) {
  var s = (supabaseUrl ?? '').trim().toLowerCase();
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  if (s.isEmpty) return 'unconfigured';
  return sha256.convert(utf8.encode(s)).toString().substring(0, 16);
}

String newUuidV4([Random? random]) {
  final r = random ?? Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// The database opened, but migration/initialization failed and the rollback
/// `close()` failed too. Keeps the original open failure and its stack (first)
/// and the close failure and its stack (second) so a cleanup failure cannot
/// hide why the store could not be opened.
class CommunityStoreOpenFailure implements Exception {
  CommunityStoreOpenFailure({
    required this.error,
    required this.stackTrace,
    required this.closeError,
    required this.closeStackTrace,
    required this.dbStillOpen,
  });

  /// The first failure (migration or initialization) that started the rollback.
  final Object error;
  final StackTrace stackTrace;

  /// The failure of the rollback `close()`.
  final Object closeError;
  final StackTrace closeStackTrace;

  /// Whether the database was still open when the rollback close failed.
  final bool dbStillOpen;

  /// The open failure first, the close failure second.
  List<Object> get errors => List.unmodifiable([error, closeError]);

  @override
  String toString() {
    final b = StringBuffer(
      'CommunityStoreOpenFailure: open failed ($error) and rollback close '
      'failed ($closeError)',
    );
    if (dbStillOpen) b.write('; database still open');
    b
      ..write('\n[open error] $error\n$stackTrace')
      ..write('\n[close error] $closeError\n$closeStackTrace');
    return b.toString();
  }
}

class CommunityStore {
  CommunityStore._(
    this.db,
    this.path, {
    this.creationScopeRoot,
    this.openedFileIdentity,
    LeaseLiveness? liveness,
  }) : _liveness = liveness ?? LeaseLiveness.system;

  /// Borrow an existing connection for SQL helpers. No open/migration, UUID,
  /// session or permission is created; the caller retains connection ownership.
  factory CommunityStore.attached(Database db, {LeaseLiveness? liveness}) =>
      CommunityStore._(db, db.path, liveness: liveness);

  final Database db;
  final String path;
  final LeaseLiveness _liveness;

  bool isLeaseOwnerDead(String owner) =>
      _liveness.judge(owner) == LeaseOwnerLiveness.dead;

  /// The creation-scope root this store was opened with (tests pass an explicit root; the product uses the
  /// platform's confirmed root, null here). The first bind reads this store's creation record under the same
  /// root (D253).
  final String? creationScopeRoot;

  /// The DB file identity observed when this store was opened. It is the
  /// coordinated platform's file identity (Android/Darwin) or, on a
  /// non-coordinated host such as the Linux test VM, the identity of the real
  /// file behind [path]. Null for in-memory stores or when the identity could
  /// not be read. Workers compare it with the current file identity so a file
  /// swapped under an open store is visible before any work starts.
  final String? openedFileIdentity;
  static final Map<String, Future<CommunityStore>> _open = {};
  static final Map<String, _CommunityConnection> _connections = {};
  static final Map<String, Completer<void>> _exchanges = {};

  /// Keep the cached store valid for the gate and its existing consumers.
  /// Only connections admitted before the exchange are closed here. Reads and
  /// writes on newly opened handles still go through the native coordinator.
  static Future<T> withFileExchange<T>(
    String path,
    Future<T> Function() body, {
    bool waitForDrain = true,
  }) async {
    final key = (await DatabaseStorage.resolve(path)).path;
    if (_exchanges.containsKey(key) ||
        (_open.containsKey(key) && !_connections.containsKey(key))) {
      throw const DatabaseStorageBusy();
    }
    final barrier = _exchanges[key] = Completer<void>();
    try {
      await _connections[key]?.suspend();
      return await DatabaseStorage.withExchange(
        path,
        body,
        waitForDrain: waitForDrain,
      );
    } finally {
      _exchanges.remove(key);
      barrier.complete();
    }
  }

  static Future<void> _drain(String path) async {
    final key = (await DatabaseStorage.resolve(path)).path;
    final pending = _open[key];
    if (pending == null) return;
    final store = await pending;
    final connection = store.db;
    if (connection is! _CommunityConnection) return;
    while (connection._users != 0) {
      await (connection._idle ??= Completer<void>()).future;
    }
    if (_exchanges.containsKey(key)) return;
    final barrier = _exchanges[key] = Completer<void>();
    try {
      await connection.suspend();
    } finally {
      _exchanges.remove(key);
      barrier.complete();
    }
  }

  /// Keep connection-local state, such as TEMP tables, across several calls.
  /// Call the returned release function in finally.
  Future<void Function()> retainConnection() async {
    final connection = db;
    if (connection is! _CommunityConnection) return () {};
    return connection.use((_) async {
      connection._users++;
      var released = false;
      return () {
        if (released) return;
        released = true;
        connection._release();
      };
    });
  }

  /// `path` 를 주지 않으면 앱 DB 폴더의 `community.db`. 테스트는 databaseFactory(ffi)·임시 경로를 준다.
  ///
  /// [creation]은 이 파일을 처음 만드는 주체·작업의 기술자다. 파일이 실제로
  /// 처음 만들어질 때만 같은 단계 트랜잭션 안에서 receipt로 남고, 이미 있던
  /// 파일에는 절대 사후 부착하지 않는다. 넘기지 않으면 unspecified로 남는다.
  /// 열기 전에는 `<path>.publish-journal`을 확인한다. 끊긴 게시
  /// (PLANNED·TARGET_DURABLE)가 있으면 owner primitive로 같은 작업을
  /// 이어서 끝낸 뒤에 연다. 거절·파손된 기록이면 fail-closed로 열지 않고
  /// 그대로 둔다(읽지 못한 것을 "없음"으로 치지 않는다).
  static Future<CommunityStore> open({
    String? path,
    DatabaseFactory? factory,
    CommunityCreation? creation,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
  }) async {
    final requested =
        path ?? p.join(await getDatabasesPath(), communityStoreFileName);
    final resolved = (await DatabaseStorage.resolve(requested)).path;
    onAppDatabaseDrain(CommunityStore, _drain);
    while (_exchanges.containsKey(resolved)) {
      await _exchanges[resolved]!.future;
    }
    final pending = _open.putIfAbsent(resolved, () async {
      // F6 전송 격리가 끝나지 않았으면 이 묶음의 어떤 쓰기(원 생성 record, 끊긴 발행 이어하기,
      // SQLite 파일)보다 먼저 거절한다. 원 생성 record 묶음도 전송 판정 근거다.
      await DatabaseStorage.requireCommunityOpenAllowed(resolved);
      // openAppDatabase가 파일을 만들기 전에 선재 여부를 확정한다.
      // 없던 파일이면 먼저 원 생성 record를 확보한다(PREPARED persist 뒤에
      // 첫 파일 — 확보 못하면 시작하지 않는다).
      final filePreExists = File(resolved).existsSync();
      if (!filePreExists) {
        // 부모 디렉터리를 먼저 만든다(실패는 typed). 그래도 부모가 없으면
        // canonicalize가 거절한다 — 폴백 키 0 (P1-2).
        try {
          // 파일 쓰기 경계: 디렉터리 생성도 app_file_storage를 거친다. DB 부모는 private root가 아니라서
          // DB 전용 입구로 만든다(OWNER 12회차 P1: Android 새 설치 첫 열기가 막히던 원인).
          await DatabaseStorage.ensureDatabaseParent(resolved);
        } catch (e) {
          throw CreationScopeException(CreationScopeFailure.rootUnavailable, e);
        }
        // format2 저널이 있는데 record가 없으면, ensureForOpen이 record를
        // 만들기 전에 거절한다(새 record로 세탁하지 않는다 — 변조·미완성).
        // PUBLISHED 저널은 끊긴 것이 아니라 끝난 것이어서 제외한다.
        final journal = await PublicationJournal.read(
          PublishPaths.journalFor(resolved),
        );
        if (journal != null &&
            journal.phase != PublicationPhase.published &&
            journal.format != 1) {
          if (await _creationOpFor(resolved, scopeRoot: scopeRoot) == null) {
            throw StateError('원 생성 기록 없이 끊긴 발행을 이어하지 않았어요.');
          }
        }
        // 원 생성 record 확보 (optlink-4.9 §3: PREPARED persist 뒤에 첫 파일).
        // 실패하면 typed로 그대로 던진다(추정 생성 0). Opus open-path hunk에서
        // 부르기로 한 호출을 OWNER 파일에서 이행한다(총괄 재배정).
        await CreationScope.ensureForOpen(resolved, scopeRoot: scopeRoot);
      }
      await _recoverInterruptedPublication(resolved, scopeRoot: scopeRoot);
      final f = factory ?? databaseFactory;
      Future<Database> connect({String? expectedIdentity}) => openAppDatabase(
        resolved,
        factory: f,
        busyTimeoutMs: 30000,
        singleInstance: true,
        onConfigure: (d) async {
          if (expectedIdentity != null &&
              await DatabaseFiles.identity(File(resolved)) != expectedIdentity) {
            throw const DatabaseStorageBusy();
          }
          await d.rawQuery('PRAGMA journal_mode=WAL');
          await d.execute('PRAGMA foreign_keys=ON');
          await d.execute('PRAGMA synchronous=FULL');
        },
      );
      final db = await connect();
      final store = CommunityStore._(db, resolved, creationScopeRoot: scopeRoot);
      try {
        await store._migrate(
          resolved: resolved,
          creation: creation ?? const CommunityCreation.unspecified(),
          scopeRoot: scopeRoot,
        );
        if (Platform.isIOS || !DatabaseStorage.platform.coordinated) {
          final identity = await _openFileIdentity(resolved);
          return CommunityStore._(
            db,
            resolved,
            creationScopeRoot: scopeRoot,
            openedFileIdentity: identity,
          );
        }
        final identity = await DatabaseFiles.identity(File(resolved));
        final connection = _connections[resolved] = _CommunityConnection(
          db,
          resolved,
          () async {
            // A reconnect is never a creation path. The onConfigure check
            // repeats the identity proof with the connection lease held.
            if (!await File(resolved).exists()) {
              throw const DatabaseStorageBusy();
            }
            return connect(expectedIdentity: identity);
          },
        );
        return CommunityStore._(
          connection,
          resolved,
          creationScopeRoot: scopeRoot,
          openedFileIdentity: identity,
        );
      } catch (error, stack) {
        // A failed rollback close used to replace the original migration
        // failure. Keep both, and keep the open failure's stack as the main
        // one, until the caller can report the live database.
        try {
          await db.close();
        } catch (closeError, closeStack) {
          Error.throwWithStackTrace(
            CommunityStoreOpenFailure(
              error: error,
              stackTrace: stack,
              closeError: closeError,
              closeStackTrace: closeStack,
              dbStillOpen: db.isOpen,
            ),
            stack,
          );
        }
        rethrow;
      }
    });
    try {
      return await pending;
    } catch (_) {
      if (identical(_open[resolved], pending)) _open.remove(resolved);
      rethrow;
    }
  }

  /// Capture the identity of a real file behind [resolved] on a host whose
  /// storage platform is not coordinated (Linux tests). In-memory names have
  /// no file and stay null. A read failure is not fatal here: the worker's own
  /// strict read reports the closed diagnostic at work time.
  static Future<String?> _openFileIdentity(String resolved) async {
    if (!File(resolved).existsSync()) return null;
    try {
      return await DatabaseFiles.identity(File(resolved));
    } catch (_) {
      return null;
    }
  }

  /// 테스트 전용: 열린 인스턴스를 닫고 캐시에서 뺀다.
  static Future<void> closeForTest(String path) async {
    // The native engine can already be detached in test teardown.
    final key = p.normalize(p.absolute(path));
    final pending = _open.remove(key);
    if (pending != null) {
      final connection = (await pending).db;
      await connection.close();
      if (identical(_connections[key], connection)) _connections.remove(key);
    }
  }

  /// 끊긴 no-clobber 게시를 이어서 끝낸다. 기록이 없거나 이미 끝난
  /// 게시(PUBLISHED)는 그대로 둔다. 끊긴 게시가 있으면 같은 작업의 기록대로
  /// owner primitive에 이어하기를 맡기고, 파손된 기록·거절이면 그대로
  /// throw한다(열지 않는다). 이 검사는 읽기 전용이며, 게시의 마무리는
  /// primitive가 같은 작업 기록으로만 한다.
  static Future<void> _recoverInterruptedPublication(
    String resolved, {
    String? scopeRoot,
  }) async {    final journalPath = PublishPaths.journalFor(resolved);
    final record = await PublicationJournal.read(journalPath);
    if (record == null || record.phase == PublicationPhase.published) return;
    // 고정 namespace 강제: journal이 가리키는 target·stage가 이 파일의
    // 고정 이름이 아니면 이어하지 않고 닫는다(타깃 바깥 게시는 없다).
    if (record.target != resolved ||
        record.stage != PublishPaths.stageFor(resolved)) {
      throw StateError('발행 기록의 대상이 이 파일이 아니어서 열지 않았어요.');
    }
    // 원 생성 바인딩 (optlink-4.9): scope-era 저널(format2)은 record와 짝이어야
    // 이어한다. record가 없으면 fail-closed로 거절한다(추정 재개 0). legacy
    // format1 저널은 record 이전 시대의 것으로 기존 경로를 그대로 둔다.
    String? creationOp;
    if (record.format != 1) {
      creationOp = await _creationOpFor(resolved, scopeRoot: scopeRoot);
      if (creationOp == null) {
        throw StateError('원 생성 기록 없이 끊긴 발행을 이어하지 않았어요.');
      }
    }
    await DatabaseStorage.publishNoReplace(
      PublishEntry(
        op: record.op,
        stage: record.stage,
        target: record.target,
        expectedHash: record.hash,
        epoch: record.epoch,
        strategy: record.strategy,
        creationOp: creationOp,
      ),
    );
  }

  /// record의 creationOperationId를 읽는다. 없거나·읽히지 않거나·위조면 null.
  static Future<String?> _creationOpFor(
    String resolved, {
    String? scopeRoot,
  }) async {
    try {
      final canonical = await CreationScopeRecord.canonicalize(resolved);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot,
      );
      if (!await file.exists()) return null;
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      if (decoded == null) return null;
      if (decoded['logicalStore'] != canonical) return null;
      final op = decoded['creationOperationId'];
      return op is String && op.isNotEmpty ? op : null;
    } catch (_) {
      return null;
    }
  }

  /// record 바인딩(record op/D/논리저장소)과 SQL 영수증 v2를 대조한다.
  ///
  /// - 짝이 맞으면 [ReceiptBindingVerified].
  /// - record 없음·파손·외부·영수증 없음/v1/파손·불일치면
  ///   [ReceiptBindingMismatched](fail-closed, 재시도해도 같음).
  /// - 읽기 실패(잠김·IO·루트 미해결 등)면 [ReceiptBindingTransient]로
  ///   원인을 보존한다 — 일시 실패를 "바인딩 없음"으로 합치지 않는다(P3).
  ///   던지지 않는다(열기는 _completeRecordPublication이 결과로 판단한다).
  Future<ReceiptBindingCheck> _verifyReceiptBinding(
    String resolved, {
    String? scopeRoot,
  }) async {
    // recordUnreadable: 슬롯 없음(legacy·unknown).
    // recordMalformed: 파손·필드 위조·영수증 없음/v1/파손/불일치.
    // recordForeign: 다른 저장소의 record.
    // 읽기 실패(잠김·IO·루트 미해결)는 Transient으로 보존한다(P3).
    try {
      final canonical = await CreationScopeRecord.canonicalize(resolved);
      final file = await CreationScopeRecord.fileFor(
        canonical,
        scopeRoot: scopeRoot,
      );
      if (!await CreationScopeRecord.slotExists(file)) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordUnreadable,
        );
      }
      final decoded = CreationScopeRecord.decode(await file.readAsString());
      if (decoded == null) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      if (decoded['logicalStore'] != canonical) {
        return const ReceiptBindingMismatched(CreationScopeFailure.recordForeign);
      }
      final op = decoded['creationOperationId'];
      final dbUuid = decoded['dbUuid'];
      if (op is! String ||
          op.isEmpty ||
          dbUuid is! String ||
          dbUuid.isEmpty) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      final rows = await db.query(
        'meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['creation_receipt'],
      );
      if (rows.isEmpty) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      final raw = rows.single['value'];
      if (raw is! String) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      final receipt = CommunityCreationReceipt.parse(raw);
      if (receipt == null || receipt.creationOperationId == null) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      if (receipt.creationOperationId != op ||
          receipt.dbUuid != dbUuid ||
          receipt.logicalStore != canonical) {
        return const ReceiptBindingMismatched(
          CreationScopeFailure.recordMalformed,
        );
      }
      return const ReceiptBindingVerified();
    } catch (e) {
      return ReceiptBindingTransient(e);
    }
  }

  /// 게시 확정. record phase와 바인딩 검증을 대조해 [CreationScope]로 넘긴다.
  /// 열기를 막지 않는다: 결과는 버리지 않고 deferred면 typed 사유를 진단에
  /// 남긴다(삼킴 0, 다음 open이 다시 시도한다).
  Future<PublicationCompletion> _completeRecordPublication(
    String resolved, {
    String? scopeRoot,
    required bool minted,
  }) async {
    final binding = await _verifyReceiptBinding(
      resolved,
      scopeRoot: scopeRoot,
    );
    final completion = await CreationScope.completeRecordPublication(
      resolved,
      scopeRoot: scopeRoot,
      binding: binding,
      minted: minted,
    );
    final deferred = completion;
    if (deferred is PublicationDeferred) {
      RuntimeDiagnostics.localDb('publish_deferred', deferred.cause);
    }
    return completion;
  }

  /// v1 표를 만든 뒤 번호 붙은 단계로 올린다(각 단계 한 트랜잭션, 기존 행 보존).
  ///
  /// receipt v2는 record가 있을 때만 민팅한다(없으면 legacy·unknown으로 두고
  /// 손대지 않는다 — 사후 부착 금지). UUID D와 receipt는 같은 genesis
  /// 트랜잭션에서 함께 커밋한다(계약 §3).
  Future<void> _migrate({
    required String resolved,
    required CommunityCreation creation,
    String? scopeRoot,
  }) async {
    for (final sql in [..._schema, ...backfillSchema]) {
      await db.execute(sql);
    }
    var mintedV2 = false;
    final version = await db.transaction((tx) async {
      final rows = await tx.rawQuery(
        "SELECT value FROM meta WHERE key='schema_version'",
      );
      if (rows.isEmpty) {
        await tx.insert('meta', {'key': 'schema_version', 'value': '1'});
        // UUID D는 record binding이 있으면 그것을 쓰고, 없으면 새로 민팅한다.
        final binding = await _readScopeRecord(resolved, scopeRoot: scopeRoot);
        await tx.insert('meta', {
          'key': 'local_dataset_id',
          'value': binding?.dbUuid ?? newUuidV4(),
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await tx.insert('meta', {
          'key': 'next_revision',
          'value': '1',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await tx.insert('meta', {
          'key': 'dataset_history',
          'value': '[]',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        mintedV2 = await writeCreationReceiptOnce(
          tx,
          creation,
          logicalStore: resolved,
          binding: binding,
        );
        return 1;
      }
      final v = int.parse(rows.first['value'] as String);
      if (v > communityStoreSchemaVersion) {
        throw StateError('community.db schema $v is newer than this app');
      }
      return v;
    });
    if (version == 1 && mintedV2) {
      // 이 열기에서 v2를 민팅했을 때만 record를 SQL_PREPARED로 전진시킨다.
      // legacy(바인딩 없음)는 건드리지 않는다. 실패는 그대로 던진다(P2-3).
      await CreationScope.advanceRecordToSqlPrepared(
        resolved,
        scopeRoot: scopeRoot,
      );
    }
    // 게시 확정: SQL_PREPARED + 검증된 바인딩이면 PUBLISHED까지 이어간다.
    // 새 설치의 첫 열기에서 끝나고, 중간에 끊겼으면 다음 open이 이어 간다
    // (CS02와 같은 구간 규칙). 바인딩 미검증이면 조용히 둔다(fail-closed).
    await _completeRecordPublication(
      resolved,
      scopeRoot: scopeRoot,
      minted: mintedV2,
    );
    for (var step = version + 1; step <= communityStoreSchemaVersion; step++) {
      await transaction((tx) async {
        // 다른 isolate 가 먼저 올렸으면 건너뛴다(같은 파일을 앱·백그라운드가 함께 연다).
        final now = int.parse(await meta('schema_version', tx) ?? '1');
        if (now >= step) return;
        for (final sql in _migrations[step]!) {
          if (sql.startsWith(
            'ALTER TABLE source_journal ADD COLUMN raw_event_json',
          )) {
            final columns = await tx.rawQuery(
              'PRAGMA table_info(source_journal)',
            );
            if (columns.any((r) => r['name'] == 'raw_event_json')) continue;
          }
          await tx.execute(sql);
        }
        await setMeta('schema_version', '$step', tx);
      });
    }
  }

  /// SQL helper participation: an outer authorized writer supplies its tx.
  /// This branch never starts another transaction or issues another permit.
  Future<T> transaction<T>(
    Future<T> Function(Transaction tx) action, {
    Transaction? executor,
  }) => executor == null
      ? db.transaction(action, exclusive: true)
      : Future<T>.sync(() => action(executor));

  Future<String?> meta(String key, [DatabaseExecutor? ex]) async {
    final rows = await FenceFacts.metaRows(ex ?? db, key);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  Future<void> setMeta(String key, String value, [DatabaseExecutor? ex]) =>
      (ex ?? db).insert('meta', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<String> localDatasetId([DatabaseExecutor? ex]) async =>
      (await meta('local_dataset_id', ex)) ?? '';

  /// 개인 DB 가 다른 데이터셋이 됐을 때(복원·서버 DB 가져오기·모드 전환·공식 계정 변경). 이전 journal/outbox 는 지우지 않는다.
  Future<String> rotateDataset(
    String reason, {
    String? newDatasetId,
    Transaction? executor,
    Future<void> Function(Transaction tx, String? oldId, String newId)?
    onRotate,
  }) async {
    final newId = newDatasetId ?? newUuidV4();
    Future<void> apply(Transaction tx) async {
      final old = await meta('local_dataset_id', tx);
      final history =
          (jsonDecode(await meta('dataset_history', tx) ?? '[]') as List)
              .cast<Object?>();
      history.add({
        'dataset_id': old,
        'reason': reason,
        'rotated_at': isoUtc(DateTime.now()),
      });
      await setMeta('dataset_history', jsonEncode(history), tx);
      await setMeta('local_dataset_id', newId, tx);
      // 회전에 딸린 로컬 기준선도 함께 확정한다. 실패하면 회전까지 롤백한다.
      await onRotate?.call(tx, old, newId);
    }

    if (executor != null) {
      if (!identical(executor.database, db)) {
        throw ArgumentError('wrong dataset executor');
      }
      await apply(executor);
    } else {
      await transaction(apply);
    }
    return newId;
  }

  /// Includes committed WAL rows, all scopes, ACKs and deletion markers from
  /// one SQLite snapshot. This is diagnostic evidence, not a restorable session.
  Future<void> exportDiagnostics(String target) => DbExportDiagnostics.run(
    DbExportStep.sharingRecords,
    () => db.transaction((tx) async {
      await copyReadOnlyDatabaseSnapshot(path, target, sourceSnapshot: tx);
    }, exclusive: false),
  );

  /// 트랜잭션 안에서만. 로컬 데이터셋 단조 증가 revision.
  Future<int> nextRevision(Transaction tx) async {
    final value = int.tryParse(await meta('next_revision', tx) ?? '1') ?? 1;
    await setMeta('next_revision', '${value + 1}', tx);
    return value;
  }

  Future<void> raiseRevisionFloor(int lastAccepted) => transaction((tx) async {
    final value = int.tryParse(await meta('next_revision', tx) ?? '1') ?? 1;
    if (value <= lastAccepted) {
      await setMeta('next_revision', '${lastAccepted + 1}', tx);
    }
  });

  Future<Map<String, Object?>?> context([DatabaseExecutor? ex]) async {
    final rows = await FenceFacts.contextRows(ex ?? db);
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  Future<Map<String, Object?>?> activeContext([DatabaseExecutor? ex]) async {
    final c = await context(ex);
    return (c != null && c['state'] == 'active') ? c : null;
  }

  Future<void> setContext(
    Map<String, Object?> fields, {
    DatabaseExecutor? executor,
  }) async {
    final unknown = fields.keys
        .where((k) => !contextFields.contains(k))
        .toList();
    if (unknown.isNotEmpty) {
      throw ArgumentError('unknown context fields: $unknown');
    }
    final row = <String, Object?>{
      'id': 1,
      'state': 'active',
      'verified_at': isoUtc(DateTime.now()),
      'inactive_reason': null,
    };
    for (final k in contextFields) {
      row[k] = fields[k];
    }
    await (executor ?? db).insert(
      'context',
      row,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deactivateContext(
    String reason, {
    DatabaseExecutor? executor,
    bool preserveUnshared = false,
  }) async {
    Future<void> apply(DatabaseExecutor tx) async {
      if (preserveUnshared) {
        final existing = await context(tx);
        // 미공유 폰에는 빈 context 행을 만들지 않는다. 이미 있는 빈 비활성 행
        // (중립 placeholder, 철회·거절 뒤 남은 행)도 건드리지 않아 다른 이유로
        // 덮어쓰지 않는다.
        if (existing == null) return;
        final emptyInactive =
            existing['state'] == 'inactive' &&
            existing.containsKey('verified_at') &&
            existing['verified_at'] == null &&
            contextFields.every(
              (field) => existing.containsKey(field) && existing[field] == null,
            );
        if (emptyInactive) return;
      }
      final n = await tx.rawUpdate(
        "UPDATE context SET state='inactive', inactive_reason=? WHERE id=1",
        [reason],
      );
      if (n == 0) {
        await tx.insert('context', {
          'id': 1,
          'state': 'inactive',
          'inactive_reason': reason,
        });
      }
    }

    if (executor != null) {
      await apply(executor);
    } else {
      await transaction(apply);
    }
  }

  Future<bool> acquireLease(
    String name,
    String owner,
    Duration duration, {
    Transaction? executor,
  }) => transaction((tx) async {
    final now = DateTime.now();
    // Status probes already use CloudAvailability's own liveness source.
    final recoverDeadOwner =
        name == 'upload' ||
        name == 'personal_sync' ||
        name == 'v3-attestation';
    final rows = await tx.rawQuery(
      'SELECT owner, until FROM leases WHERE name=?',
      [name],
    );
    if (rows.isNotEmpty) {
      final lease = leaseRowText(rows.first);
      if (lease.owner != owner &&
          lease.until.compareTo(isoUtc(now)) > 0 &&
          !(recoverDeadOwner && isLeaseOwnerDead(lease.owner))) {
        return false;
      }
    }
    await tx.insert('leases', {
      'name': name,
      'owner': owner,
      'until': isoUtc(now.add(duration)),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  }, executor: executor);

  /// 소유자가 같을 때만 연장(heartbeat). 다른 실행이 가져갔으면 false — 그 뒤로는 새 배치를 보내지 않는다.
  /// 트랜잭션 안에서는 같은 executor로 호출한다(직접 db를 쓰면 sqflite 교착).
  /// 트랜잭션 안에서 lease 소유권을 읽기 전용으로 확인한다(heartbeat 없음).
  Future<bool> renewLease(
    String name,
    String owner,
    Duration duration, [
    DatabaseExecutor? ex,
  ]) async {
    final n = await (ex ?? db).rawUpdate(
      'UPDATE leases SET until=? WHERE name=? AND owner=? AND until>?',
      [
        isoUtc(DateTime.now().add(duration)),
        name,
        owner,
        isoUtc(DateTime.now()),
      ],
    );
    return n == 1;
  }

  /// 트랜잭션 안에서 lease 소유권을 읽기 전용으로 확인한다(heartbeat 없음).
  /// queue fence처럼 같은 DB 트랜잭션 안에서는 executor로 읽어야 한다.
  Future<Map<String, Object?>?> leaseRow(
    String name, [
    DatabaseExecutor? ex,
  ]) async {
    final executor = ex ?? db;
    final rows = await FenceFacts.rows(
      executor,
      'lease:$name',
      () => executor.rawQuery(
        'SELECT owner, until FROM leases WHERE name=?',
        [name],
      ),
    );
    if (rows.isEmpty) return null;
    final row = Map<String, Object?>.from(rows.single);
    leaseRowText(row);
    return row;
  }

  Future<void> releaseLease(
    String name,
    String owner, [
    DatabaseExecutor? executor,
  ]) => (executor ?? db).delete(
    'leases',
    where: 'name=? AND owner=?',
    whereArgs: [name, owner],
  );
}
