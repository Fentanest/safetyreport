import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';
import '../uploader_test.dart' as legacy;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
  });
  tearDown(() => f.close());
  test(
    'D215: v1 ineligible prepared raw is sent and terminal not_public counts as completed M',
    () async {
      await f.seed(1);
      final captured = await f.observe(
        1,
        'raw-even-if-not-public',
        adapterInput: {
          ...legacy.adapter('처리중'),
          'processing_status': '처리중',
          'penalty_amount': '',
        },
      );
      final row = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [captured.eventId],
      )).single;
      expect(row['eligible'], 0);
      expect(row['raw_event_json'], isNotNull);
      expect(row['personal_save_state'], 'saved');
      final jobs = ShareFullSyncJobs(
        db: f.store.db,
        write: f.store.transaction,
        now: () => f.now,
      );
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      Future<ShareUploadProgress> progress() async => readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      var p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [1, 0, 1, 0],
      );
      f.server.receiptState = 'not_public';
      final drain = await f.collect();
      expect(drain.inputs, hasLength(1));
      await f.send(drain);
      expect(f.server.sent, hasLength(1));
      final observation = (await readNormalObservation(
        f.store.db,
        f.scope,
        f.id(1),
      ))!;
      final proof = await normalCompletionReference(
        db: f.store.db,
        state: f.state,
        scope: f.scope,
        observation: observation,
      );
      expect(proof, isNotNull);
      p = await progress();
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [1, 1, 0, 0],
      );
      await jobs.finish(attempt, collectionComplete: true);
      expect((await progress()).isComplete, isTrue);
      await f.send(await f.collect());
      expect(f.server.sent, hasLength(1));
    },
  );
  for (final reason in [
    'deleted_by_user',
    'raw_required',
    'quarantined',
    'ownership_blocked',
    'owner_mismatch',
    'blocked:agency_code_too_long',
    'legacy_dead_letter',
  ]) {
    test(
      'D215: actual blocked reason $reason still produces and sends zero raw',
      () async {
        await f.seed(1);
        final captured = await f.observe(
          1,
          'blocked',
          adapterInput: {
            ...legacy.adapter('처리중'),
            'processing_status': '처리중',
            'penalty_amount': '',
          },
        );
        await f.store.db.update(
          'source_journal',
          {'blocked_reason': reason},
          where: 'event_id=?',
          whereArgs: [captured.eventId],
        );
        final drain = await f.collect();
        expect(drain.inputs, isEmpty);
        expect(f.server.sent, isEmpty);
        expect(await f.store.db.query('v3_source_queue'), isEmpty);
      },
    );
  }
}
