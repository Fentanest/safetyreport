// 이슈 152 영구 회귀 시험 — 다시 불러오기 상태는 개인 DB 에 있고 공유 DB 교체와 무관하다.
//
// Sol 재현 2건(`PLAN-B24-152-sol.md`): 완료 run 과 누락 수락 대기 run 이 있는 개인 DB 를 두고 공유 `community.db` 만
// 새로 만들면 예전에는 required=true·확인 기록 없음·run 소실이었다. 이 시험은 그 두 경우를 값으로 단언한다.
// 수리(개인 행 단위 저장)를 빼면, 곧 상태를 공유 표에 되돌리면 아래 「공유 DB 교체」 시험이 실패한다.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/rebuild_personal_commit.dart';

class _Engine extends RebuildEngine {
  _Engine({this.stageInto});
  final CommunityStore? stageInto;
  final runs = <String>[];
  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    final fetched = ['r-1', 'r-2'];
    for (final id in fetched) {
      await saveSyntheticRebuildCommit(null, runId, id);
    }
    await seedPersonalRebuildItem(runId, 'gap-1', 'failed_permanent');
    if (stageInto != null) {
      await stageInto!.db.insert('report_latest_staging', {
        'run_id': runId,
        'source_report_id': 'r-1',
        'event_id': 'event-1',
        'payload_sha256': 'x',
        'eligible': 1,
      });
    }
    await (await LocalDbService.db).transaction(
      (tx) => PersonalRebuildState.updateJob(tx, runId, {'list_complete': 1}),
    );
    return RebuildRunOutcome(
      listComplete: true,
      fetched: fetched.length,
      permanentFailures: const ['gap-1'],
      orphanCount: 0,
    );
  }

  @override
  void cancel() {}
}

class _ResumeEngine extends RebuildEngine {
  _ResumeEngine({required this.onFetch});
  final void Function(String id) onFetch;
  final runs = <String>[];
  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    final personal = await LocalDbService.db;
    for (final id in await PersonalRebuildState.itemIdsInStates(personal, runId, {'pending', 'failed_retryable'})) {
      onFetch(id);
      await saveSyntheticRebuildCommit(null, runId, id);
    }
    await personal.transaction(
      (tx) => PersonalRebuildState.updateJob(tx, runId, {'list_complete': 1}),
    );
    return RebuildRunOutcome(
      listComplete: true,
      fetched: (await PersonalRebuildState.itemCounts(personal, runId))['fetched'] ?? 0,
      permanentFailures: const [],
      orphanCount: 0,
    );
  }

  @override
  void cancel() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory dir;
  late CommunityStore store;
  var storeSeq = 0;
  const namespace = 'synthetic-account';

  Future<CommunityStore> openShared() async {
    final path = '${dir.path}/community-${storeSeq++}.db';
    return CommunityStore.open(
      scopeRoot: '$path.scope',
      path: path,
      factory: databaseFactoryFfi,
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('rebuild_personal_state_');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(dir.path);
    store = await openShared();
  });

  tearDown(() async {
    CommunityRebuildGuard.active = false;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  CommunityRebuild make(CommunityStore shared, RebuildEngine engine, {String ns = namespace, List<String>? wakes}) {
    final r = CommunityRebuild(
      onSharingPending: wakes?.add,
      store: shared,
      localDatasetId: shared.localDatasetId,
      sourceNamespace: () async => ns,
      gateFresh: () async => true,
      personalCheck: () async => RebuildPersonalAccess.ready,
      engine: engine,
      backup: (_) async =>
          const RebuildBackupResult(ok: true, ref: 'b', check: 'ok'),
      manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
      personalDbFacts: () async => (reports: 3, legacyReset: null),
    );
    addTearDown(r.dispose);
    return r;
  }

  Future<CommunityStore> replaceSharedDb() async {
    final oldDataset = await store.localDatasetId();
    await CommunityStore.closeForTest(store.path);
    store = await openShared();
    expect(await store.localDatasetId(), isNot(oldDataset));
    return store;
  }

  Future<List<Object?>> personalFingerprint() async {
    final db = await LocalDbService.db;
    return [
      for (final r in await db.query('reports', orderBy: 'ID')) jsonEncode(r),
      for (final r in await db.query(
        'report_detail_raw',
        columns: ['ID', 'raw_sha256', 'source'],
        orderBy: 'ID',
      ))
        jsonEncode(r),
    ];
  }

  test('T2a: a completed run and the confirmed guide survive a new shared DB', () async {
    final first = make(store, _Engine());
    expect(await first.guideAcknowledged(), isFalse);
    await first.acknowledgeGuide();
    expect(await first.start(confirmedBy: 'user'), isFalse); // 누락 1건 → 수락 대기
    expect(first.state, RebuildStates.validating);
    await first.acceptGaps();
    expect(first.state, RebuildStates.completedWithGaps);
    final runId = first.job!['run_id'] as String;
    final before = await personalFingerprint();

    final fresh = await replaceSharedDb();
    final engine = _Engine();
    final second = make(fresh, engine);
    expect(await second.required(), isFalse, reason: '완료 이력은 개인 파일에 있다');
    expect(await second.guideAcknowledged(), isTrue);
    await second.load();
    expect(second.job!['run_id'], runId);
    expect(second.state, RebuildStates.completedWithGaps);
    expect(engine.runs, isEmpty, reason: '전체 수집을 다시 시작하지 않는다');
    expect(await personalFingerprint(), before, reason: '개인 행과 원본 SHA 는 그대로다');
    expect(await personalRebuildJobRows(), hasLength(1));
  });

  test('T2b: an unfinished run waiting for gap consent survives a new shared DB', () async {
    final first = make(store, _Engine());
    await first.acknowledgeGuide();
    expect(await first.start(confirmedBy: 'user'), isFalse);
    expect(first.state, RebuildStates.validating);
    final runId = first.job!['run_id'] as String;
    final counts = first.counts();

    final fresh = await replaceSharedDb();
    final engine = _Engine();
    final second = make(fresh, engine);
    expect(await second.guideAcknowledged(), isTrue, reason: '안내를 다시 보이지 않는다');
    expect(await second.required(), isTrue, reason: '아직 끝나지 않았다');
    await second.load();
    expect(second.job!['run_id'], runId, reason: '같은 run 을 잇는다');
    expect(second.state, RebuildStates.validating);
    expect(second.counts()['fetched'], counts['fetched']);
    expect(second.counts()['failed_permanent'], 1);
    expect(engine.runs, isEmpty);
    await second.acceptGaps(); // 누락 제안 집합과 수락 집합이 같을 때만 완료
    expect(second.state, RebuildStates.completedWithGaps);
    expect(engine.runs, isEmpty, reason: '수락은 새로 받지 않고 검증만 한다');
  });

  test('a write without the exclusive lease is refused and leaves no personal row', () async {
    // 다른 일꾼(전경/headless)이 개인 배타권을 쥐고 있다.
    expect(
      await store.acquireLease('personal_sync', 'other-worker', const Duration(minutes: 5)),
      isTrue,
    );
    CommunityRebuild.exclusiveWait = const Duration(milliseconds: 200);
    addTearDown(() => CommunityRebuild.exclusiveWait = const Duration(seconds: 3));
    final r = make(store, _Engine());
    await expectLater(r.acknowledgeGuide(), throwsA(isA<RebuildJudgmentPending>()));
    expect(await r.guideAcknowledged(), isFalse, reason: '쓰지 못한 확인을 확인했다고 보지 않는다');
    final personal = await LocalDbService.db;
    final rows = await personal.query('sync_meta', where: 'key GLOB ?', whereArgs: ['rebuild_v2:*']);
    expect(rows, isEmpty);
    await store.releaseLease('personal_sync', 'other-worker');
    await r.acknowledgeGuide();
    expect(await r.guideAcknowledged(), isTrue, reason: '확인 직후 새 객체에서도 유지된다');
    expect(await make(store, _Engine()).guideAcknowledged(), isTrue);
  });

  test('state never goes back to the shared tables', () async {
    final r = make(store, _Engine());
    await r.acknowledgeGuide();
    await r.start(confirmedBy: 'user');
    await r.acceptGaps();
    expect(await store.db.query('rebuild_jobs'), isEmpty);
    expect(await store.db.query('rebuild_items'), isEmpty);
    final meta = await store.db.query('meta', columns: ['key']);
    for (final row in meta) {
      final key = row['key']! as String;
      expect(key.startsWith('rebuild_guide_ack:'), isFalse);
      expect(key.startsWith('rebuild_personal_commit_v1:'), isFalse);
      expect(key.startsWith('rebuild_offered_gaps:'), isFalse);
    }
  });

  test('a tampered proof or a changed gap set rejects completion', () async {
    final r = make(store, _Engine());
    await r.acknowledgeGuide();
    await r.start(confirmedBy: 'user');
    final run = r.job!['run_id'] as String;
    final personal = await LocalDbService.db;
    // 증거 한 건을 바꾸면 완료를 거절한다.
    await personal.transaction(
      (tx) => PersonalRebuildState.updateItem(tx, run, 'r-1', (item) {
        final proof = Map<String, Object?>.from(item['proof']! as Map);
        proof['raw_sha256'] = '0' * 64;
        return {...item, 'proof': proof};
      }),
    );
    await r.acceptGaps();
    expect(r.state, RebuildStates.paused);
    expect(r.job!['last_error'], contains('rebuild_personal_commit_changed'));
    // 증거를 되돌린 뒤 누락 제안 집합을 바꾸면 거절한다.
    await personal.transaction((tx) async {
      final good = await readCommit(tx, 'r-1');
      final generation = await PersonalRebuildState.generation(tx);
      await PersonalRebuildState.updateItem(
        tx,
        run,
        'r-1',
        (item) => {
          ...item,
          'proof': {'run_id': run, 'generation': generation, ...good},
        },
      );
      await PersonalRebuildState.replaceOfferedGaps(tx, run, ['other']);
      await PersonalRebuildState.updateJob(tx, run, {
        'state': RebuildStates.validating,
      });
    });
    await r.acceptGaps();
    expect(r.state, RebuildStates.paused);
    expect(r.job!['last_error'], contains('rebuild_gaps_changed'));
  });

  test('the storage contract and rebuild contract list every personal key', () {
    final contract = File('contracts/storage-contract.json').readAsStringSync();
    final rebuild = File('contracts/community-ingest/rebuild.md').readAsStringSync();
    for (final key in [
      PersonalRebuildState.generationKey,
      PersonalRebuildState.activePrefix,
      PersonalRebuildState.ackPrefix,
      PersonalRebuildState.jobPrefix,
      PersonalRebuildState.itemPrefix,
      PersonalRebuildState.offeredPrefix,
      PersonalRebuildState.exemptPrefix,
      PersonalRebuildState.publishPrefix,
      PersonalRebuildState.adoptedPrefix,
    ]) {
      expect(contract, contains('`$key'), reason: 'storage-contract.json 에 $key');
    }
    expect(rebuild, contains('rebuild_v2'));
    expect(rebuild, contains('공유 lease tx → 개인 tx'));
  });

  Future<String?> publishState(String run) async {
    final rows = await (await LocalDbService.db).query('sync_meta', where: 'key=?', whereArgs: [PersonalRebuildState.publishKey(run)]);
    return rows.isEmpty ? null : (jsonDecode(rows.single['value']! as String) as Map)['state'] as String;
  }

  group('cuts around the original backup and the list', () {
    String backupsDir() => '${dir.path}/backups';
    CommunityRebuild withRealBackup(_Engine engine, {List<String>? calls}) {
      final r = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => namespace,
        gateFresh: () async => true,
        personalCheck: () async => RebuildPersonalAccess.ready,
        engine: engine,
        manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
        personalDbPath: LocalDbService.getDbPath,
        personalDbFacts: () async => (reports: 3, legacyReset: null),
      );
      addTearDown(r.dispose);
      return r;
    }

    test('cut before the backup file exists: reopening takes the first backup and keeps the same run', () async {
      var calls = 0;
      final failing = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => namespace,
        gateFresh: () async => true,
        personalCheck: () async => RebuildPersonalAccess.ready,
        engine: _Engine(),
        manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
        backup: (_) async {
          calls++;
          throw const FileSystemException('cut before the file was written');
        },
        personalDbFacts: () async => (reports: 3, legacyReset: null),
      );
      addTearDown(failing.dispose);
      await failing.acknowledgeGuide();
      expect(await failing.start(confirmedBy: 'user'), isFalse);
      final run = failing.job!['run_id'] as String;
      expect(failing.job!['backup_ref'], isNull, reason: '파일이 없으니 백업 기록도 없다');
      expect(failing.job!['last_error'], startsWith('backup_failure:'));
      // 다시 열기: 같은 run 으로 첫 백업부터 이어 간다.
      final engine = _Engine();
      final reopened = make(store, engine);
      await reopened.load();
      expect(reopened.job!['run_id'], run);
      expect(await reopened.start(confirmedBy: 'resume'), isFalse); // 누락 1건 → 수락 대기
      expect(calls, 1);
      expect(engine.runs, [run]);
      expect(reopened.job!['backup_ref'], 'b');
    });

    test('cut after the file was written but before its digest was recorded: the written backup is kept and its digest recorded', () async {
      await seedPersonalRebuildJob(
        runId: 'cut-run',
        namespace: namespace,
        state: RebuildStates.preparingBackup,
        phase: 'backup',
      );
      await Directory(backupsDir()).create(recursive: true);
      // _doBackup 은 이 이름으로 백업한다(개인 DB 와 같은 폴더의 backups/).
      final personalPath = await LocalDbService.getDbPath();
      final dest = '${File(personalPath).parent.path}/backups/pre-rebuild-cut-run.db';
      await Directory(File(dest).parent.path).create(recursive: true);
      final snapshot = await openDatabase(dest);
      await snapshot.execute('CREATE TABLE marker(v)');
      await snapshot.insert('marker', {'v': 'written-before-the-cut'});
      await snapshot.close();
      final bytes = await File(dest).readAsBytes();
      final engine = _Engine();
      final r = withRealBackup(engine);
      await r.acknowledgeGuide();
      await r.load();
      expect(r.job!['run_id'], 'cut-run');
      expect(r.job!['backup_ref'], isNull);
      await r.start(confirmedBy: 'resume');
      expect(await File(dest).readAsBytes(), bytes, reason: '이미 쓴 백업을 덮어쓰지 않는다');
      expect(r.job!['backup_ref'], dest);
      expect(
        r.job!['backup_sha256'],
        (await sha256.bind(File(dest).openRead()).first).toString(),
        reason: 'digest 를 이제 기록한다',
      );
      expect(engine.runs, ['cut-run']);
    });

    test('cut in the middle of the list: the same run resumes, fetched items keep their proof and are not fetched again', () async {
      await seedPersonalRebuildJob(
        runId: 'cut-list',
        namespace: namespace,
        state: RebuildStates.running,
        phase: 'collect',
        extra: {'backup_ref': 'b', 'backup_check': 'ok', 'list_complete': 0},
      );
      await saveSyntheticRebuildCommit(null, 'cut-list', 'a-fetched');
      await seedPersonalRebuildItem('cut-list', 'b-pending', 'pending');
      final proofBefore = (await PersonalRebuildState.readItem(await LocalDbService.db, 'cut-list', 'a-fetched'))!['proof'];
      final r = make(store, _Engine());
      await r.refresh(); // 프로세스가 죽은 뒤: 살아 있는 일꾼이 없으니 중단으로 표시한다
      expect(r.state, RebuildStates.paused);
      expect(r.job!['last_error'], 'interrupted');
      expect(r.counts()['fetched'], 1);
      expect(r.counts()['pending'], 1);
      final fetchedAgain = <String>[];
      final resumeEngine = _ResumeEngine(onFetch: fetchedAgain.add);
      final r2 = make(store, resumeEngine);
      await r2.start(confirmedBy: 'resume');
      expect(resumeEngine.runs, ['cut-list']);
      expect(fetchedAgain, ['b-pending'], reason: '받은 항목은 다시 받지 않고 남은 것만 받는다');
      expect(
        (await PersonalRebuildState.readItem(await LocalDbService.db, 'cut-list', 'a-fetched'))!['proof'],
        proofBefore,
      );
      expect(r2.state, RebuildStates.completed);
    });

    test('refresh does not write while another worker holds the personal lease', () async {
      await seedPersonalRebuildJob(runId: 'busy-run', namespace: namespace, state: RebuildStates.running);
      expect(await store.acquireLease('personal_sync', 'other', const Duration(minutes: 5)), isTrue);
      final r = make(store, _Engine());
      await r.refresh();
      expect(r.waitingForWorker, isTrue);
      expect(r.state, RebuildStates.running, reason: '살아 있는 일꾼이 있으면 중단으로 바꾸지 않는다');
      await store.releaseLease('personal_sync', 'other');
      await r.refresh();
      expect(r.state, RebuildStates.paused);
    });
  });

  group('original grant publication handoff', () {
    test('staged rows: the personal run completes, the shared marker is written once and the pump is woken', () async {
      final wakes = <String>[];
      final r = make(store, _Engine(stageInto: store), wakes: wakes);
      await r.acknowledgeGuide();
      await r.start(confirmedBy: 'user');
      await r.acceptGaps();
      expect(r.state, RebuildStates.completedWithGaps);
      final run = r.job!['run_id'] as String;
      expect(await publishState(run), 'handed');
      final marker = jsonDecode((await store.meta('rebuild_shared_pending_v1:$run'))!) as Map;
      expect(marker['origin'], 'personal_v2');
      expect(wakes, [run]);
      await r.load(); // 두 번째 판독은 중복 인계·wake 가 없다
      expect(wakes, [run]);
    });

    test('a cut before the shared marker keeps the completion and the next start hands it over once', () async {
      await store.db.execute(
        "CREATE TRIGGER cut_pub BEFORE INSERT ON meta WHEN NEW.key GLOB 'rebuild_shared_pending_v1:*' BEGIN SELECT RAISE(ABORT,'cut'); END",
      );
      final wakes = <String>[];
      final r = make(store, _Engine(stageInto: store), wakes: wakes);
      await r.acknowledgeGuide();
      await r.start(confirmedBy: 'user');
      await r.acceptGaps();
      expect(r.state, RebuildStates.completedWithGaps, reason: '공유 실패가 개인 완료를 되돌리지 않는다');
      final run = r.job!['run_id'] as String;
      expect(await publishState(run), 'pending');
      expect(wakes, isEmpty);
      await store.db.execute('DROP TRIGGER cut_pub');
      final next = make(store, _Engine(), wakes: wakes);
      await next.load(); // 다음 기동
      expect(await publishState(run), 'handed');
      expect(wakes, [run]);
      await make(store, _Engine(), wakes: wakes).load();
      expect(wakes, [run], reason: '중복 인계 0');
    });

    test('no staged rows (replaced shared DB): nothing to publish and no marker', () async {
      final wakes = <String>[];
      final r = make(store, _Engine(), wakes: wakes);
      await r.acknowledgeGuide();
      await r.start(confirmedBy: 'user');
      await r.acceptGaps();
      expect(r.state, RebuildStates.completedWithGaps);
      expect(await store.meta('rebuild_shared_pending_v1:${r.job!['run_id']}'), isNull);
      expect(wakes, isEmpty);
    });
  });

  group('PersonalRebuildState', () {
    Future<Database> personal() => LocalDbService.db;

    test('keys keep ids with separators distinct', () {
      expect(
        PersonalRebuildState.itemKey('run:1', 'a|b'),
        isNot(PersonalRebuildState.itemKey('run', '1:a|b')),
      );
      expect(
        PersonalRebuildState.scopeKey('v', 'g|x', 'n'),
        isNot(PersonalRebuildState.scopeKey('v', 'g', 'x|n')),
      );
    });

    test('ids with odd characters round trip through paging', () async {
      final p = await personal();
      const ids = ['a:b', 'c|d', 'e%f', '한글', 'x y'];
      await p.transaction((tx) => PersonalRebuildState.registerItems(tx, 'r', ids));
      final seen = <String>[];
      var after = '';
      while (true) {
        final page = await PersonalRebuildState.itemIdsInStates(p, 'r', {'pending'}, after: after, limit: 2);
        if (page.isEmpty) break;
        seen.addAll(page);
        after = page.last;
      }
      expect(seen.toSet(), ids.toSet());
      expect(seen, hasLength(ids.length));
    });

    test('one active run per scope; a second insert is refused', () async {
      final p = await personal();
      await p.transaction((tx) async {
        final g = await PersonalRebuildState.ensureGeneration(tx);
        final scope = PersonalRebuildState.scopeKey('v', g, 'n');
        await PersonalRebuildState.insertJob(tx, scope, {'run_id': 'a', 'state': 'running'});
        await expectLater(
          PersonalRebuildState.insertJob(tx, scope, {'run_id': 'b', 'state': 'running'}),
          throwsStateError,
        );
        await PersonalRebuildState.updateJob(tx, 'a', {'state': 'abandoned'});
        await PersonalRebuildState.insertJob(tx, scope, {'run_id': 'b', 'state': 'running'});
      });
    });

    test('an item must be registered before a result is recorded', () async {
      final p = await personal();
      await expectLater(
        p.transaction((tx) => PersonalRebuildState.updateItem(tx, 'r', 'nope', (i) => i)),
        throwsStateError,
      );
    });

    // 요구: 한 항목 갱신은 5000행 전체 재작성이 아니라 행 단위다. 벽시계 시간은 병렬 시험·Gradle 과
    // 같은 디스크를 쓰면 흔들리므로, 일반 레인에서는 바뀐 행 수·WAL 증가량·쿼리 플랜을 값으로 단언한다.
    test('5000 items: register, one-row update and counts stay row-local', () async {
      final p = await personal();
      final ids = [for (var i = 0; i < 5000; i++) 'S-${i.toString().padLeft(6, '0')}'];
      await p.transaction((tx) => PersonalRebuildState.registerItems(tx, 'big', ids));

      final dbPath = await LocalDbService.getDbPath();
      final wal = File('$dbPath-wal');
      final dbFile = File(dbPath);
      Future<int> totalChanges() async =>
          (await p.rawQuery('SELECT total_changes() AS n')).single['n']! as int;
      Future<int> readRevision() async =>
          (await p.rawQuery('SELECT value AS n FROM temp.sr_read_revision')).single['n']! as int;

      final changesBefore = await totalChanges();
      final revisionBefore = await readRevision();
      final walBefore = wal.existsSync() ? wal.lengthSync() : 0;
      final dbBefore = dbFile.lengthSync();

      await p.transaction(
        (tx) => PersonalRebuildState.updateItem(tx, 'big', ids[2500], (i) => {...i, 'state': 'fetched'}),
      );

      final changesAfter = await totalChanges();
      final revisionAfter = await readRevision();
      final walGrowth = (wal.existsSync() ? wal.lengthSync() : 0) - walBefore;
      final dbGrowth = dbFile.lengthSync() - dbBefore;
      final counts = await PersonalRebuildState.itemCounts(p, 'big');
      final page = await PersonalRebuildState.itemIdsInStates(p, 'big', {'fetched'});

      // sync_meta 1행 갱신 + TEMP revision 트리거 1행. 전체 5000행을 다시 쓰면 ~10000 이 된다.
      expect(changesAfter - changesBefore, inInclusiveRange(1, 2),
          reason: '한 항목 갱신은 sync_meta 한 행만 쓴다');
      expect(revisionAfter - revisionBefore, 1, reason: 'sync_meta 쓰기 한 번이면 revision 도 한 번 오른다');
      // 전체 재작성이면 WAL 에 약 845KB(200여 페이지)가 쌓인다. 한 행 갱신은 소수 페이지만 쓴다.
      expect(walGrowth, inInclusiveRange(1, 64 * 1024),
          reason: '한 항목 갱신은 소수 WAL 페이지만 쓴다');
      expect(dbGrowth, 0, reason: 'WAL 쓰기는 본 DB 파일을 늘리지 않는다(체크포인트 없음)');

      final plan = await p.rawQuery(
        'EXPLAIN QUERY PLAN SELECT value FROM sync_meta WHERE key=?',
        [PersonalRebuildState.itemKey('big', ids[2500])],
      );
      final detail = [for (final row in plan) '${row['detail']}'];
      expect(detail.any((d) => d.contains('SEARCH')), isTrue,
          reason: '단일 키 조회는 인덱스 검색이어야 한다: $detail');
      expect(detail.any((d) => d.contains('SCAN')), isFalse,
          reason: '단일 키 조회가 전체 스캔이면 안 된다: $detail');

      expect(counts, {'pending': 4999, 'fetched': 1});
      expect(page, [ids[2500]]);
    });

    // 벽시계 시간 예산은 flutter-test-perf(--concurrency=1)에서만 잰다. 원래 예산을 그대로 유지한다.
    test(
      '5000 items: one-row update and counts stay within wall-clock budget',
      () async {
        final p = await personal();
        final ids = [for (var i = 0; i < 5000; i++) 'S-${i.toString().padLeft(6, '0')}'];
        final sw = Stopwatch()..start();
        await p.transaction((tx) => PersonalRebuildState.registerItems(tx, 'big', ids));
        final register = sw.elapsedMilliseconds;
        sw.reset();
        await p.transaction((tx) => PersonalRebuildState.updateItem(tx, 'big', ids[2500], (i) => {...i, 'state': 'fetched'}));
        final update = sw.elapsedMilliseconds;
        sw.reset();
        final counts = await PersonalRebuildState.itemCounts(p, 'big');
        final count = sw.elapsedMilliseconds;
        sw.reset();
        final page = await PersonalRebuildState.itemIdsInStates(p, 'big', {'fetched'});
        final paged = sw.elapsedMilliseconds;
        // ignore: avoid_print
        print('rebuild_v2 5000 items: register ${register}ms, 1-row update ${update}ms, counts ${count}ms, page ${paged}ms');
        expect(counts, {'pending': 4999, 'fetched': 1});
        expect(page, [ids[2500]]);
        expect(update, lessThan(500), reason: '한 항목 갱신이 전체 재작성이 아니다');
        expect(count, lessThan(2000));
      },
      tags: ['perf'],
    );
  });
}

Future<Map<String, Object?>> readCommit(DatabaseExecutor tx, String id) =>
    readRebuildPersonalCommit(tx, id);
