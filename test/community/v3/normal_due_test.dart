import 'dart:convert';
import 'package:safetyreport/community/capture/community_capture.dart'
    show personalCaptureCommitKey;
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    f.now = DateTime.utc(2026, 11, 14);
  });
  tearDown(() => f.close());
  Future<DateTime?> due() => normalJournalNextDue(
    db: f.store.db,
    scope: f.scope,
    context: f.context,
    now: f.now,
  );
  test(
    'saved raw before any queue/head is durable due; published link removes it',
    () async {
      await f.seed(1);
      expect(await due(), isNull);
      await f.observe(1, 'new');
      expect(await f.state.entries('head:'), isEmpty);
      expect(await due(), f.now);
      await f.drainAll();
      expect(await due(), isNull);
    },
  );
  test(
    'link-before-head crash has queue due and journal retry/cooldown keeps exact due',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      final obs = (await readNormalObservation(f.store.db, f.scope, f.id(1)))!;
      final later = f.now.add(const Duration(minutes: 2));
      await f.state.write('${f.bridge.retryPrefix}${obs.eventId}', {
        'next_retry_ms': later.millisecondsSinceEpoch,
      });
      expect(await due(), later);
      await f.state.write('retry', {
        'after_ms': later
            .add(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
      });
      expect(await due(), later.add(const Duration(minutes: 1)));
      await f.state.remove('retry');
      await f.state.remove('${f.bridge.retryPrefix}${obs.eventId}');
      await f.bridge.link();
      expect(await f.state.entries('head:'), isEmpty);
      expect(await due(), f.now);
    },
  );
  test('permanent journal holds never wake the due scheduler', () async {
    await f.seed(1);
    await f.observe(1, 'new');
    final original = (await f.store.db.query('source_journal')).single;
    final key = '${f.bridge.retryPrefix}${original['event_id']}';
    await f.personal.delete(
      'report_detail_raw',
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );

    expect(await due(), f.now);
    expect(await f.bridge.link(now: f.now), 0);
    final hold = await f.state.read(key);
    expect(hold, {
      'source_id': f.id(1),
      'journal_event_id': original['event_id'],
      'retries': 1,
      'reason': 'missing',
      'next_retry_ms': f.now
          .add(const Duration(minutes: 15))
          .millisecondsSinceEpoch,
    });
    // A permanent reason is excluded from the wake, so the daily hold cap
    // never turns into a fifteen-minute read loop.
    expect(await due(), isNull);
    f.now = f.now.add(const Duration(days: 1));
    expect(await due(), isNull);
    expect((await f.store.db.query('source_journal')).single, original);
  });
  test(
    'transient journal holds wake at increasing retry times and the daily cap',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      final original = (await f.store.db.query('source_journal')).single;
      final key = '${f.bridge.retryPrefix}${original['event_id']}';
      // A missing personal raw table makes source.load report `unavailable`,
      // which is a transient hold reason rather than a permanent one.
      await f.personal.execute('DROP TABLE report_detail_raw');

      const delays = [
        Duration(minutes: 15),
        Duration(minutes: 30),
        Duration(hours: 1),
        Duration(hours: 2),
        Duration(hours: 4),
        Duration(hours: 8),
        Duration(hours: 16),
        Duration(days: 1),
        Duration(days: 1),
      ];
      for (final (index, delay) in delays.indexed) {
        expect(await due(), f.now);
        expect(await f.bridge.link(now: f.now), 0);
        final next = f.now.add(delay);
        final hold = await f.state.read(key);
        expect(hold, {
          'source_id': f.id(1),
          'journal_event_id': original['event_id'],
          'retries': index + 1,
          'reason': 'unavailable',
          'next_retry_ms': next.millisecondsSinceEpoch,
        });
        expect(await due(), next);

        f.now = next.subtract(const Duration(milliseconds: 1));
        expect(await f.bridge.link(now: f.now), 0);
        expect(await f.state.read(key), hold);
        expect(await due(), next);
        f.now = next;
      }
      expect((await f.store.db.query('source_journal')).single, original);
      expect(await f.state.entries(f.bridge.linkPrefix), isEmpty);
    },
  );
  test(
    'exact pending recovery is durable due; actual blocks and foreign grants schedule zero',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      await f.store.db.update('source_journal', {
        'personal_save_state': 'pending',
      });
      expect(
        await due(),
        f.now,
        reason:
            'recovery is due; saved still requires the exact private commit witness',
      );
      await f.store.db.update('source_journal', {
        'personal_save_state': 'saved',
        'blocked_reason': 'raw_required',
      });
      expect(await due(), isNull);
      await f.store.db.update('source_journal', {
        'blocked_reason': null,
        'consent_grant_id': 'foreign',
      });
      expect(await due(), isNull);
    },
  );
  Future<void> stageCompleted({bool legacyJob = false}) async {
    final j = (await f.store.db.query(
      'source_journal',
      where: 'source_report_id=?',
      whereArgs: [f.id(1)],
    )).single;
    if (legacyJob) {
      // 구판이 공유 표에 남긴 완료 행(인계 중에도 게시를 잃지 않는다).
      await f.store.db.insert('rebuild_jobs', {
        'run_id': 'original-rebuild',
        'required_version': 'test',
        'local_dataset_id': f.scope.localDatasetId,
        'source_account_namespace': 'synthetic-official',
        'state': 'completed',
        'list_complete': 1,
        'updated_at': f.now.toIso8601String(),
      });
    } else {
      // 개인 DB 에서 완료한 run: 공유에는 원 grant 의 게시 근거만 있다.
      await f.store.setMeta(
        'rebuild_shared_pending_v1:original-rebuild',
        jsonEncode({
          'run_id': 'original-rebuild',
          'local_dataset_id': f.scope.localDatasetId,
          'state': 'pending',
          'updated_at': f.now.toIso8601String(),
          'origin': 'personal_v2',
        }),
      );
    }
    await f.store.db.insert('report_latest_staging', {
      'run_id': 'original-rebuild',
      'source_report_id': f.id(1),
      'event_id': j['event_id'],
      'payload_sha256': j['payload_sha256'],
      'eligible': j['eligible'],
    });
    await f.store.db.delete(
      'report_latest',
      where: 'source_report_id=?',
      whereArgs: [f.id(1)],
    );
  }

  for (final legacyJob in [false, true]) {
    test(
      'completed private rebuild staging merges only on original grant pump and is independently durable due (${legacyJob ? "legacy shared job" : "personal publish marker"})',
      () async {
        await f.seed(2);
        await f.observe(1, 'new');
        await f.observe(2, 'carry');
        await f.drainAll();
        await stageCompleted(legacyJob: legacyJob);
        final journal = await f.store.db.query('source_journal');
        expect(await due(), f.now);
        await expectLater(
          f.store.transaction((tx) async {
            expect(await mergeNormalRebuildStaging(tx, f.scope), 1);
            throw StateError('original transaction failed');
          }),
          throwsStateError,
        );
        expect(
          (await f.store.db.query('report_latest')).single['source_report_id'],
          f.id(2),
        );
        expect(await f.store.meta('source_generation'), isNull);
        expect(
          legacyJob
              ? (await f.store.db.query('rebuild_jobs')).single['state']
              : await f.store.meta(
                      'rebuild_shared_pending_v1:original-rebuild',
                    ) !=
                    null,
          legacyJob ? 'completed' : isTrue,
        );
        await f.bridge.initialize();
        expect(await f.store.db.query('report_latest'), hasLength(2));
        expect(await f.store.meta('source_generation'), '1');
        expect(await due(), isNull);
        await f.bridge.initialize();
        expect(await f.store.meta('source_generation'), '1');
        expect(await f.store.db.query('source_journal'), journal);
        expect(f.server.sent, hasLength(2));
      },
    );
  }
  test(
    'new grant cannot merge original rebuild staging or treat it as new work',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      await f.drainAll();
      await stageCompleted();
      f.context = {...f.context, 'consent_grant_id': 'new-grant'};
      await f.bind();
      expect(await due(), isNull);
      await f.bridge.initialize();
      expect(await f.store.db.query('report_latest'), isEmpty);
      expect(await f.store.meta('source_generation'), isNull);
      expect(await f.store.db.query('report_latest_staging'), hasLength(1));
      expect(f.server.sent, hasLength(1));
    },
  );
  test(
    'pending without private nonce is recoverable work, never assumed saved or sent',
    () async {
      await f.seed(1);
      await f.observe(1, 'new');
      await f.store.db.update('source_journal', {
        'personal_save_state': 'pending',
      });
      await f.personal.delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: [personalCaptureCommitKey(f.id(1))],
      );
      expect(await due(), f.now);
      expect(await f.bridge.recoverPending(now: f.now), 0);
      expect((await f.collect()).inputs, isEmpty);
      expect(
        (await f.store.db.query(
          'source_journal',
        )).single['personal_save_state'],
        'pending',
      );
      expect(f.server.sent, isEmpty);
      expect(await f.state.entries('ack:'), isEmpty);
    },
  );
}
