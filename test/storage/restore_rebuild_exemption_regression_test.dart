// 결함 B 회귀 시험: 최신 스키마 모바일 백업 복원은 서버 DB 가져오기와 같은
// 면제 표시(pc_import_current)를 기록해 불필요한 다시 불러오기 차단을 막는다.
// 단, 실제로 다시 불러오기가 필요한 옛 백업(원본 기준 미달)은 면제하지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/rebuild_personal_commit.dart';

Report _report(String id, String number) => Report(
  id: id,
  reportNumber: number,
  name: '신호위반',
  date: '2026-09-01',
  responseDate: '2026-09-10',
  agency: '기관',
  manager: '담당',
  status: '수용',
  result: '수용',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '12가3456',
  law: '',
  location: '서울 강서구 1',
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '본문',
  processContent: '처리',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  late Directory dir;
  late Directory files;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_restore_exempt_');
    files = Directory('${dir.path}/files')..createSync();
    await databaseFactory.setDatabasesPath(dir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    try {
      await CommunityStore.closeForTest(
        '${dir.path}/$communityStoreFileName',
      );
    } catch (_) {}
    final communityFile = File('${dir.path}/$communityStoreFileName');
    if (await communityFile.exists()) await communityFile.delete();
    for (final suffix in ['-wal', '-shm', '-journal']) {
      final side = File('${communityFile.path}$suffix');
      if (await side.exists()) await side.delete();
    }
    await stampOwner(await LocalDbService.db);
  });

  Future<String> makeCurrentBackup(String id) async {
    final envelope = <String, dynamic>{
      'result': {'C_NO': 7, 'C_NAME': '홍길동', 'C_A_CONTENTS': '합성 본문'},
      'resultCode': '0000',
    };
    final prepared = prepareRawDetail(envelope);
    await LocalDbService.upsertReport(
      _report(id, 'SPP-$id'),
      'traffic',
      '자동차·교통위반-신호위반',
      rawDetail: RawDetailUpsert(
        zlib: compressRawDetail(prepared.canonical),
        sha256: prepared.sha256,
        size: prepared.canonical.length,
        fetchedAt: '2026-10-17T12:00:00.000Z',
        source: 'crawl',
      ),
    );
    final path = '${files.path}/backup_current_$id.db';
    await LocalDbService.exportBackup(path);
    return path;
  }

  Future<CommunityRebuild> openUnlinkedRebuild(String scopeRoot) async {
    final store = await CommunityStore.open(scopeRoot: scopeRoot);
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(store.path);
      } catch (_) {}
    });
    return CommunityRebuild(
      store: store,
      localDatasetId: store.localDatasetId,
      sourceNamespace: () async => '',
      gateFresh: () async => false,
      personalDbFacts: () async => (reports: 1, legacyReset: null),
    );
  }

  test('a current backup restore is exempted like a current import', () async {
    final path = await makeCurrentBackup('cur-1');
    final scopeRoot = '$path.scope';
    await restoreFreshDb(path, testKakaoId, scopeRoot);

    final store = await CommunityStore.open(scopeRoot: scopeRoot);
    final personal = await LocalDbService.db;
    final generation = (await PersonalRebuildState.generation(personal))!;
    expect(
      (await PersonalRebuildState.exemption(personal, generation))?['version'],
      LocalDbService.pcImportStandardVersion,
      reason: '최신 백업 복원은 개인 파일에 다시 불러오기 면제 근거를 남긴다(공유 DB 에 적지 않는다)',
    );
    expect(
      await store.meta('${LocalDbService.pcImportCurrentMetaPrefix}${await store.localDatasetId()}'),
      isNull,
      reason: '공유 DB 에는 면제 표시를 남기지 않는다',
    );
    final rebuild = await openUnlinkedRebuild(scopeRoot);
    expect(await rebuild.required(), isFalse);
    await CommunityStore.closeForTest(store.path);
  });

  test('an old backup restore is not exempted', () async {
    await LocalDbService.upsertReport(
      _report('old-1', 'SPP-old-1'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    final d = await LocalDbService.db;
    await d.execute(
      'DROP VIEW IF EXISTS ${LocalDbService.effectiveReportsView}',
    );
    await d.execute('DROP TABLE report_detail_raw');
    await d.setVersion(17);
    final path = '${files.path}/backup_old_17.db';
    await LocalDbService.exportBackup(path);
    await deleteDatabase(await LocalDbService.getDbPath());
    final scopeRoot = '$path.scope';
    await restoreFreshDb(path, testKakaoId, scopeRoot);

    final store = await CommunityStore.open(scopeRoot: scopeRoot);
    final personal = await LocalDbService.db;
    final generation = (await PersonalRebuildState.generation(personal))!;
    expect(
      await PersonalRebuildState.exemption(personal, generation),
      isNull,
      reason: '원본 기준 미달 백업은 면제 근거를 남기지 않는다',
    );
    final rebuild = await openUnlinkedRebuild(scopeRoot);
    expect(await rebuild.required(), isTrue);
    await CommunityStore.closeForTest(store.path);
  });

  test('a restore never runs the old run inside the file and keeps its rows', () async {
    final oldGeneration = await seedPersonalRebuildJob(
      runId: 'file-run',
      namespace: 'ns-x',
      state: RebuildStates.running,
      extra: {'backup_ref': 'old-b', 'backup_check': 'ok'},
    );
    await seedPersonalRebuildItem('file-run', 'r-1', 'failed_permanent', attempts: 3);
    final path = await makeCurrentBackup('cur-2');
    await restoreFreshDb(path, testKakaoId, '$path.scope');

    final personal = await LocalDbService.db;
    final newGeneration = (await PersonalRebuildState.generation(personal))!;
    expect(newGeneration, isNot(oldGeneration), reason: '복원은 새 개인 세대를 발급한다');
    // 옛 세대의 행은 값·형식 그대로 남는다(지우지 않는다).
    final kept = await PersonalRebuildState.readJob(personal, 'file-run');
    expect(kept!['state'], RebuildStates.running);
    expect(kept['generation'], oldGeneration);
    expect(kept['backup_ref'], 'old-b');
    final item = await PersonalRebuildState.readItem(personal, 'file-run', 'r-1');
    expect(item!['attempts'], 3);
    expect(item['state'], 'failed_permanent');
    // 새 세대 범위에서는 그 run 이 보이지 않는다 — 그래서 실행도, 안내 생략도 되지 않는다.
    final newScope = PersonalRebuildState.scopeKey(
      communityRebuildRequiredVersion,
      newGeneration,
      'ns-x',
    );
    expect(await PersonalRebuildState.readLatestJob(personal, newScope), isNull);
    expect(await PersonalRebuildState.acknowledgedAt(personal, newScope), isNull);
    final oldScope = PersonalRebuildState.scopeKey(
      communityRebuildRequiredVersion,
      oldGeneration,
      'ns-x',
    );
    expect(
      (await PersonalRebuildState.readLatestJob(personal, oldScope))!['run_id'],
      'file-run',
      reason: '옛 포인터는 보존만 한다',
    );
  });

  test('restore and undo each issue a new personal generation', () async {
    final a = await makeCurrentBackup('gen-a');
    final aFile = await PersonalRebuildState.generation(await LocalDbService.db);
    await restoreFreshDb(a, testKakaoId, '$a.scope');
    final afterA = await PersonalRebuildState.generation(await LocalDbService.db);
    expect(afterA, allOf(isNotNull, isNot(aFile)));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final b = await makeCurrentBackup('gen-b');
    await restoreFreshDb(b, testKakaoId, '$b.scope');
    final afterB = await PersonalRebuildState.generation(await LocalDbService.db);
    expect(afterB, isNot(afterA));
    final before = await LocalDbService.latestImportBackup();
    final ticket = await freshTicketForTest(
      before!,
      purpose: ImportPurpose.revertPrevious,
    );
    expect(await LocalDbService.revertToPreviousImport(ticket: ticket), isTrue);
    final afterUndo = await PersonalRebuildState.generation(await LocalDbService.db);
    expect(afterUndo, allOf(isNotNull, isNot(afterA), isNot(afterB)));
  });
}
