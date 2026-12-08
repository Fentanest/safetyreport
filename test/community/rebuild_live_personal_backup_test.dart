// v2.7.5-7864bb5a-backup_live_source_regression: v2.7.5 에서는 살아 있는 관리 중인
// 개인 DB 연결로 CommunityRebuild 백업을 시도하면 '지금은 자료를 사용 중' 으로 실패했다.
// 현재 dev(a1f690067)는 그 연결을 교환하지 않고 읽기 스냅샷으로 사본을 만든 뒤 수집을
// 이어간다. 이 시험은 그 수리를 고정한다:
//  - 실제 LocalDbService.db 연결이 열린 채로 백업이 성공하고 사본 무결성·원본 행이 남는다.
//  - 실패 문구가 아니라 수집 엔진이 실제로 한 번 실행된다.
//  - 백업 뒤에도 원본 연결과 자료가 그대로다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/services/local_db_service.dart';

import '../support/kakao_owner.dart';

class _RecordingEngine extends RebuildEngine {
  final runs = <String>[];

  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    runs.add(runId);
    return const RebuildRunOutcome(
      listComplete: true,
      fetched: 0,
      permanentFailures: [],
      orphanCount: 0,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  test(
    'a live managed personal connection keeps rebuild backup and collection working',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('live-backup-');
      await databaseFactory.setDatabasesPath(dir.path);
      final store = await CommunityStore.open(
        scopeRoot: '${dir.path}/community.db.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      final personal = await LocalDbService.db;
      await stampOwner(personal);
      await personal.insert('reports', {
        'ID': 'synthetic-before',
        'category': 'other',
      });
      expect(personal.isOpen, isTrue);
      final engine = _RecordingEngine();
      final rebuild = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => 'synthetic-official',
        gateFresh: () async => true,
        gateCheck: () async => const ManifestResult(ManifestStatus.ok),
        manifestCheck: () async => const ManifestResult(ManifestStatus.ok),
        personalCheck: () async => RebuildPersonalAccess.ready,
        personalDbPath: LocalDbService.getDbPath,
        personalDbFacts: () async => (reports: 1, legacyReset: null),
        engine: engine,
      );
      try {
        expect(await rebuild.start(confirmedBy: 'test'), isTrue);
        expect(rebuild.state, RebuildStates.completed);
        expect(rebuild.job!['last_error'], isNull);
        final runId = rebuild.job!['run_id'] as String;
        expect(engine.runs, [runId], reason: 'backup must not block collection');

        final backup = rebuild.job!['backup_ref'] as String;
        expect(File(backup).existsSync(), isTrue);
        final copy = await databaseFactoryFfi.openDatabase(
          backup,
          options: OpenDatabaseOptions(readOnly: true),
        );
        try {
          expect(
            (await copy.rawQuery('PRAGMA integrity_check')).single.values.single,
            'ok',
          );
          expect(
            (await copy.query('reports')).map((row) => row['ID']),
            contains('synthetic-before'),
          );
        } finally {
          await copy.close();
        }

        // The source connection was read, not exchanged: it stays open with its rows.
        expect(personal.isOpen, isTrue);
        expect(await personal.query('reports'), hasLength(1));
      } finally {
        rebuild.dispose();
        await LocalDbService.closeDb();
        await CommunityStore.closeForTest(store.path);
        await dir.delete(recursive: true);
      }
    },
  );
}
