import 'package:safetyreport/community/manifest_result.dart';
// Standalone 신고 내역 다시 불러오기 — 백그라운드 실행기(2026-10-11 사용자 결정).
// 실제 상태기계(CommunityRebuild)·community.db 위에서 안내 확인 기록, 재시작 뒤 같은 run 이어서,
// 동기화·DB 파일 작업 직렬화, 알림(진행·완료·누락·중단)을 확인한다. 수집 엔진·백업만 가짜다.
import 'dart:async';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/capture_judge.dart';
import '../support/rebuild_personal_commit.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';

class _Engine extends RebuildEngine {
  _Engine({this.gaps = const []});
  final List<String> gaps;
  late CommunityStore store;
  final List<String> runs = [];
  Completer<void>? hold;
  final entered = Completer<void>();

  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    if (!entered.isCompleted) entered.complete();
    await hold?.future;
    await (await LocalDbService.db).transaction(
      (tx) => PersonalRebuildState.updateJob(tx, runId, {'list_complete': 1}),
    );
    for (final id in gaps) {
      await seedPersonalRebuildItem(runId, id, 'failed_permanent');
    }
    return RebuildRunOutcome(
      listComplete: true,
      fetched: 0,
      permanentFailures: gaps,
      orphanCount: 0,
    );
  }

  @override
  void cancel() {}
}

class _LeaseResumeEngine extends _Engine {
  Map<String, Object?>? personalLease;
  Map<String, Object?>? rebuildLease;

  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    personalLease = await store.leaseRow('personal_sync');
    rebuildLease = await store.leaseRow('rebuild');
    return super.run(runId: runId);
  }
}

class _Sink extends RebuildNotificationSink {
  final progress_ = <String>[];
  final milestones = <String>[];

  @override
  Future<void> progress(
    String title,
    String message,
    int? current,
    int? total,
  ) async => progress_.add(message);

  @override
  Future<void> milestone(String title, String body) async =>
      milestones.add('$title|$body');
}

Future<void> _until(bool Function() done, {int tries = 400}) async {
  for (var i = 0; i < tries && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(done(), isTrue, reason: 'condition not reached');
}

Future<void> _waitForRunner(
  StandaloneRebuildRunner runner,
  bool Function() reached, {
  required String phase,
}) async {
  final done = Completer<void>();
  void observe() {
    if (!done.isCompleted && reached()) done.complete();
  }

  runner.addListener(observe);
  try {
    observe();
    await done.future.timeout(
      const Duration(seconds: 4),
      onTimeout: () => fail(
        '$phase: state=${runner.current?.state}, '
        'executing=${runner.isExecuting}, '
        'waitingForWorker=${runner.current?.waitingForWorker}, '
        'nextRetryAt=${runner.nextRetryAt}, '
        'retryStopped=${runner.retryStopped}, '
        'notice=${runner.current?.notice}',
      ),
    );
  } finally {
    runner.removeListener(observe);
  }
}

void _startWithVirtualRetry(StandaloneRebuildRunner runner, FakeAsync time) {
  runZoned(
    () => runner.runInBackground(confirmedBy: 'resume', userAction: false),
    zoneSpecification: ZoneSpecification(
      createTimer: (_, parent, zone, delay, callback) {
        // The runner publishes nextRetryAt immediately before creating the
        // retry timer. Keep SQLite work and other timers on the live event loop.
        if (runner.nextRetryAt == null || runner.waitingToRetry) {
          return parent.createTimer(zone, delay, callback);
        }
        return time.run((_) => Timer(delay, zone.bindCallback(callback)));
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rebuild_runner_test');
    SharedPreferences.setMockInitialValues({});
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(tmp.path);
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', 
      path: dbPath,
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    CommunityRebuildGuard.active = false;
    SyncEngine.openCommunityStoreForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityRebuild make(_Engine engine, {String namespace = 'ns-1'}) {
    engine.store = store;
    final rebuild = CommunityRebuild(
      personalCheck: () async => RebuildPersonalAccess.ready,
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => namespace,
      gateFresh: () async => true,
      engine: engine,
      backup: (_) async =>
          const RebuildBackupResult(ok: true, ref: 'b', check: 'ok'),
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      pollInterval: const Duration(milliseconds: 50),
    );
    addTearDown(rebuild.dispose);
    return rebuild;
  }

  StandaloneRebuildRunner runner(_Sink sink, {DateTime Function()? now}) {
    final r = StandaloneRebuildRunner(
      sink: sink,
      retryDelay: const Duration(milliseconds: 50),
      now: now,
    );
    addTearDown(r.dispose);
    return r;
  }

  Future<void> interrupted({String state = 'running', String? error}) async {
    await seedPersonalRebuildJob(
      state: state,
      extra: {'last_error': error, 'backup_ref': 'b', 'backup_check': 'ok'},
    );
  }

  test('the guide is acknowledged once per scope key', () async {
    final first = make(_Engine());
    expect(await first.guideAcknowledged(), isFalse);
    await first.acknowledgeGuide();
    expect(await make(_Engine()).guideAcknowledged(), isTrue);
    // 다른 공식 계정(범위 키)은 다시 안내한다.
    expect(
      await make(_Engine(), namespace: 'ns-2').guideAcknowledged(),
      isFalse,
    );
  });

  test(
    'first launch resumes legacy manifest_unavailable without a new confirmation',
    () async {
      await interrupted(
        state: RebuildStates.prerequisitesRequired,
        error: 'manifest_unavailable',
      );
      final engine = _Engine();
      final rebuild = make(engine);
      await rebuild.refresh();
      expect(await rebuild.guideAcknowledged(), isTrue);
      final r = runner(_Sink())..adopt(rebuild);
      expect(r.resumeIfDue(), isTrue);
      while (rebuild.isExecuting) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rebuild.job?['run_id'], 'old-run');
      expect(rebuild.state, RebuildStates.completed);
    },
  );

  test('an existing job counts as an acknowledged guide', () async {
    await interrupted();
    expect(await make(_Engine()).guideAcknowledged(), isTrue);
  });

  test(
    'restart: an interrupted run resumes the same run in the background and completes',
    () async {
      await interrupted();
      final engine = _Engine();
      final sink = _Sink();
      final r = runner(sink);
      var refreshed = 0;
      r.onRunFinished = () async => refreshed++;
      final rebuild = make(engine);
      r.adopt(rebuild);
      await rebuild.refresh(); // 죽은 프로세스의 running → paused(interrupted)
      expect(rebuild.state, RebuildStates.paused);
      expect(StandaloneRebuildRunner.shouldAutoResume(rebuild), isTrue);
      expect(r.resumeIfDue(), isTrue);
      await _until(() => rebuild.state == RebuildStates.completed);
      await _until(() => !rebuild.isExecuting);
      expect(engine.runs, ['old-run']);
      await _until(() => sink.milestones.isNotEmpty);
      expect(sink.milestones.single, startsWith('신고 내역 다시 불러오기 완료|'));
      expect(refreshed, greaterThan(0));
      expect(r.syncBlockReason(), isNull);
      expect(r.visible, isTrue);
      r.dismissCompletion();
      expect(r.visible, isFalse);
    },
  );

  test('a user pause is not resumed automatically', () async {
    await interrupted(state: 'paused', error: 'user_paused');
    final rebuild = make(_Engine());
    final r = runner(_Sink())..adopt(rebuild);
    await rebuild.refresh();
    expect(StandaloneRebuildRunner.shouldAutoResume(rebuild), isFalse);
    expect(r.resumeIfDue(), isFalse);
    expect(rebuild.isExecuting, isFalse);
    expect(r.syncBlockReason(), contains('먼저 마쳐야'));
  });

  test(
    'sync, manual sync admission and DB file operations wait behind a running rebuild',
    () async {
      final engine = _Engine()..hold = Completer<void>();
      final r = runner(_Sink());
      final rebuild = make(engine);
      r.adopt(rebuild);
      r.runInBackground();
      await engine.entered.future;
      expect(rebuild.isExecuting, isTrue);
      // 일반 동기화(수동·자동·개별 처리)는 같은 작업 소유권을 얻지 못한다.
      SyncEngine.openCommunityStoreForTest = () async => store;
      final sync = await SyncEngine.start(sharing: personalOnlyInTest);
      expect(sync.busy, isTrue);
      expect(
        await SyncOperationAdmission.run(
          () async => true,
          false,
          openStore: () async => store,
        ),
        isFalse,
      );
      // DB 백업·복원·서버 DB 가져오기는 무엇이든 바꾸기 전에 거절된다(무결성 §3-1).
      expect(LocalDbService.hasBackgroundWork, isTrue);
      await expectLater(
        LocalDbService.exportBackup('${tmp.path}/x.db'),
        throwsA(isA<DbBusyException>()),
      );
      await expectLater(
        // Busy 거절이 티켓 검사보다 먼저라 원시 호출로 충분하다
        // (이 파일은 바인딩 없이 돌아가므로 prefs를 건드리지 않는다).
        // required이므로 명시적 null을 넘긴다 — busy가 먼저 거절한다.
        LocalDbService.replaceFromBackup('${tmp.path}/x.db', ticket: null, scopeRoot: '${tmp.path}/scope'),
        throwsA(isA<DbBusyException>()),
      );
      expect(r.syncBlockReason(), contains('불러오는 중'));
      expect(r.fileOperationBlockReason('DB 복원을'), contains('DB 복원을'));
      engine.hold!.complete();
      await _until(() => !rebuild.isExecuting);
      expect(rebuild.state, RebuildStates.completed);
      expect(LocalDbService.hasBackgroundWork, isFalse);
      expect(r.fileOperationBlockReason('DB 복원을'), isNull);
    },
  );

  test(
    'permanent gaps wait for consent, then finish with gaps; notifications follow',
    () async {
      final engine = _Engine(gaps: ['gap-1', 'gap-2']);
      final sink = _Sink();
      final r = runner(sink);
      final rebuild = make(engine);
      r.adopt(rebuild);
      r.runInBackground();
      await _until(
        () => !rebuild.isExecuting && rebuild.state == RebuildStates.validating,
      );
      final p = RebuildProgress.of(rebuild);
      expect(p.needsGapConsent, isTrue);
      expect(StandaloneRebuildRunner.shouldAutoResume(rebuild), isFalse);
      await _until(() => sink.milestones.isNotEmpty);
      expect(sink.milestones.last, contains('확인 필요'));
      expect(sink.progress_, isNotEmpty);
      r.acceptGapsInBackground();
      await _until(
        () =>
            !rebuild.isExecuting &&
            rebuild.state == RebuildStates.completedWithGaps,
      );
      await _until(() => sink.milestones.length == 2);
      expect(sink.milestones.last, contains('일부 못 가져옴'));
      expect(RebuildProgress.of(rebuild).headline, contains('2건'));
    },
  );

  for (final alreadyExpired in [false, true]) {
    test(
      alreadyExpired
          ? 'dead-process lease already expired: resumes on the first attempt'
          : 'dead-process lease still valid: waits and automatically resumes',
      () async {
        await interrupted();
        final time = FakeAsync();
        final epoch = DateTime.utc(2099);
        final expiredAt = DateTime.utc(2000);
        final expiry = alreadyExpired
            ? expiredAt
            : epoch.add(const Duration(minutes: 5));
        const deadOwner = 'dead-process';
        await store.db.insert('leases', {
          'name': 'personal_sync',
          'owner': deadOwner,
          'until': isoUtc(expiry),
        });

        final engine = _LeaseResumeEngine();
        final r = runner(_Sink(), now: time.getClock(epoch).now);
        final rebuild = make(engine);
        var waitedForWorker = false;
        r.addListener(() {
          if (rebuild.waitingForWorker) waitedForWorker = true;
        });
        r.adopt(rebuild);
        _startWithVirtualRetry(r, time);

        if (!alreadyExpired) {
          await _waitForRunner(
            r,
            () => r.waitingToRetry || rebuild.state == RebuildStates.completed,
            phase: 'waiting for the worker retry to be scheduled',
          );
          expect(rebuild.waitingForWorker, isTrue, reason: 'worker admission');
          expect(rebuild.isExecuting, isFalse, reason: 'worker admission');
          expect(engine.runs, isEmpty, reason: 'worker admission');
          expect(RebuildProgress.of(rebuild).headline, contains('아직 끝나지'));
          final lease = await store.leaseRow('personal_sync');
          expect(lease, {'owner': deadOwner, 'until': isoUtc(expiry)});
          expect(await store.leaseRow('rebuild'), isNull);

          // Check both the advertised deadline and when the actual Timer fires.
          final leaseExpiry = DateTime.parse(lease!['until'] as String);
          const retryMargin = Duration(seconds: 5);
          final retryAt = leaseExpiry.add(retryMargin);
          expect(r.nextRetryAt, retryAt, reason: 'worker retry deadline');
          expect(time.nonPeriodicTimerCount, 1, reason: 'worker retry timer');
          time.elapse(leaseExpiry.difference(epoch));
          expect(r.waitingToRetry, isTrue, reason: 'at lease expiry');
          expect(engine.runs, isEmpty, reason: 'through lease expiry');
          expect(
            await store.db.update(
              'leases',
              {'until': isoUtc(expiredAt)},
              where: 'name=? AND owner=?',
              whereArgs: ['personal_sync', deadOwner],
            ),
            1,
            reason: 'expire only the dead worker lease',
          );
          const tick = Duration(milliseconds: 1);
          time.elapse(retryMargin - tick);
          expect(r.waitingToRetry, isTrue, reason: 'before the retry deadline');
          expect(
            rebuild.isExecuting,
            isFalse,
            reason: 'before the retry deadline',
          );
          expect(engine.runs, isEmpty, reason: 'before the retry deadline');
          time.elapse(tick);
          expect(r.waitingToRetry, isFalse, reason: 'at the retry deadline');
          await _waitForRunner(
            r,
            () =>
                rebuild.isExecuting || rebuild.state == RebuildStates.completed,
            phase: 'waiting for the timer to start the automatic retry',
          );
        }

        await _waitForRunner(
          r,
          () => rebuild.state == RebuildStates.completed,
          phase: 'waiting for old-run to complete',
        );
        await _waitForRunner(
          r,
          () => !rebuild.isExecuting,
          phase: 'waiting for old-run to stop executing',
        );
        expect(waitedForWorker, !alreadyExpired, reason: 'worker admission');
        expect(engine.runs, ['old-run']);
        expect(
          engine.personalLease?['owner'],
          allOf(isA<String>(), isNot(deadOwner)),
          reason: 'personal sync lease taken for the resumed run',
        );
        expect(engine.rebuildLease?['owner'], isA<String>());
        expect(await store.leaseRow('personal_sync'), isNull);
        expect(await store.leaseRow('rebuild'), isNull);
        expect(
          [
            for (final j in await personalRebuildJobRows())
              {'run_id': j['run_id'], 'state': j['state']},
          ],
          [
            {'run_id': 'old-run', 'state': RebuildStates.completed},
          ],
        );
        expect(r.nextRetryAt, isNull, reason: 'no retry after completion');
        expect(time.nonPeriodicTimerCount, 0, reason: 'no pending retry timer');
      },
    );
  }

  test(
    'worker deadline includes legacy rebuild and personal sync leases',
    () async {
      final rebuild = make(_Engine());
      expect(await rebuild.workerLeaseExpiresAt(), isNull);
      await store.acquireLease(
        'rebuild',
        'legacy',
        const Duration(minutes: 30),
      );
      await store.acquireLease(
        'personal_sync',
        'other',
        const Duration(minutes: 10),
      );
      final rows = await store.db.query(
        'leases',
        where: 'name=?',
        whereArgs: ['rebuild'],
      );
      expect(
        await rebuild.workerLeaseExpiresAt(),
        DateTime.parse(rows.single['until'] as String),
      );
    },
  );
}
