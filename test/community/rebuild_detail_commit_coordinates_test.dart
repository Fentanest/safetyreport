// Real rebuild completion path for a report with REAL coordinates. The detail
// step's proof is made with the same readRebuildPersonalCommit() the completion
// verifier re-reads; it used to throw on the latitude/longitude doubles and
// left every fetched item stuck at failed_retryable.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Stands in for the network collection only. The checkpoint it writes is the
/// same proof primitive SyncEngine._markRebuildItem uses after a real detail.
class _CoordinateDetailEngine extends RebuildEngine {
  _CoordinateDetailEngine(this.store, this.id);

  final CommunityStore store;
  final String id;

  @override
  Future<RebuildRunOutcome> run({required String runId}) async {
    final personal = await LocalDbService.db;
    await personal.transaction((tx) async {
      final generation = await PersonalRebuildState.ensureGeneration(tx);
      await PersonalRebuildState.registerItems(tx, runId, [id]);
      final proof = await readRebuildPersonalCommit(tx, id);
      await PersonalRebuildState.updateItem(tx, runId, id, (item) => {
        ...item,
        'state': 'fetched',
        'attempts': 1,
        'proof': {'run_id': runId, 'generation': generation, ...proof},
      });
    });
    return const RebuildRunOutcome(
      listComplete: true,
      fetched: 1,
      permanentFailures: [],
      orphanCount: 0,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a coordinate report is fetched and its personal commit verifies',
    () async {
      final dir = await Directory.systemTemp.createTemp('rebuild-detail-');
      const id = 'coord-detail-1';
      late CommunityStore store;
      late CommunityRebuild rebuild;
      try {
        databaseFactory = databaseFactoryFfi;
        final personalPath = '${dir.path}/standalone_reports.db';
        await databaseFactory.setDatabasesPath(dir.path);
        SharedPreferences.setMockInitialValues({});
        store = await CommunityStore.open(
          scopeRoot: '${dir.path}/community.db.scope',
          path: '${dir.path}/community.db',
          factory: databaseFactoryFfi,
        );
        final raw = prepareRawDetail({
          'result': {'C_NO': id, 'C_A_CONTENTS': '상세를 받은 좌표 신고'},
        });
        await LocalDbService.upsertReport(
          Report.fromJson({'ID': id, '위도': 37.5, '경도': 127.1}),
          'other',
          '',
          rawDetail: RawDetailUpsert(
            zlib: compressRawDetail(raw.canonical),
            sha256: raw.sha256,
            size: raw.canonical.length,
            fetchedAt: '2026-12-03T00:00:00.000Z',
            source: 'rebuild',
          ),
        );

        rebuild = CommunityRebuild(
          store: store,
          localDatasetId: store.localDatasetId,
          sourceNamespace: () async => 'detail-proof-check',
          gateFresh: () async => true,
          personalCheck: () async => RebuildPersonalAccess.ready,
          engine: _CoordinateDetailEngine(store, id),
          personalDbPath: () async => personalPath,
          personalDbFacts: () async => (reports: 1, legacyReset: null),
        );

        expect(await rebuild.start(confirmedBy: 'test'), isTrue);
        expect(rebuild.state, RebuildStates.completed);
        final runId = rebuild.job!['run_id'] as String;
        final item = await PersonalRebuildState.readItem(
          await LocalDbService.db,
          runId,
          id,
        );
        expect(item!['state'], 'fetched');
        expect(item['last_error'], isNull);
        final proof = item['proof'] as Map?;
        expect(proof, isNotNull);
        expect(
          proof!['report_sha256'],
          matches(RegExp(r'^[0-9a-f]{64}$')),
        );
      } finally {
        rebuild.dispose();
        CommunityRebuildGuard.active = false;
        SyncEngine.rebuildBlocks = null;
        await LocalDbService.closeDb();
        await CommunityStore.closeForTest('${dir.path}/community.db');
        await dir.delete(recursive: true);
      }
    },
  );
}
