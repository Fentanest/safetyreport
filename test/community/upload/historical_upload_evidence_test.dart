import 'dart:typed_data';
import 'package:safetyreport/community/v3/upload.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/historical_upload_evidence.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import '../v3/normal_source_fixture.dart';
import '../v3/upload_test.dart' as wire;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late V3SourceQueue legacy;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    await f.seed(2);
    jobs = ShareFullSyncJobs(db: f.store.db, write: f.store.transaction);
    legacy = V3SourceQueue(
      f.store.db,
      '${f.scope.ownerId}/${f.scope.datasetKey}/${f.scope.localDatasetId}',
      current: f.queue.current,
      writeExecutor: f.store.transaction,
    );
    await legacy.initialize();
    await legacy.captureNext(f.source);
    await f.store.db.update(
      'v3_source_queue',
      {'delivery': 'delivered'},
      where: 'scope=?',
      whereArgs: [legacy.scope],
    );
  });
  tearDown(() => f.close());
  Future<ShareUploadProgress> progress() async => readShareJobProgress(
    db: f.store.db,
    scope: f.scope,
    job: (await jobs.read(f.scope))!,
  );
  test(
    'legacy delivered is not a receipt or silent zero when new queue/job is empty',
    () async {
      final rows = await f.store.db.query(
        'v3_source_queue',
        where: 'scope=?',
        whereArgs: [legacy.scope],
      );
      await jobs.request(
        f.scope,
        ShareUploadStartReason.existingConsentAfterUpdate,
      );
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      final p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [0, 0, 0, 2],
      );
      expect(p.collectionComplete, isTrue);
      expect(p.isComplete, isFalse);
      expect(p.phase, ShareUploadPhase.blocked);
      expect(p.waitReason, ShareUploadWaitReason.historicalEvidenceUnconfirmed);
      expect(
        await f.store.db.query(
          'v3_source_queue',
          where: 'scope=?',
          whereArgs: [legacy.scope],
        ),
        rows,
      );
      expect(f.server.sent, isEmpty);
      expect(await f.state.entries('ack:'), isEmpty);
    },
  );
  test(
    'fresh original observations classify history without altering N/M/K or old evidence',
    () async {
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      final original = jsonEncode(
        await f.store.db.query(
          'v3_source_queue',
          where: 'scope=?',
          whereArgs: [legacy.scope],
        ),
      );
      await f.observe(1, 'fresh-1');
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      expect((await progress()).unconfirmedReports, 1);
      await f.observe(2, 'fresh-2');
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(2)));
      await jobs.finish(attempt, collectionComplete: true);
      final pending = await progress();
      expect(
        [
          pending.checkedReports,
          pending.completedReports,
          pending.pendingReports,
          pending.unconfirmedReports,
        ],
        [2, 0, 2, 0],
      );
      await f.drainAll();
      final complete = await progress();
      expect(
        [
          complete.checkedReports,
          complete.completedReports,
          complete.pendingReports,
          complete.unconfirmedReports,
        ],
        [2, 2, 0, 0],
      );
      expect(complete.isComplete, isTrue);
      expect(
        jsonEncode(
          await f.store.db.query(
            'v3_source_queue',
            where: 'scope=?',
            whereArgs: [legacy.scope],
          ),
        ),
        original,
      );
    },
  );
  test(
    'original request from a different grant is classified outside, never reused as M',
    () async {
      final old = {...f.context, 'consent_grant_id': '88888888-8888-4888-8888-888888888888'};
      final server = wire.Api()..receiptState = 'published';
      await V3Upload(state:f.state,api:server,session:() async=>wire.issued(overrides:old),sequence:(_) async=>1,sign:(_) async=>Uint8List.fromList([0x30,6,2,1,1,2,1,1]),runId:() async=>'11111111-1111-4111-8111-111111111111',current:() async=>true)
          .run(
            inputs: [wire.input(f.id(2))],
            version: '2.7.5',
            trigger: 'realtime',
            datasetKey: f.scope.datasetKey,
            binding: {
              for (final k in [
                'connection_id',
                'consent_grant_id',
                'writer_epoch',
              ])
                k: old[k],
            },
          );
      final proof = jsonEncode(await f.state.entries('tracking:'));
      expect(await unconfirmedHistoricalSources(f.store.db, f.scope), 1);
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      final p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [0, 0, 0, 1],
      );
      expect(jsonEncode(await f.state.entries('tracking:')), proof);
      expect(f.server.sent, isEmpty);
    },
  );
}
