// D539 Part 2A recapture tests.
//
// Each case asserts concrete stored values. Removing the recapture, the
// compact guards, the backoff/cap or the atomic `saved` state makes the
// matching case fail.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/capture/report_adapter.dart';
import 'package:safetyreport/community/capture/supplement_recapture.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart'
    show ShareUploadScope;
import 'package:safetyreport/community/v3/capture_retry_policy.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/sync_engine.dart';

import '../optlink_sharing_fake.dart';
import 'normal_source_fixture.dart';

class _Sharing extends FakeBackfillSharing {
  _Sharing(LocalCaptureOrigin origin)
    : super(active: true, mayQuery: true, origin: origin);
}

ShareUploadScope _uploadScope(NormalSourceFixture f) => f.scope;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late Directory retryDir;
  late _Sharing sharing;

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    retryDir = await Directory.systemTemp.createTemp('supplement-recapture-');
    SyncEngine.retryFileForTest = File(
      '${retryDir.path}/community_capture_retry.json',
    );
    SyncEngine.rebuildBlocks = () async => false;
    MaintenanceService.projectNamespaceForTest = f.scope.projectNamespace;
    sharing = _Sharing(
      originFor(
        grant: f.context['consent_grant_id'] as String,
        owner: NormalSourceFixture.owner,
        contributor: f.context['contributor_fingerprint'] as String,
        dataset: f.context['dataset_key'] as String,
        local: f.scope.localDatasetId,
      ),
    );
  });

  tearDown(() async {
    SyncEngine.retryFileForTest = null;
    SyncEngine.rebuildBlocks = null;
    MaintenanceService.projectNamespaceForTest = null;
    RawBackfillRuntimeBackend.fetchCaptureTimeForTest = null;
    RuntimeDiagnostics.sink = null;
    await f.close();
    if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
  });

  /// Captures a saved observation whose stored body carries a completed
  /// official status so a later offline reparse is still eligible.
  /// [cNow] 20(취하)·30(이송) 등으로 바꾸면 비완료 백업 관측을 만든다(D528).
  Future<Map<String, Object?>> observeEligible(int index, {int cNow = 10}) async {
    final sourceId = f.id(index);
    f.now = f.now.add(const Duration(seconds: 3));
    final prepared = prepareRawDetail({
      'result': {
        'C_NO': sourceId,
        'C_NOW': cNow,
        'answers': <Object?>[],
        'synthetic': 'body $index',
      },
    });
    final raw = <String, Object?>{
      'ID': sourceId,
      'raw_zlib': compressRawDetail(prepared.canonical),
      'raw_sha256': prepared.sha256,
      'raw_size': prepared.canonical.length,
      'fetched_at': f.now.toIso8601String(),
      'source': 'crawl',
    };
    final fields = (await f.personal.query(
      'reports',
      where: 'ID=?',
      whereArgs: [sourceId],
    )).single;
    final snapshot = await rawSnapshotIfReady(
      f.store,
      RawDetailUpsert(
        zlib: raw['raw_zlib'] as Uint8List,
        sha256: raw['raw_sha256'] as String,
        size: raw['raw_size'] as int,
        fetchedAt: raw['fetched_at'] as String,
        source: raw['source'] as String,
      ),
      fields,
    );
    expect(snapshot, isNotNull);
    final report = reportFromStoredSnapshot(sourceId, fields, snapshot!);
    final input = buildReportAdapterInput(
      report,
      (fields['entry_value'] ?? '').toString(),
      photoFirstCapture: fields['사진_첫촬영'] as String?,
      photoLastCapture: fields['사진_끝촬영'] as String?,
    );
    final result = await capture(
      input,
      sourceReportId: sourceId,
      trigger: 'realtime',
      store: f.store,
      scope: await UploadScope.read(
        projectNamespace: f.scope.projectNamespace,
        store: f.store,
      ),
      rawDetailSnapshot: snapshot,
      now: f.now,
    );
    expect(result.eventId, isNotNull);
    await f.personal.transaction((tx) async {
      await tx.insert(
        'report_detail_raw',
        raw,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await tx.insert('sync_meta', {
        'key': personalCaptureCommitKey(sourceId),
        'value': jsonEncode({
          'local_dataset_id': f.scope.localDatasetId,
          'event_id': result.eventId,
        }),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    await markPersonalSave(result.eventId, true, store: f.store);
    return (await f.store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: [result.eventId],
    )).single;
  }

  Future<Map<String, Object?>> compact(int index) async {
    final row = await observeEligible(index);
    final eventId = row['event_id'] as String;
    final compact = compactRawEvent(row['raw_event_json'] as String)!;
    await f.store.db.transaction((tx) async {
      await tx.delete('outbox', where: 'event_id=?', whereArgs: [eventId]);
      await tx.update(
        'source_journal',
        {
          'raw_event_json': compact,
          'ack_status': 'stored',
          'receipt_id': 'legacy-receipt-$index',
          'acked_at': f.now.toIso8601String(),
        },
        where: 'event_id=?',
        whereArgs: [eventId],
      );
    });
    return (await f.store.db.query(
      'source_journal',
      where: 'event_id=?',
      whereArgs: [eventId],
    )).single;
  }

  Future<void> seedRetry(
    String eventId, {
    String reason = 'raw_observation_mismatch',
    int? attempts,
    int? nextMs,
  }) => f.state.write('${f.bridge.retryPrefix}$eventId', {
    'source_id': 'seeded',
    'journal_event_id': eventId,
    'retries': 1,
    'reason': reason,
    'next_retry_ms': nextMs ?? f.now.millisecondsSinceEpoch,
    'recapture_attempts': ?attempts,
  });

  Future<int> resync({DateTime? now, bool blocked = false}) =>
      resyncRawObservationMismatches(
        store: f.store,
        scope: _uploadScope(f),
        context: f.context,
        isRebuildBlocked: () async => blocked,
        recordOutcome: f.bridge.recordRecaptureOutcome,
        now: now ?? f.now,
      );

  Future<void> linkAndSend() async {
    final drain = await f.collect();
    if (drain.inputs.isEmpty) return;
    await f.send(drain);
  }

  Future<NormalUploadBacklog> backlog() => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    context: f.context,
    owner: f.scope.ownerId,
  );

  Future<List<Map<String, Object?>>> journal(String sourceId) =>
      f.store.db.query(
        'source_journal',
        where: 'source_report_id=?',
        whereArgs: [sourceId],
        orderBy: 'source_revision DESC',
      );

  test('fold compact row with a photo count change recaptures once', () async {
    await f.seed(1);
    final original = await compact(1);
    final eventId = original['event_id'] as String;
    // The fold measurement: compact row, same raw bytes, only photo_count
    // changed (null to 0).
    await f.personal.update(
      'reports',
      {'사진_촬영수': 0},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    await f.store.db.update(
      'detail_status',
      {'c_now_label': 'sentinel-label'},
      where: 'source_report_id=?',
      whereArgs: [f.id(1)],
    );
    await seedRetry(eventId);
    final before = await f.state.entries(f.bridge.retryPrefix);

    expect(await resync(), 1);
    final after = await f.state.entries(f.bridge.retryPrefix);
    expect(after.keys, before.keys, reason: 'no v3_client_state write');

    final rows = await journal(f.id(1));
    expect(rows, hasLength(2));
    final latest = rows.first;
    expect(latest['capture_trigger'], supplementRecaptureTrigger);
    expect(latest['personal_save_state'], 'saved');
    expect(latest['payload_json'], original['payload_json']);
    final raw = jsonDecode(latest['raw_event_json'] as String) as Map;
    expect(raw['compact'], isNot(true));
    expect((raw['supplement'] as Map)['photo_count'], 0);
    expect(
      (await f.store.db.query(
        'detail_status',
        where: 'source_report_id=?',
        whereArgs: [f.id(1)],
      )).single['c_now_label'],
      'sentinel-label',
      reason: 'recapture never overwrites the detail status label',
    );

    // Second run is a no-op and never duplicates the event.
    expect(await resync(), 0);
    await linkAndSend();
    await linkAndSend();
    final sent = f.server.sent
        .expand((batch) => batch['events'] as List)
        .cast<Map>()
        .where((event) => event['source_report_id'] == f.id(1))
        .toList();
    expect(sent, hasLength(1));
    final result = await backlog();
    expect(result.completed, 1);
    expect(result.pending, 0);
    expect(result.cannotSend, 0);
  });

  // D528·D542(이슈 156): 비완료 신고의 보충 변경도 ineligible_current_status 로
  // 영구 보류하지 않고 새 revision 을 재캡처한다.
  test('비완료 신고의 보충 변경도 재캡처한다', () async {
    await f.seed(1);
    final original = await observeEligible(1, cNow: 20); // 취하
    expect(original['eligible'], 0);
    final eventId = original['event_id'] as String;
    await f.personal.update(
      'reports',
      {'사진_촬영수': 0},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    await seedRetry(eventId, reason: 'personal_snapshot_changed');

    expect(await resync(), 1);
    final rows = await journal(f.id(1));
    expect(rows, hasLength(2));
    expect(rows.first['capture_trigger'], supplementRecaptureTrigger);
    expect(rows.first['eligible'], 0);
    final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
    expect(
      retry['reason'],
      isNot('ineligible_current_status'),
      reason: '비완료를 영구 보류로 기록하면 안 된다',
    );
    final result = await backlog();
    expect(result.cannotSend, 0);
    expect(result.pending + result.completed, 1);
  });

  // 변경 없이 재시도된 비완료 행도 영구 사유로 굳지 않는다. (수리 전에는 eventId null +
  // !eligible 이라 ineligible_current_status 를 기록했다.)
  test('변경 없는 비완료 재시도는 ineligible_current_status 로 굳지 않는다', () async {
    await f.seed(1);
    final original = await observeEligible(1, cNow: 20);
    final eventId = original['event_id'] as String;
    await seedRetry(eventId, reason: 'personal_snapshot_changed');
    expect(await resync(), 0);
    expect(await journal(f.id(1)), hasLength(1));
    final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
    expect(retry['reason'], isNot('ineligible_current_status'));
    expect(retry['recapture_attempts'], 1);
  });

  // b47 실행 중 이미 영구 사유로 저장된 행은 분류가 recapturable 이어야 하고,
  // next_retry_ms 가 미래여도(recapture_attempts 0) 다음 due 가 즉시 잡힌다.
  test('기존 ineligible_current_status 행은 재캡처 대상으로 풀린다', () async {
    await f.seed(1);
    final original = await observeEligible(1, cNow: 20);
    final eventId = original['event_id'] as String;
    await seedRetry(
      eventId,
      reason: 'ineligible_current_status',
      nextMs: f.now.add(const Duration(days: 1)).millisecondsSinceEpoch,
    );
    expect(
      captureRetryClass('ineligible_current_status'),
      CaptureRetryClass.recapturable,
    );
    expect(captureRetryBlocksDue('ineligible_current_status'), isFalse);
    final due = await normalJournalNextDue(
      db: f.store.db,
      scope: _uploadScope(f),
      context: f.context,
      now: f.now,
    );
    expect(due, isNotNull);
    expect(due!.isAfter(f.now), isFalse);
    var result = await backlog();
    expect(result.cannotSend, 0);
    expect(result.pending, 1);

    await f.personal.update(
      'reports',
      {'사진_촬영수': 0},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    expect(await resync(), 1);
    final rows = await journal(f.id(1));
    expect(rows, hasLength(2));
    expect(rows.first['eligible'], 0);
    result = await backlog();
    expect(result.cannotSend, 0);
  });

  test('compact raw digest mismatch becomes a permanent reason', () async {
    await f.seed(1);
    final original = await compact(1);
    final eventId = original['event_id'] as String;
    await f.personal.update(
      'report_detail_raw',
      f.rawRow(f.id(1), 'different original'),
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    await seedRetry(eventId);

    expect(await resync(), 0);
    final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
    expect(retry['reason'], 'compact_raw_mismatch');
    expect(await journal(f.id(1)), hasLength(1));
    final result = await backlog();
    expect(result.completed, 0);
    expect(result.pending, 0);
    expect(result.cannotSend, 1);
    expect(
      await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      ),
      isNull,
      reason: 'a permanent reason is excluded from the wake-up',
    );
  });

  test(
    'compact row with unproven personal lineage is not recaptured',
    () async {
      await f.seed(1);
      final original = await compact(1);
      final eventId = original['event_id'] as String;
      await f.personal.update(
        'reports',
        {'사진_촬영수': 0},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await f.personal.update(
        'sync_meta',
        {
          'value': jsonEncode({
            'local_dataset_id': f.scope.localDatasetId,
            'event_id': '99999999-9999-4999-8999-999999999999',
          }),
        },
        where: 'key=?',
        whereArgs: [personalCaptureCommitKey(f.id(1))],
      );
      await seedRetry(eventId);

      expect(await resync(), 0);
      final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
      expect(retry['reason'], 'compact_personal_lineage_unproven');
      expect(await journal(f.id(1)), hasLength(1));
      final result = await backlog();
      expect(result.cannotSend, 1);
      expect(result.pending, 0);
    },
  );

  test(
    'photo count and capture times are sent as the new supplement',
    () async {
      await f.seed(1);
      final original = await compact(1);
      final eventId = original['event_id'] as String;
      await f.personal.update(
        'reports',
        {
          '사진_촬영수': 3,
          '사진_첫촬영': '2026-12-01 10:00:00',
          '사진_끝촬영': '2026-12-01 10:05:00',
        },
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await seedRetry(eventId);

      expect(await resync(), 1);
      await linkAndSend();
      final event = (f.server.sent.last['events'] as List).single as Map;
      final supplement = event['supplement'] as Map;
      expect(supplement['photo_count'], 3);
      expect(supplement['photo_first_at'], '2026-12-01 10:00:00');
      expect(supplement['photo_last_at'], '2026-12-01 10:05:00');
    },
  );

  test(
    'supplement recapture writes saved atomically without markPersonalSave',
    () async {
      await f.seed(1);
      await observeEligible(1);
      await f.personal.update(
        'reports',
        {'사진_촬영수': 0},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      final loaded = await loadStoredRawSnapshot(f.id(1));
      expect(loaded.state, RawSnapshotState.ready);
      final snapshot = loaded.snapshot!;
      final base = await LocalDbService.readReparseBase(f.id(1));
      final input = buildReportAdapterInput(
        reportFromStoredSnapshot(f.id(1), base!, snapshot),
        (base['entry_value'] ?? '').toString(),
        photoFirstCapture: base['사진_첫촬영'] as String?,
        photoLastCapture: base['사진_끝촬영'] as String?,
      );
      final result = await capture(
        input,
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        sourceReportId: f.id(1),
        trigger: supplementRecaptureTrigger,
        rawDetailSnapshot: snapshot,
        store: f.store,
        now: f.now,
        beforeWrite: (tx) => verifySupplementSnapshotBeforeWrite(
          journal: tx,
          scope: f.scope,
          sourceId: f.id(1),
          snapshot: snapshot,
          isCompact: false,
        ),
      );
      expect(result.eventId, isNotNull);
      final created = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [result.eventId],
      )).single;
      expect(created['personal_save_state'], 'saved');
      await f.collect();
      final drain = await f.collect();
      await f.send(drain);
      final resultBacklog = await backlog();
      expect(resultBacklog.completed, 1);
      expect(resultBacklog.pending, 0);
      expect(resultBacklog.cannotSend, 0);
    },
  );

  test('personal snapshot moved before commit is refused', () async {
    await f.seed(1);
    await observeEligible(1);
    await f.personal.update(
      'reports',
      {'사진_촬영수': 0},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    final snapshot = (await loadStoredRawSnapshot(f.id(1))).snapshot!;
    final base = await LocalDbService.readReparseBase(f.id(1));
    final input = buildReportAdapterInput(
      reportFromStoredSnapshot(f.id(1), base!, snapshot),
      (base['entry_value'] ?? '').toString(),
      photoFirstCapture: base['사진_첫촬영'] as String?,
      photoLastCapture: base['사진_끝촬영'] as String?,
    );
    // The foreground sync changes the personal supplement between the
    // snapshot load and the publishing transaction.
    await f.personal.update(
      'reports',
      {'사진_촬영수': 1},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    final before = await journal(f.id(1));
    await expectLater(
      capture(
        input,
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        sourceReportId: f.id(1),
        trigger: supplementRecaptureTrigger,
        rawDetailSnapshot: snapshot,
        store: f.store,
        now: f.now,
        beforeWrite: (tx) => verifySupplementSnapshotBeforeWrite(
          journal: tx,
          scope: f.scope,
          sourceId: f.id(1),
          snapshot: snapshot,
          isCompact: false,
        ),
      ),
      throwsA(isA<PersonalSnapshotMovedException>()),
    );
    expect(await journal(f.id(1)), before);
  });

  test('failing rows back off and do not starve later candidates', () async {
    await f.seed(25);
    for (var index = 1; index <= 25; index++) {
      if (index <= 20) {
        final row = await observeEligible(index);
        await f.personal.update(
          'report_detail_raw',
          f.rawRow(f.id(index), 'different original $index'),
          where: 'ID=?',
          whereArgs: [f.id(index)],
        );
        await seedRetry(row['event_id'] as String);
      } else {
        final row = await compact(index);
        await f.personal.update(
          'reports',
          {'사진_촬영수': 0},
          where: 'ID=?',
          whereArgs: [f.id(index)],
        );
        await seedRetry(row['event_id'] as String);
      }
    }

    expect(await resync(), 0, reason: 'case B rows only move to refetch');
    for (var index = 1; index <= 20; index++) {
      final rows = await journal(f.id(index));
      final retry = (await f.state.read(
        '${f.bridge.retryPrefix}${rows.single['event_id']}',
      ))!;
      expect(retry['reason'], 'raw_hash_changed_refetch');
      expect(retry['recapture_attempts'], 1);
      expect(
        retry['next_retry_ms'] as int,
        greaterThan(f.now.millisecondsSinceEpoch),
      );
    }

    expect(
      await resync(),
      5,
      reason: 'the five untried compact rows are still reachable',
    );
    for (var index = 21; index <= 25; index++) {
      expect(await journal(f.id(index)), hasLength(2));
    }
    await linkAndSend();
    final sentSources = f.server.sent
        .expand((batch) => batch['events'] as List)
        .cast<Map>()
        .map((event) => event['source_report_id'])
        .toSet();
    expect(sentSources, {
      for (var index = 21; index <= 25; index++) f.id(index),
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('recapture attempts stop at the cap and leave pending', () async {
    await f.seed(1);
    final original = await compact(1);
    final eventId = original['event_id'] as String;
    // A missing report row keeps the raw snapshot readable but the candidate
    // cannot build an adapter input: a repeatable transient failure.
    await f.personal.delete('reports', where: 'ID=?', whereArgs: [f.id(1)]);
    await seedRetry(eventId);

    for (var attempt = 1; attempt <= maxRecaptureAttempts; attempt++) {
      final at = f.now.add(Duration(minutes: 300 * attempt));
      expect(await resync(now: at), 0);
      final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
      expect(retry['recapture_attempts'], attempt);
    }
    final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
    expect(retry['reason'], 'recapture_failed_cap');
    final result = await backlog();
    expect(result.cannotSend, 1);
    expect(result.pending, 0);
    expect(
      await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now.add(const Duration(days: 2)),
      ),
      isNull,
    );
  });

  test(
    'blocked recapture records a diagnostic and keeps a non-zero due',
    () async {
      await f.seed(1);
      final original = await compact(1);
      final eventId = original['event_id'] as String;
      await f.personal.update(
        'reports',
        {'사진_촬영수': 0},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await seedRetry(
        eventId,
        nextMs: f.now.add(const Duration(days: 16)).millisecondsSinceEpoch,
      );
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;

      expect(await resync(blocked: true), 0);
      expect(
        lines.any((line) => line.contains('recapture_skipped_rebuild_blocked')),
        isTrue,
      );
      final retry = (await f.state.read('${f.bridge.retryPrefix}$eventId'))!;
      expect(retry['recapture_attempts'], isNull);

      final due = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
        recaptureBlocked: true,
      );
      expect(due, isNotNull);
      expect(due!.isAfter(f.now), isTrue);

      // An active rebuild job also blocks the due zero even without the flag.
      await f.store.db.insert('rebuild_jobs', {
        'run_id': 'synthetic-rebuild',
        'required_version': '2.7.18',
        'local_dataset_id': f.scope.localDatasetId,
        'source_account_namespace': 'synthetic',
        'state': 'running',
        'updated_at': f.now.toIso8601String(),
      });
      final jobDue = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(jobDue, isNotNull);
      expect(jobDue!.isAfter(f.now), isTrue);
    },
  );

  test(
    'untried recapture rows are due now instead of sixteen days later',
    () async {
      await f.seed(1);
      final original = await compact(1);
      final eventId = original['event_id'] as String;
      await f.personal.update(
        'reports',
        {'사진_촬영수': 0},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await seedRetry(
        eventId,
        nextMs: f.now.add(const Duration(days: 16)).millisecondsSinceEpoch,
      );
      final due = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(due, isNotNull);
      expect(due!.millisecondsSinceEpoch, f.now.millisecondsSinceEpoch);
    },
  );

  test('an unselected phone recaptures nothing', () async {
    await f.seed(1);
    await compact(1);
    await f.personal.update(
      'reports',
      {'사진_촬영수': 0},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    final before = await journal(f.id(1));
    final result = await recaptureSupplementForId(
      f.id(1),
      store: f.store,
      sharing: FakeBackfillSharing(active: false, mayQuery: false),
      isRebuildBlocked: () async => false,
      now: f.now,
    );
    expect(result, isNull);
    expect(await journal(f.id(1)), before);
  });

  test(
    'raw backfill photo fill issues one revision and then adopts it',
    () async {
      await f.seed(1);
      await f.personal.update(
        'reports',
        {
          '첨부사진': 'http://example.test/one.jpg',
          '신고일': DateTime.now().toIso8601String().substring(0, 10),
        },
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      await compact(1);
      RawBackfillRuntimeBackend.fetchCaptureTimeForTest = (_) async =>
          '2026-12-01 10:00:00';
      final backend = RawBackfillRuntimeBackend(
        f.store,
        () => true,
        slice: const Duration(minutes: 1),
        sharing: sharing,
        projectNamespaceOverride: f.scope.projectNamespace,
      );
      expect(await backend.scope(), isNotNull);
      // Exercise the setPhotoCapture path inside prepare itself.
      final prepared = await backend.prepare(f.id(1));
      expect(prepared['filled'], 1);
      final filled = await LocalDbService.readReparseBase(f.id(1));
      expect(filled!['사진_촬영수'], 1);
      expect(filled['사진_첫촬영'], '2026-12-01 10:00:00');

      final first = await backend.enqueue(f.id(1), 'test-run');
      expect(first, isNotNull);
      final rows = await journal(f.id(1));
      expect(rows, hasLength(2));
      expect(rows.first['capture_trigger'], 'raw_backfill:test-run');
      final raw = jsonDecode(rows.first['raw_event_json'] as String) as Map;
      expect((raw['supplement'] as Map)['photo_count'], 1);

      final again = await backend.enqueue(f.id(1), 'test-run');
      expect(again, first);
      expect(await journal(f.id(1)), hasLength(2));
    },
  );

  test(
    'maintenance photo fill issues the supplement and does not loop',
    () async {
      await f.seed(2);
      final today = DateTime.now().toIso8601String().substring(0, 10);
      await f.personal.update(
        'reports',
        {
          'category': 'parking',
          'entry_value': '불법주정차신고',
          '첨부사진': 'http://example.test/a.jpg',
          '신고일': today,
          '사진_촬영수': null,
        },
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      // The fold's 312-row shape: a readable photo set with no capture time.
      await f.personal.update(
        'reports',
        {
          'category': 'parking',
          'entry_value': '불법주정차신고',
          '첨부사진': 'http://example.test/b.jpg',
          '신고일': today,
          '사진_촬영수': null,
        },
        where: 'ID=?',
        whereArgs: [f.id(2)],
      );
      await compact(1);
      await compact(2);
      final before = (await journal(f.id(1))).length;
      final beforeTwo = (await journal(f.id(2))).length;
      final result = await MaintenanceService.backfillMissing(
        limit: 2,
        fetch: (url) async =>
            url.contains('a.jpg') ? '2026-12-01 10:00:00' : null,
        share: PhotoShareGate.of(sharing),
      );
      expect(result.personalFailed, 0);
      expect(result.filled, 2);

      final one = await journal(f.id(1));
      expect(one.length, before + 1);
      final oneRaw = jsonDecode(one.first['raw_event_json'] as String) as Map;
      final oneSupplement = oneRaw['supplement'] as Map;
      expect(oneSupplement['photo_count'], 1);
      expect(oneSupplement['photo_first_at'], '2026-12-01 10:00:00');

      final two = await journal(f.id(2));
      expect(two.length, beforeTwo + 1);
      final twoRaw = jsonDecode(two.first['raw_event_json'] as String) as Map;
      expect((twoRaw['supplement'] as Map)['photo_count'], 0);

      final again = await MaintenanceService.backfillMissing(
        limit: 2,
        fetch: (url) async =>
            url.contains('a.jpg') ? '2026-12-01 10:00:00' : null,
        share: PhotoShareGate.of(sharing),
      );
      expect(again.filled, 0);
      expect((await journal(f.id(1))).length, before + 1);
      expect((await journal(f.id(2))).length, beforeTwo + 1);
    },
  );

  test('title updates report only the rows whose values changed', () async {
    await f.seed(2);
    await f.personal.update(
      'reports',
      {'상태': '진행', '신고명': 'same', '만족도조사여부': '답변 대기'},
      where: 'ID IN (?,?)',
      whereArgs: [f.id(1), f.id(2)],
    );
    final none = await LocalDbService.updateTitlesFromListChanged([
      {'C_NO': f.id(1), 'C_NOW': 0, 'C_A_TITLE': 'same'},
    ]);
    expect(none, isEmpty);
    final changed = await LocalDbService.updateTitlesFromListChanged([
      {'C_NO': f.id(1), 'C_NOW': 0, 'C_A_TITLE': 'new title'},
      {'C_NO': f.id(2), 'C_NOW': 0},
    ]);
    expect(changed, [f.id(1)]);
    expect(
      (await f.personal.query(
        'reports',
        where: 'ID=?',
        whereArgs: [f.id(1)],
      )).single['신고명'],
      'new title',
    );
  });
}
