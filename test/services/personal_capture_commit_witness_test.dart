import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import '../community/v3/normal_source_fixture.dart';
import '../community/uploader_test.dart' as legacy;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
  });
  tearDown(() => f.close());
  Report report(String id) => Report.fromJson({'ID': id, '만족도조사여부': ''});
  RawDetailUpsert raw(String id, String text) {
    final row = f.rawRow(id, text);
    return RawDetailUpsert(
      zlib: row['raw_zlib'] as Uint8List,
      sha256: row['raw_sha256'] as String,
      size: row['raw_size'] as int,
      fetchedAt: row['fetched_at'] as String,
      source: 'crawl',
    );
  }

  Future<List<Map<String, Object?>>> witnesses() => f.personal.rawQuery(
    "SELECT key,value FROM sync_meta WHERE key GLOB 'community_capture_commit_v1:*' ORDER BY key",
  );

  test(
    'no witness argument has zero additional records and the same write count as explicit null',
    () async {
      await f.personal.execute(
        "CREATE TEMP TRIGGER forbid_witness BEFORE INSERT ON sync_meta WHEN NEW.key GLOB 'community_capture_commit_v1:*' BEGIN SELECT RAISE(FAIL,'unexpected witness'); END",
      );
      final version = Sqflite.firstIntValue(
        await f.personal.rawQuery('PRAGMA user_version'),
      );
      final schema = await f.personal.rawQuery(
        "SELECT type,name,sql FROM sqlite_master ORDER BY name",
      );
      Future<int> changes() async =>
          (await f.personal.rawQuery('SELECT total_changes() n')).single['n']
              as int;
      var before = await changes();
      await LocalDbService.upsertReport(
        report('no-observation-a'),
        'other',
        '',
        rawDetail: raw('no-observation-a', 'A'),
      );
      final implicit = await changes() - before;
      before = await changes();
      await LocalDbService.upsertReport(
        report('no-observation-b'),
        'other',
        '',
        rawDetail: raw('no-observation-b', 'B'),
        captureCommitWitness: null,
      );
      expect(await changes() - before, implicit);
      expect(await witnesses(), isEmpty);
      expect(await f.personal.query('reports'), hasLength(2));
      expect(await f.personal.query('report_detail_raw'), hasLength(2));
      expect(await f.personal.rawQuery('PRAGMA user_version'), [
        {'user_version': version},
      ]);
      expect(
        await f.personal.rawQuery(
          "SELECT type,name,sql FROM sqlite_master ORDER BY name",
        ),
        schema,
      );
    },
  );
  test(
    'witness insert failure rolls back report, raw and previous witness together',
    () async {
      const id = 'atomic-source';
      await LocalDbService.upsertReport(
        report(id),
        'other',
        '',
        rawDetail: raw(id, 'old'),
        captureCommitWitness: (
          localDatasetId: f.scope.localDatasetId,
          eventId: 'original',
        ),
      );
      final beforeReport = await f.personal.query('reports'),
          beforeRaw = await f.personal.query('report_detail_raw'),
          beforeWitness = await witnesses();
      await f.personal.execute(
        "CREATE TEMP TRIGGER fail_witness BEFORE INSERT ON sync_meta WHEN NEW.key GLOB 'community_capture_commit_v1:*' BEGIN SELECT RAISE(FAIL,'synthetic witness failure'); END",
      );
      await expectLater(
        LocalDbService.upsertReport(
          report(id).copyWith(name: 'changed'),
          'other',
          '',
          rawDetail: raw(id, 'new'),
          captureCommitWitness: (
            localDatasetId: f.scope.localDatasetId,
            eventId: 'new-attempt',
          ),
        ),
        throwsA(isA<DatabaseException>()),
      );
      expect(await f.personal.query('reports'), beforeReport);
      expect(await f.personal.query('report_detail_raw'), beforeRaw);
      expect(await witnesses(), beforeWitness);
    },
  );
  test(
    'same source overwrites one witness across attempts and local DB rotations',
    () async {
      for (var i = 0; i < 12; i++) {
        await LocalDbService.upsertReport(
          report('one-source'),
          'other',
          '',
          rawDetail: raw('one-source', 'A'),
          captureCommitWitness: (
            localDatasetId: 'local-$i',
            eventId: 'nonce-$i',
          ),
        );
      }
      expect(await witnesses(), hasLength(1));
      expect(jsonDecode((await witnesses()).single['value'] as String), {
        'local_dataset_id': 'local-11',
        'event_id': 'nonce-11',
      });
      expect(
        (await witnesses()).length,
        lessThanOrEqualTo((await f.personal.query('reports')).length),
      );
      await LocalDbService.clearAll();
      expect(await witnesses(), isEmpty);
    },
  );
  for (final cut in ['missing', 'wrong-nonce', 'restored-local']) {
    test(
      'pending recovery with $cut witness is unknown and never saved',
      () async {
        await f.seed(1);
        final pending = await f.observe(1, 'A', saved: false);
        final key = personalCaptureCommitKey(f.id(1));
        if (cut == 'missing') {
          await f.personal.delete(
            'sync_meta',
            where: 'key=?',
            whereArgs: [key],
          );
        } else {
          await f.personal.update(
            'sync_meta',
            {
              'value': jsonEncode({
                'local_dataset_id': cut == 'restored-local'
                    ? 'old-restored-local'
                    : f.scope.localDatasetId,
                'event_id': cut == 'wrong-nonce'
                    ? 'old-nonce'
                    : pending.eventId,
              }),
            },
            where: 'key=?',
            whereArgs: [key],
          );
        }
        expect(await f.bridge.recoverPending(now: f.now), 0);
        expect(
          (await f.store.db.query(
            'source_journal',
            where: 'event_id=?',
            whereArgs: [pending.eventId],
          )).single['personal_save_state'],
          'pending',
        );
      },
    );
  }
  test(
    'actual upsert nonce proves its pending commit after mark cut',
    () async {
      await f.seed(1);
      final detail = raw(f.id(1), 'A');
      final prepared = await rawSnapshotIfReady(f.store, detail, const {});
      final cap = await capture(
        legacy.adapter('처리완료'),
        sourceReportId: f.id(1),
        trigger: 'realtime',
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        store: f.store,
        rawDetailSnapshot: prepared,
        now: f.now,
      );
      expect(await f.bridge.recoverPending(now: f.now), 0);
      await LocalDbService.upsertReport(
        report(f.id(1)),
        'other',
        '',
        rawDetail: detail,
        captureCommitWitness: (
          localDatasetId: cap.localDatasetId!,
          eventId: cap.eventId!,
        ),
      );
      expect(await f.bridge.recoverPending(now: f.now), 1);
      expect(
        (await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [cap.eventId],
        )).single['personal_save_state'],
        'saved',
      );
    },
  );
  test(
    'reparse uses its actual capture nonce in the same original personal transaction',
    () async {
      await f.seed(1);
      await f.observe(1, 'A');
      final original = (await witnesses()).single['value'];
      final snapshot = (await f.source.load(f.id(1))).snapshot!;
      final result = await LocalDbService.reparseReportWithCapture(
        report(f.id(1)),
        'other',
        '',
        rawDetail: raw(f.id(1), 'A'),
        capture: (r, first, last) async => capture(
          legacy.adapter('처리완료'),
          sourceReportId: r.id,
          trigger: 'reparse',
          force: true,
          scope: await UploadScope.read(
            projectNamespace: f.scope.projectNamespace,
            store: f.store,
          ),
          store: f.store,
          rawDetailSnapshot: snapshot,
          now: f.now,
        ),
      );
      expect((await witnesses()).single['value'], isNot(original));
      expect(
        jsonDecode((await witnesses()).single['value'] as String)['event_id'],
        result.cap!.eventId,
      );
      // Reparse is explicitly marked by its caller; unlike a government fetch it
      // is not automatically reconciled as a fresh pending source.
      expect(
        (await f.store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [result.cap!.eventId],
        )).single['personal_save_state'],
        'pending',
      );
    },
  );
}
