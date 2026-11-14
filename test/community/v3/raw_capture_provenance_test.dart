import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/services/raw_detail.dart';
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
    'D212: fresh raw preparation failure never adopts the old stored body or proves a pre-save commit',
    () async {
      await f.seed(1);
      await f.observe(1, 'old');
      final old = (await f.source.load(f.id(1))).snapshot!;
      final pending = await capture(
        legacy.adapter('처리완료'),
        sourceReportId: f.id(1),
        trigger: 'realtime',
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        store: f.store,
        force: true,
        rawDetailSnapshot: null,
      );
      final row = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [pending.eventId],
      )).single;
      expect(row['personal_save_state'], 'pending');
      expect(row['raw_event_json'], isNull);
      expect(row['blocked_reason'], 'raw_required');
      expect((await f.source.load(f.id(1))).snapshot!['raw'], old['raw']);
      expect(await f.bridge.recoverPending(now: f.now), 0);
      expect(await f.bridge.link(now: f.now), 0);
      expect(await f.store.db.query('v3_source_queue'), isEmpty);
    },
  );
  test(
    'D212: elapsed time and equal status cannot mark pending saved',
    () async {
      await f.seed(1);
      final pending = await f.observe(1, 'raw', saved: false);
      var lookups = 0;
      await expectLater(
        reconcilePendingSaves(
          (_) async {
            lookups++;
            return '처리완료';
          },
          store: f.store,
          now: f.now.add(const Duration(days: 2)),
        ),
        throwsUnsupportedError,
      );
      expect(lookups, 0);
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
  test(
    'D212: fresh snapshot preservation does not depend on cached ingest capability',
    () async {
      final raw = prepareRawDetail({
        'result': {'C_NO': 'synthetic', 'value': 'new-response'},
      });
      final detail = RawDetailUpsert(
        zlib: compressRawDetail(raw.canonical),
        sha256: raw.sha256,
        size: raw.canonical.length,
        fetchedAt: '2026-11-14T00:00:00.001Z',
        source: 'crawl',
      );
      await f.store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['ingest_status'],
      );
      final absent = await rawSnapshotIfReady(f.store, detail, const {});
      expect((absent!['raw'] as Map)['sha256'], raw.sha256);
      await f.store.setMeta('ingest_status', '{"consent":{"state":"revoked"}}');
      final revoked = await rawSnapshotIfReady(f.store, detail, const {});
      expect((revoked!['raw'] as Map)['sha256'], raw.sha256);
      expect(
        await f.store.db.query('source_journal'),
        isEmpty,
        reason: 'preservation is no sharing grant',
      );
      expect(await f.store.db.query('outbox'), isEmpty);
    },
  );
  test(
    'D212 counterexample: equal body and repeated wall-clock timestamp are not a personal commit witness',
    () async {
      await f.seed(1);
      await f.observe(1, 'A');
      // A fresh equal response after a repeated wall-clock millisecond. It is
      // prepared independently; no stored-raw fallback is used by capture.
      final row = f.rawRow(f.id(1), 'A');
      final fresh = await rawSnapshotIfReady(
        f.store,
        RawDetailUpsert(
          zlib: row['raw_zlib'] as Uint8List,
          sha256: row['raw_sha256'] as String,
          size: row['raw_size'] as int,
          fetchedAt: row['fetched_at'] as String,
          source: 'crawl',
        ),
        const {},
      );
      final pending = await capture(
        legacy.adapter('처리완료'),
        sourceReportId: f.id(1),
        trigger: 'realtime',
        scope: await UploadScope.read(
          projectNamespace: f.scope.projectNamespace,
          store: f.store,
        ),
        store: f.store,
        rawDetailSnapshot: fresh,
        now: f.now,
        force: true,
      );
      // Cut before the personal upsert. The older committed body is already
      // identical in every raw/supplement/time/source field, but has no nonce
      // for this new pending observation.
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
