import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../community/community_store.dart';
import '../community/rebuild/community_rebuild.dart'
    show communityRebuildRequiredVersion;
import '../community/rebuild/personal_rebuild_state.dart';
import '../community/v3/wire.dart' show v3Hash;
import '../models/rating_lookup.dart';
import '../models/report.dart';
import 'duplicate_projection_service.dart';
import 'file_storage.dart';
import 'local_database_exchange.dart';
import 'local_db_service.dart';
import 'local_owner/restore_token_holder.dart';
import 'photo_capture_time.dart';
import 'raw_detail.dart';
import 'server_restore_client.dart';
import 'sqlite_connection.dart' show openAppDatabase;
import 'standalone_parser.dart';

/// 복원 방식(D547).
enum ServerRestoreMode {
  /// 첫 실행 빈 DB. `community.db` 를 만들지 않는 개인 DB 전용 교환.
  fresh,

  /// 기존 폰 「없는 신고만 채우기」. 없는 ID 만 일반 개인 쓰기로 추가한다.
  fillMissing,

  /// 기존 폰 「통째로 덮어쓰기」. 확인 뒤 `.before_import.<ms>.bak` 을 남기고 바꾼다.
  overwrite,
}

/// 401 만료 뒤 `/nonce` → 카카오 로그인을 다시 하고 새 id_token 을 돌려준다.
/// 사용자가 취소하면 null(복원도 취소).
typedef RestoreReauth = Future<String?> Function();

typedef RestoreProgress = void Function(int received, int? total);

/// 「통째로 덮어쓰기」 전에 사라질 항목·건수 5종(D547).
class ServerRestorePreview {
  const ServerRestorePreview({
    required this.watchlistCount,
    required this.overrideCount,
    required this.duplicateDecisionCount,
    required this.localOnlyReportCount,
    required this.unsentReportCount,
  });

  final int watchlistCount;
  final int overrideCount;
  final int duplicateDecisionCount;
  final int localOnlyReportCount;
  final int unsentReportCount;
}

class ServerRestoreOutcome {
  const ServerRestoreOutcome({required this.restored, required this.total});

  final int restored;
  final int total;
}

/// 서버 백업을 스테이징 DB 에 받아 검증·재구성한 뒤, 경로별로 개인 DB 에만 반영한다.
///
/// 모든 파일 생성·복사·이름 바꾸기·삭제는 `LocalDbService`·`DatabaseFiles`·
/// `LocalDatabaseExchange` 를 통한다. 개인 DB 스키마·파서는 일반 동기화와 같은
/// 함수를 쓰므로 저장 결과가 같다.
class ServerRestoreService {
  ServerRestoreService({
    required this.client,
    Future<Database> Function()? liveDb,
    Future<String> Function()? liveDbPath,
    Future<void> Function()? closeLiveDb,
    Future<String> Function()? communityDbPath,
    String Function()? now,
    Future<void> Function(Duration)? wait,
    this.maxRetryAfterAttempts = 3,
  }) : _liveDb = liveDb ?? (() => LocalDbService.db),
       _liveDbPath = liveDbPath ?? LocalDbService.getDbPath,
       _closeLiveDb = closeLiveDb ?? LocalDbService.closeDb,
       _communityDbPath = communityDbPath ?? LocalDatabaseExchange.communityDbPath,
       _now = now ?? (() => DateTime.now().toUtc().toIso8601String()),
       _wait = wait ?? _defaultWait;

  final ServerRestoreClient client;
  final Future<Database> Function() _liveDb;
  final Future<String> Function() _liveDbPath;
  final Future<void> Function() _closeLiveDb;
  final Future<String> Function() _communityDbPath;
  final String Function() _now;
  final Future<void> Function(Duration) _wait;

  /// I3: 서버가 `Retry-After` 를 알려 준 `429`·`503` 을 같은 커서로 이어받을 때
  /// 연속으로 기다릴 수 있는 횟수. 페이지가 하나라도 성공하면 0 으로 돌아간다.
  final int maxRetryAfterAttempts;
  final _restoreToken = RestoreTokenHolder();

  static Future<void> _defaultWait(Duration delay) => Future<void>.delayed(delay);

  static const stageMetaKey = 'server_restore_stage_v1';
  static const summaryMetaKey = 'server_restore_v1';
  static const baselineMetaKey = 'server_restore_baseline_v1';

  String get stagingSuffix => '.restore-stage.db';

  Future<String> stagingPath() async => '${await _liveDbPath()}$stagingSuffix';

  /// 받은 자료를 모두 검증하고 스테이징 DB 를 완성한다. 끝나면 [commit] 을 부른다.
  ///
  /// [idToken] 은 이 호출이 끝나면 지운다(성공·실패·취소 공통). 다중 페이지 도중
  /// 401 이면 [reauth] 로 새 id_token 을 받아 같은 커서에서 이어받는다.
  Future<ServerRestoreOutcome> restore({
    required ServerRestoreMode mode,
    required String datasetKey,
    required RestoreTokenHolder idToken,
    required String memberId,
    RestoreReauth? reauth,
    RestoreProgress? onProgress,
  }) => LocalDbService.runServerRestore(() async {
    try {
      if (mode == ServerRestoreMode.fresh) {
        final community = await _communityDbPath();
        if (await _exists(community)) {
          throw const ServerRestoreFailure(
            ServerRestoreErrorKind.sharedStorePresent,
          );
        }
      }
      final liveBefore = await _fingerprint(await _liveDb());
      final staged = await _stage(
        mode: mode,
        datasetKey: datasetKey,
        idToken: idToken,
        memberId: memberId,
        reauth: reauth,
        onProgress: onProgress,
      );
      switch (mode) {
        case ServerRestoreMode.fresh:
          final stagedCount = await _countStagedReports(staged);
          await _finishStaging(staged, memberId: memberId, datasetKey: datasetKey);
          await staged.close();
          final after = await _fingerprint(await _liveDb());
          if (!_sameFingerprint(liveBefore, after)) {
            throw const ServerRestoreFailure(
              ServerRestoreErrorKind.concurrentWrite,
            );
          }
          await _closeLiveDb();
          await LocalDatabaseExchange.publishPersonalOnly(
            destination: await _liveDbPath(),
            prepared: await stagingPath(),
          );
          return ServerRestoreOutcome(restored: stagedCount, total: stagedCount);
        case ServerRestoreMode.fillMissing:
          final outcome = await _insertMissing(staged, liveBefore);
          await staged.close();
          await _deleteStaging();
          return outcome;
        case ServerRestoreMode.overwrite:
          await _finishStaging(staged, memberId: memberId, datasetKey: datasetKey);
          await _writeBaselineFingerprint(staged, liveBefore);
          await staged.close();
          await commitOverwrite();
          final total = await _countLiveReports();
          return ServerRestoreOutcome(restored: total, total: total);
      }
    } finally {
      idToken.clear();
      _restoreToken.clear();
    }
  });

  /// 「통째로 덮어쓰기」 미리보기. 스테이징을 먼저 완성한다(D547: 건수는 서버
  /// 자료를 모두 받은 뒤 정확히 센다). 확인 뒤 [commitOverwrite] 를 부른다.
  Future<ServerRestorePreview> prepareOverwrite({
    required String datasetKey,
    required RestoreTokenHolder idToken,
    required String memberId,
    RestoreReauth? reauth,
    RestoreProgress? onProgress,
  }) => LocalDbService.runServerRestore(() async {
    try {
      final liveBefore = await _fingerprint(await _liveDb());
      final staged = await _stage(
        mode: ServerRestoreMode.overwrite,
        datasetKey: datasetKey,
        idToken: idToken,
        memberId: memberId,
        reauth: reauth,
        onProgress: onProgress,
      );
      await _finishStaging(staged, memberId: memberId, datasetKey: datasetKey);
      await _writeBaselineFingerprint(staged, liveBefore);
      await staged.close();
      return await _preview();
    } finally {
      idToken.clear();
      _restoreToken.clear();
    }
  });

  /// 사용자가 5종 건수를 확인한 뒤에만 부른다. 스테이징은 이미 완성돼 있다.
  Future<void> commitOverwrite() => LocalDbService.runServerRestore(() async {
    final baseline = await _readBaselineFingerprint();
    if (baseline == null) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    }
    if (!await _exists(await stagingPath())) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    }
    final after = await _fingerprint(await _liveDb());
    if (!_sameFingerprint(baseline, after)) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.concurrentWrite);
    }
    final personalOnly = !await _exists(await _communityDbPath());
    // D547: 「통째로 덮어쓰기」는 공유 연동 여부와 관계없이 직전 개인 DB 사본을 남긴다.
    await _backupBeforeOverwrite();
    if (!personalOnly) {
      await _closeLiveDb();
      final store = await CommunityStore.open();
      await LocalDatabaseExchange.publish(
        destination: await _liveDbPath(),
        prepared: await stagingPath(),
        reason: 'server_restore',
        store: store,
        commit: () async => _commitPrepared(await _liveDbPath()),
      );
    } else {
      await _closeLiveDb();
      await LocalDatabaseExchange.publishPersonalOnly(
        destination: await _liveDbPath(),
        prepared: await stagingPath(),
      );
    }
  });

  Future<ServerRestorePreview> _preview() async {
    final live = await _liveDb();
    final staged = await _openStagingIfComplete();
    if (staged == null) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    }
    try {
      final watch = _firstInt(
        await live.rawQuery("SELECT COUNT(*) AS n FROM reports WHERE 감시목록='Y'"),
      );
      final overrides = _firstInt(
        await live.rawQuery('SELECT COUNT(*) AS n FROM report_override'),
      );
      final decisions = _firstInt(
        await live.rawQuery('SELECT COUNT(*) AS n FROM duplicate_decision'),
      );
      final local = (await live.query('reports', columns: ['ID']))
          .map((r) => r['ID']! as String)
          .toSet();
      final server = await _stagedIds(staged);
      final unsent = await _unsentReportCount();
      return ServerRestorePreview(
        watchlistCount: watch,
        overrideCount: overrides,
        duplicateDecisionCount: decisions,
        localOnlyReportCount: local.difference(server).length,
        unsentReportCount: unsent,
      );
    } finally {
      await staged.close();
    }
  }

  Future<int> _unsentReportCount() async {
    final path = await _communityDbPath();
    if (!await _exists(path)) return 0;
    Database? community;
    try {
      community = await openAppDatabase(path, readOnly: true, singleInstance: false);
      final tables = (await community.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
        "('v3_source_queue','source_journal','outbox')",
      )).map((r) => r['name'] as String).toSet();
      final parts = <String>[];
      if (tables.contains('v3_source_queue')) {
        parts.add(
          "SELECT source_id AS id FROM v3_source_queue WHERE delivery='pending'",
        );
      }
      if (tables.contains('source_journal')) {
        final outboxJoin = tables.contains('outbox')
            ? 'LEFT JOIN outbox o ON o.event_id=j.event_id'
            : '';
        final outboxWhere = tables.contains('outbox')
            ? "OR (o.event_id IS NOT NULL AND o.state IN "
                  "('pending','in_flight','retry_wait','auth_required','blocked'))"
            : '';
        parts.add(
          'SELECT j.source_report_id AS id FROM source_journal j $outboxJoin '
          'WHERE j.ack_status IS NULL '
          "OR j.ack_status NOT IN ('stored','accepted','transferred','no_change','stale_ignored','duplicate') "
          '$outboxWhere',
        );
      }
      if (parts.isEmpty) return 0;
      final rows = await community.rawQuery(
        'SELECT COUNT(DISTINCT id) AS n FROM (${parts.join(' UNION ')})',
      );
      return _firstInt(rows);
    } catch (_) {
      // 공유 DB 를 읽지 못하면 0 이라고 주장하지 않고 복원을 멈춘다(건수 안내가 틀리면 안 된다).
      throw const ServerRestoreFailure(ServerRestoreErrorKind.serviceUnavailable);
    } finally {
      await community?.close();
    }
  }

  /// 덮어쓰기 확인 취소·화면 이탈 시 받아 둔 스테이징을 즉시 지운다.
  /// 살아 있는 개인 DB 는 건드리지 않는다.
  Future<void> discardStaging() => LocalDbService.runServerRestore(
    () => _deleteStaging(),
  );

  /// 현재 개인 DB 신고 수(복원 결과 0건 안내용).
  Future<int> liveReportCount() => _countLiveReports();

  Future<Database> _stage({
    required ServerRestoreMode mode,
    required String datasetKey,
    required RestoreTokenHolder idToken,
    required String memberId,
    RestoreReauth? reauth,
    RestoreProgress? onProgress,
  }) async {
    var staged = await _openOrCreateStaging(datasetKey);
    var cursor = await _resumeCursor(staged, datasetKey);
    var restoreToken = _restoreToken.peek();
    var token = idToken.peek();
    var received = await _stageItemCount(staged);
    int? total;
    var retryAfterAttempts = 0;
    while (true) {
      ServerRestorePage page;
      try {
        page = await client.fetchPage(
          datasetKey: datasetKey,
          cursor: cursor,
          idToken: token,
          restoreToken: restoreToken,
          forceOidc: cursor != null && restoreToken == null,
        );
      } on ServerRestoreFailure catch (error) {
        if (error.requiresLogin && reauth != null) {
          final next = await reauth();
          if (next == null) {
            throw const ServerRestoreFailure(ServerRestoreErrorKind.cancelled);
          }
          token = next;
          idToken.put(next);
          restoreToken = null;
          continue;
        }
        // I3: 서버가 Retry-After 를 준 429·503 은 그 시간만큼 쉬었다가 같은
        // 커서로 다시 받는다. 이미 커밋한 페이지와 restoreToken 은 그대로 둔다.
        final delay = _retryAfterDelay(error);
        if (delay != null) {
          if (retryAfterAttempts >= maxRetryAfterAttempts) rethrow;
          retryAfterAttempts++;
          await _wait(delay);
          continue;
        }
        rethrow;
      }
      retryAfterAttempts = 0;
      _verifyItems(page.items);
      final reports = [
        for (final item in page.items) _reportFromItem(item, datasetKey),
      ];
      await staged.transaction((txn) async {
        for (final r in reports) {
          await LocalDbService.upsertReportInto(
            txn,
            r.report,
            r.category,
            r.entryValue,
            rawContent: r.rawContent,
            ratingLookup: RatingLookup.found,
            photoCapture: r.photo,
            ssnpcCd: r.ssnpcCd,
            ssnpcType: r.ssnpcType,
            rawDetail: r.rawDetail,
          );
        }
        await _writeStageMeta(
          txn,
          datasetKey,
          cursor: page.nextCursor,
          received: received + page.items.length,
        );
      });
      received += page.items.length;
      total = page.total;
      onProgress?.call(received, page.total);
      restoreToken = page.restoreToken;
      _restoreToken.put(restoreToken);
      token = null;
      idToken.clear();
      if (page.nextCursor == null) break;
      cursor = page.nextCursor;
    }
    if (received < total) {
      // 서버 total 은 참고값이지만, 끝(next_cursor == null)인데 받은 수가 더 적으면
      // 조용히 넘기지 않는다.
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    return staged;
  }

  /// I3: `Retry-After` 가 붙은 `429 rate_limited`·`503 service_unavailable` 만
  /// 기다렸다 다시 시도한다. `503 purge_in_progress` 는 삭제 정리 중이라 두드리지
  /// 않고, Retry-After 가 없는 실패는 기존 계약대로 이번 실행을 멈추고 저장된
  /// 커서에서 다음 실행에 이어받는다.
  Duration? _retryAfterDelay(ServerRestoreFailure error) {
    if (error.kind != ServerRestoreErrorKind.rateLimited &&
        error.kind != ServerRestoreErrorKind.serviceUnavailable) {
      return null;
    }
    final after = error.retryAfter;
    if (after == null) return null;
    return Duration(seconds: after.inSeconds.clamp(1, 120));
  }

  Future<Database> _openOrCreateStaging(String datasetKey) async {
    final path = await stagingPath();
    if (await _exists(path)) {
      try {
        final existing = await LocalDbService.openPersonalDatabaseAt(path);
        final meta = await _readJsonMeta(existing, stageMetaKey);
        if (meta != null && meta['dataset_key'] == datasetKey) return existing;
        await existing.close();
      } catch (_) {
        // 손상된 스테이징은 새로 만든다(살아 있는 DB 는 건드리지 않았다).
      }
      await _deleteStaging();
    }
    final created = await LocalDbService.openPersonalDatabaseAt(path);
    await created.insert('sync_meta', {
      'key': stageMetaKey,
      'value': jsonEncode({
        'version': 1,
        'dataset_key': datasetKey,
        'cursor': null,
        'received': 0,
        'updated_at': _now(),
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return created;
  }

  Future<String?> _resumeCursor(Database staged, String datasetKey) async {
    final meta = await _readJsonMeta(staged, stageMetaKey);
    if (meta == null || meta['dataset_key'] != datasetKey) return null;
    final cursor = meta['cursor'];
    return cursor is String && cursor.isNotEmpty ? cursor : null;
  }

  Future<int> _stageItemCount(Database staged) async {
    final meta = await _readJsonMeta(staged, stageMetaKey);
    return (meta?['received'] as int?) ?? 0;
  }

  Future<void> _writeStageMeta(
    DatabaseExecutor txn,
    String datasetKey, {
    required String? cursor,
    required int received,
  }) => txn.insert('sync_meta', {
    'key': stageMetaKey,
    'value': jsonEncode({
      'version': 1,
      'dataset_key': datasetKey,
      'cursor': cursor,
      'received': received,
      'updated_at': _now(),
    }),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> _finishStaging(
    Database staged, {
    required String memberId,
    required String datasetKey,
  }) async {
    await DuplicateProjectionService.refreshDuplicateGroups(staged);
    final integrity = await staged.rawQuery('PRAGMA integrity_check');
    if (integrity.isEmpty || integrity.first.values.first != 'ok') {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    final generation = await PersonalRebuildState.rotateGeneration(staged);
    await PersonalRebuildState.writeExemption(staged, generation, {
      'kind': 'server_restore_v1',
      'version': communityRebuildRequiredVersion,
    });
    final count = _firstInt(
      await staged.rawQuery('SELECT COUNT(*) AS n FROM reports'),
    );
    await staged.transaction((txn) async {
      await txn.insert('sync_meta', {
        'key': 'kakao_member_id',
        'value': memberId,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // 완료 요약은 유효한 응답의 끝(next_cursor == null)을 받은 뒤에만 쓴다.
      // purge_in_progress·service_unavailable 오류면 이 함수에 닿지 않는다.
      await txn.insert('sync_meta', {
        'key': summaryMetaKey,
        'value': jsonEncode({
          'version': 1,
          'status': 'done',
          'dataset_key': datasetKey,
          'reports': count,
          'completed_at': _now(),
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      // 스테이징 커서는 완료 뒤 필요 없다. 남기면 다음 복원이 이어받기로 오해한다.
      await txn.delete('sync_meta', where: 'key=?', whereArgs: [stageMetaKey]);
    });
  }

  Future<void> _writeBaselineFingerprint(
    Database staged,
    _RestoreFingerprint fingerprint,
  ) => staged.insert('sync_meta', {
    'key': baselineMetaKey,
    'value': jsonEncode({
      'reports': fingerprint.reports,
      'overrides': fingerprint.overrides,
      'decisions': fingerprint.decisions,
      'digest': fingerprint.digest,
    }),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<_RestoreFingerprint?> _readBaselineFingerprint() async {
    final path = await stagingPath();
    if (!await _exists(path)) return null;
    final staged = await LocalDbService.openPersonalDatabaseAt(path);
    try {
      final meta = await _readJsonMeta(staged, baselineMetaKey);
      if (meta == null) return null;
      final reports = meta['reports'];
      final overrides = meta['overrides'];
      final decisions = meta['decisions'];
      final digest = meta['digest'];
      if (reports is! int ||
          overrides is! int ||
          decisions is! int ||
          digest is! String) {
        return null;
      }
      return _RestoreFingerprint(
        reports: reports,
        overrides: overrides,
        decisions: decisions,
        digest: digest,
      );
    } finally {
      await staged.close();
    }
  }

  Future<ServerRestoreOutcome> _insertMissing(
    Database staged,
    _RestoreFingerprint start,
  ) async {
    final missing = await _missingIds(staged);
    final live = await _liveDb();
    var inserted = 0;
    await live.transaction((txn) async {
      final now = await _fingerprint(txn);
      if (!_sameFingerprint(start, now)) {
        throw const ServerRestoreFailure(ServerRestoreErrorKind.concurrentWrite);
      }
      for (final id in missing) {
        final rows = await staged.query('reports', where: 'ID=?', whereArgs: [id], limit: 1);
        if (rows.isEmpty) continue;
        final itemRows = await staged.query(
          'report_detail_raw',
          where: 'ID=?',
          whereArgs: [id],
          limit: 1,
        );
        final rawRows = await staged.query(
          'report_raw',
          columns: ['raw_content', 'raw_type'],
          where: 'ID=?',
          whereArgs: [id],
          limit: 1,
        );
        final report = _reportFromStagingRow(rows.single);
        await LocalDbService.upsertReportInto(
          txn,
          report.$1,
          report.$2,
          report.$3,
          rawContent: rawRows.isEmpty
              ? ''
              : (rawRows.single['raw_content'] as String? ?? ''),
          rawType: rawRows.isEmpty
              ? 'report_body'
              : (rawRows.single['raw_type'] as String? ?? 'report_body'),
          ratingLookup: RatingLookup.found,
          photoCapture: report.$5,
          ssnpcCd: report.$1.ssnpcCd,
          ssnpcType: report.$1.ssnpcType,
          rawDetail: itemRows.isEmpty
              ? null
              : RawDetailUpsert(
                  zlib: Uint8List.fromList((itemRows.single['raw_zlib']! as List).cast<int>()),
                  sha256: itemRows.single['raw_sha256']! as String,
                  size: itemRows.single['raw_size']! as int,
                  fetchedAt: itemRows.single['fetched_at']! as String,
                  source: itemRows.single['source']! as String,
                ),
        );
        inserted++;
      }
      final finalFingerprint = await _fingerprint(txn);
      if (finalFingerprint.reports != start.reports + inserted) {
        throw const ServerRestoreFailure(ServerRestoreErrorKind.concurrentWrite);
      }
      await txn.insert('sync_meta', {
        'key': summaryMetaKey,
        'value': jsonEncode({
          'version': 1,
          'status': 'done',
          'mode': 'fill_missing',
          'reports_added': inserted,
          'reports_kept': start.reports,
          'completed_at': _now(),
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    await DuplicateProjectionService.refreshDuplicateGroups(live);
    return ServerRestoreOutcome(
      restored: inserted,
      total: inserted,
    );
  }

  Future<Set<String>> _missingIds(Database staged) async {
    final stagedIds = await _stagedIds(staged);
    final live = await _liveDb();
    final liveIds = (await live.query('reports', columns: ['ID']))
        .map((r) => r['ID']! as String)
        .toSet();
    return stagedIds.difference(liveIds);
  }

  Future<Set<String>> _stagedIds(Database staged) async => (await staged.query('reports', columns: ['ID']))
      .map((r) => r['ID']! as String)
      .toSet();

  Future<Database?> _openStagingIfComplete() async {
    final path = await stagingPath();
    if (!await _exists(path)) return null;
    final staged = await LocalDbService.openPersonalDatabaseAt(path);
    final summary = await _readJsonMeta(staged, summaryMetaKey);
    if (summary == null || summary['status'] != 'done') {
      await staged.close();
      return null;
    }
    return staged;
  }

  Future<void> _backupBeforeOverwrite() async {
    await _closeLiveDb();
    if (await _exists(await _liveDbPath())) {
      await LocalDbService.backupBeforeServerRestore();
    }
  }

  Future<void> _commitPrepared(String destination) async {
    await _closeLiveDb();
    final prepared = await stagingPath();
    await LocalDbService.commitPreparedServerRestore(prepared, destination);
  }

  Future<void> _deleteStaging() async {
    final path = await stagingPath();
    if (!await _exists(path)) return;
    await DatabaseFiles.removeFamily(path);
  }

  Future<int> _countStagedReports(Database staged) async => _firstInt(
    await staged.rawQuery('SELECT COUNT(*) AS n FROM reports'),
  );

  Future<int> _countLiveReports() async {
    final live = await _liveDb();
    return _firstInt(await live.rawQuery('SELECT COUNT(*) AS n FROM reports'));
  }

  Future<bool> _exists(String path) async => File(path).exists();

  Future<Map<String, Object?>?> _readJsonMeta(
    DatabaseExecutor x,
    String key,
  ) async {
    final rows = await x.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty || rows.single['value'] is! String) return null;
    try {
      final decoded = jsonDecode(rows.single['value']! as String);
      return decoded is Map ? Map<String, Object?>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  static bool _sameFingerprint(
    _RestoreFingerprint a,
    _RestoreFingerprint b,
  ) =>
      a.reports == b.reports &&
      a.overrides == b.overrides &&
      a.decisions == b.decisions &&
      a.digest == b.digest;

  Future<_RestoreFingerprint> _fingerprint(DatabaseExecutor x) async {
    final reports = _firstInt(
      await x.rawQuery('SELECT COUNT(*) AS n FROM reports'),
    );
    final overrides = _firstInt(
      await x.rawQuery('SELECT COUNT(*) AS n FROM report_override'),
    );
    final decisions = _firstInt(
      await x.rawQuery('SELECT COUNT(*) AS n FROM duplicate_decision'),
    );
    final rows = await x.query(
      'reports',
      columns: ['ID', 'synced_at', '상태', '처리내용', '별점', '별점사유', '감시목록', '신고번호'],
      orderBy: 'ID',
    );
    final digest = sha256
        .convert(utf8.encode(jsonEncode([
          for (final row in rows)
            [
              row['ID'],
              row['synced_at'],
              row['상태'],
              row['처리내용'],
              row['별점'],
              row['별점사유'],
              row['감시목록'],
              row['신고번호'],
            ],
        ])))
        .toString();
    return _RestoreFingerprint(
      reports: reports,
      overrides: overrides,
      decisions: decisions,
      digest: digest,
    );
  }

  int _firstInt(List<Map<String, Object?>> rows) =>
      (rows.isEmpty ? 0 : (rows.first['n'] as int? ?? 0));

  // ── 항목 검증·재구성 ────────────────────────────────────────────────────

  static const _forbiddenReporterKeys = {
    'C_NAME',
    'C_EMAIL',
    'C_PHONE',
    'C_PHONE2',
    'C_ID',
  };

  void _verifyItems(List<ServerRestoreItem> items) {
    for (final item in items) {
      _verifyItem(item);
    }
  }

  void _verifyItem(ServerRestoreItem item) {
    final body = utf8.encode(item.raw.body);
    if (body.length != item.raw.size ||
        sha256.convert(body).toString() != item.raw.sha256) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    Map<String, dynamic> result;
    try {
      final decoded = jsonDecode(item.raw.body);
      if (decoded is! Map || decoded['result'] is! Map) {
        throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
      }
      // 최상위 envelope 전체를 검사한다(신고자 5키가 어디에 있든 거절).
      if (_containsReporterKey(decoded)) {
        throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
      }
      result = Map<String, dynamic>.from(decoded['result'] as Map);
    } on FormatException {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    if (_containsReporterKey(result)) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
    if (v3Hash(item.supplement) != item.supplementSha256) {
      throw const ServerRestoreFailure(ServerRestoreErrorKind.corruptPayload);
    }
  }

  bool _containsReporterKey(Object? value) {
    if (value is Map) {
      for (final entry in value.entries) {
        if (_forbiddenReporterKeys.contains(entry.key)) return true;
        if (_containsReporterKey(entry.value)) return true;
      }
    } else if (value is List) {
      for (final v in value) {
        if (_containsReporterKey(v)) return true;
      }
    }
    return false;
  }

  _ParsedRestoreReport _reportFromItem(
    ServerRestoreItem item,
    String datasetKey,
  ) {
    final decoded = jsonDecode(item.raw.body);
    final detail = Map<String, dynamic>.from((decoded as Map)['result'] as Map);
    final list = item.supplement['list'] is Map
        ? Map<String, Object?>.from(item.supplement['list'] as Map)
        : const <String, Object?>{};
    String? text(Object? v) {
      final t = v?.toString().trim() ?? '';
      return t.isEmpty ? null : t;
    }

    final listData = <String, dynamic>{
      'C_NO': item.sourceReportId,
      if (text(list['title']) != null) 'C_A_TITLE': text(list['title']),
      if (text(list['report_date']) != null) 'C_DATE': text(list['report_date']),
    };
    var report = parseJsonToReport(listData, detail);
    final entryValue =
        text(list['entry_value']) ?? entryValueFromDetail(listData, detail);
    final category = categoryFromDetail(report, entryValue);
    final rating = item.supplement['rating'];
    final survey = text(item.supplement['survey_state']);
    final cause = text(item.supplement['rating_cause']);
    report = report.copyWith(
      name: text(list['title']),
      date: text(list['report_date']),
      result: text(list['status']),
      reportNumber: report.reportNumber.isEmpty ? item.reportNumber : null,
      rating: rating is int ? rating : null,
      ratingCause: cause,
      pollStatus: survey,
      entryValue: entryValue,
      ssnpcCd: text(list['ssnpc_cd']) ?? report.ssnpcCd,
      ssnpcType: text(list['ssnpc_type']) ?? report.ssnpcType,
    );
    final photoCount = item.supplement['photo_count'];
    final first = text(item.supplement['photo_first_at']);
    final last = text(item.supplement['photo_last_at']);
    final photo = photoCount is int || first != null || last != null
        ? PhotoCapture(
            first: first,
            last: last,
            count: photoCount is int ? photoCount : 0,
          )
        : null;
    return _ParsedRestoreReport(
      report: report,
      category: category,
      entryValue: entryValue,
      rawContent: normalizeRawPayloadText(rawContentOf(detail)),
      rawDetail: RawDetailUpsert(
        zlib: compressRawDetail(utf8.encode(item.raw.body)),
        sha256: item.raw.sha256,
        size: item.raw.size,
        fetchedAt: item.raw.fetchedAt,
        source: item.raw.source,
      ),
      photo: photo,
      ssnpcCd: text(list['ssnpc_cd']) ?? report.ssnpcCd,
      ssnpcType: text(list['ssnpc_type']) ?? report.ssnpcType,
    );
  }

  /// 경로 2: 스테이징 행을 개인 DB 행으로 되살린다(스테이징은 이미 같은 규칙으로
  /// 저장됐으므로 열 값을 그대로 옮긴다 — 원문 재파싱 없이 값 보존).
  (Report, String, String, String, PhotoCapture?) _reportFromStagingRow(
    Map<String, Object?> row,
  ) {
    String s(String key) => row[key]?.toString() ?? '';
    int? rating(Object? v) => v is int ? v : int.tryParse('$v');
    final report = Report(
      id: row['ID']! as String,
      reportNumber: s('신고번호'),
      name: s('신고명'),
      date: s('신고일'),
      responseDate: s('답변일'),
      agency: s('처리기관'),
      agencyCode: row['처리기관코드']?.toString(),
      manager: s('담당자'),
      status: s('처리상태'),
      result: s('상태'),
      fineInfo: s('범칙금_과태료'),
      penaltyPoints: s('벌점'),
      carNumber: s('차량번호'),
      ssnpcCd: row['ssnpc_cd']?.toString(),
      ssnpcType: row['ssnpc_type']?.toString(),
      entryValue: s('entry_value'),
      photoFirstCapture: row['사진_첫촬영']?.toString(),
      photoLastCapture: row['사진_끝촬영']?.toString(),
      law: s('위반법규'),
      location: s('위반장소'),
      latitude: (row['위도'] as num?)?.toDouble(),
      longitude: (row['경도'] as num?)?.toDouble(),
      occurrenceDate: s('발생일자'),
      occurrenceTime: s('발생시각'),
      reportContent: s('신고내용'),
      processContent: s('처리내용'),
      attachedPhotos: s('첨부사진'),
      attachedFiles: s('첨부파일'),
      supplementPhotos: s('보완_첨부사진'),
      supplementFiles: s('보완_첨부파일'),
      mapImage: s('지도'),
      pollStatus: s('만족도조사여부'),
      processingFinish: s('종결여부'),
      rating: rating(row['별점']),
      ratingCause: s('별점사유'),
      category: s('category'),
      supplementCount: int.tryParse('${row['보완횟수'] ?? 0}') ?? 0,
      supplementOpen: row['보완_미응답'] == 'Y',
      supplementRequester: s('보완_요청자'),
      supplementRequestedAt: s('보완_요청일시'),
      supplementCompletedAt: s('보완_완료일시'),
      supplementRequest: s('보완_요청_내용'),
      supplementOpinion: s('보완_신고자_의견'),
    );
    final count = int.tryParse('${row['사진_촬영수'] ?? ''}') ?? 0;
    final photo = count > 0 ||
            (row['사진_첫촬영']?.toString().isNotEmpty ?? false) ||
            (row['사진_끝촬영']?.toString().isNotEmpty ?? false)
        ? PhotoCapture(
            first: row['사진_첫촬영']?.toString(),
            last: row['사진_끝촬영']?.toString(),
            count: count,
          )
        : null;
    final raw = s('raw_content');
    return (report, s('category'), s('entry_value'), raw, photo);
  }
}

class _RestoreFingerprint {
  const _RestoreFingerprint({
    required this.reports,
    required this.overrides,
    required this.decisions,
    required this.digest,
  });

  final int reports;
  final int overrides;
  final int decisions;
  final String digest;
}

class _ParsedRestoreReport {
  const _ParsedRestoreReport({
    required this.report,
    required this.category,
    required this.entryValue,
    required this.rawContent,
    required this.rawDetail,
    required this.photo,
    required this.ssnpcCd,
    required this.ssnpcType,
  });

  final Report report;
  final String category;
  final String entryValue;
  final String rawContent;
  final RawDetailUpsert rawDetail;
  final PhotoCapture? photo;
  final String? ssnpcCd;
  final String? ssnpcType;
}
