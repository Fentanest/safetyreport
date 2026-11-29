import 'dart:convert';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import '../v3/normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late DateTime now;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    now = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch,
      isUtc: true,
    );
    jobs = ShareFullSyncJobs(
      db: f.store.db,
      write: f.store.transaction,
      now: () => now,
    );
  });
  tearDown(() => f.close());
  test(
    'every creation reason emitted by the job writer passes OWNER intake',
    () async {
      final writer = ShareFullSyncJobs(
        db: f.store.db,
        write: f.store.transaction,
        now: () => now,
        verifyRecoveredStart: (_, _) async => true,
      );
      final created = <ShareUploadStartReason>{};
      for (final reason in ShareUploadStartReason.values) {
        await f.store.db.delete(
          'meta',
          where: 'key=?',
          whereArgs: [shareFullSyncKey(f.scope)],
        );
        final job = await writer.request(f.scope, reason);
        if (job == null) continue;
        created.add(reason);
        expect(job['created_reason'], reason.name);
        final key = shareFullSyncKey(f.scope);
        LegacyProducerInventory inspect(Map<String, Object?> row) =>
            classifyLegacyProducerRows(
              meta: {key: jsonEncode(row)},
              knownMeta: (_) => false,
              leases: const [],
              collectedSql: const {},
              failedCollectedReads: const {},
              knownLease: (_) => false,
            );
        expect(
          inspect(job).sharedJournal,
          RecoveryIntakeReadStatus.present,
          reason: reason.name,
        );
        expect(
          inspect({...job, 'created_reason': 'futureProducer'}).sharedJournal,
          RecoveryIntakeReadStatus.malformed,
        );
      }
      expect(created, {
        ShareUploadStartReason.consentGranted,
        ShareUploadStartReason.existingConsentRecoveryConfirmed,
        ShareUploadStartReason.recoverConfirmedStart,
        ShareUploadStartReason.existingConsentAfterUpdate,
      });
    },
  );

  test(
    'all persisted job phases, waits and lease tokens pass OWNER intake',
    () async {
      final key = shareFullSyncKey(f.scope);
      Future<void> verify(String phase, {ShareUploadWaitReason? wait}) async {
        final raw = (await f.store.meta(key))!;
        final row = jsonDecode(raw) as Map;
        final lease = await f.store.leaseRow(key);
        expect(row['phase'], phase);
        expect(row['wait_reason'], wait?.name);
        expect(lease?['owner'], row['token']);
        LegacyProducerInventory inspect(Map job) => classifyLegacyProducerRows(
          meta: {key: jsonEncode(job)},
          knownMeta: (_) => false,
          leases: [?(lease == null ? null : {'name': key, ...lease})],
          collectedSql: const {},
          failedCollectedReads: const {},
          knownLease: (_) => false,
        );
        final inventory = inspect(row);
        expect(inventory.sharedJournal, RecoveryIntakeReadStatus.present);
        expect(
          inventory.recoveryHistory,
          lease == null
              ? RecoveryIntakeReadStatus.absent
              : RecoveryIntakeReadStatus.present,
        );
        expect(
          inspect({...row, 'phase': 'complete'}).sharedJournal,
          RecoveryIntakeReadStatus.malformed,
        );
        expect(
          inspect({...row, 'wait_reason': 'unknownWait'}).sharedJournal,
          RecoveryIntakeReadStatus.malformed,
        );
      }

      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      await verify('queued');
      ShareUploadWaitReason? preceding;
      for (final wait in ShareUploadWaitReason.values) {
        final attempt = (await jobs.claim(f.scope))!;
        await verify('collecting', wait: preceding);
        await jobs.finish(attempt, collectionComplete: false, waitReason: wait);
        await verify('waiting', wait: wait);
        await jobs.pause(f.scope);
        await verify('paused', wait: wait);
        await jobs.request(f.scope, ShareUploadStartReason.resume);
        await verify('queued', wait: wait);
        preceding = wait;
      }
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      await verify('confirming');
    },
  );

  test(
    'stable grant job creates once under concurrent starts and connection changes',
    () async {
      await Future.wait(
        List.generate(
          12,
          (_) => jobs.request(
            f.scope,
            ShareUploadStartReason.existingConsentAfterUpdate,
          ),
        ),
      );
      final original = (await jobs.read(f.scope))!;
      f.context = {
        ...f.context,
        'writer_epoch': 8,
        'connection_id': '77777777-7777-4777-8777-777777777777',
      };
      await f.bind();
      expect(
        await jobs.request(f.scope, ShareUploadStartReason.consentGranted),
        original,
      );
      expect(
        (await f.store.db.rawQuery(
          "SELECT COUNT(*) n FROM meta WHERE key GLOB 'share_full_sync:v1:*'",
        )).single['n'],
        1,
      );
      expect(original['created_reason'], 'existingConsentAfterUpdate');
    },
  );
  test('resume/recovery never creates a missing job', () async {
    expect(await jobs.request(f.scope, ShareUploadStartReason.resume), isNull);
    expect(
      await jobs.request(f.scope, ShareUploadStartReason.recoverPending),
      isNull,
    );
    expect(await jobs.claim(f.scope), isNull);
  });
  test(
    'new grant and local database are new jobs, sessions are not job identity',
    () async {
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      for (final kind in ['grant', 'local']) {
        final s = f.scope;
        final other = ShareUploadScope(
          projectNamespace: s.projectNamespace,
          ownerId: s.ownerId,
          datasetKey: s.datasetKey,
          localDatasetId: kind == 'local' ? 'different' : s.localDatasetId,
          consentGrantId: kind == 'grant' ? 'different' : s.consentGrantId,
        );
        expect(shareFullSyncKey(other), isNot(shareFullSyncKey(s)));
        expect(
          await jobs.request(other, ShareUploadStartReason.consentGranted),
          isNotNull,
        );
      }
    },
  );
  test(
    'two claimants get one lease and expired owner cannot overwrite or checkpoint',
    () async {
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final claimed = await Future.wait([
        jobs.claim(f.scope),
        jobs.claim(f.scope),
      ]);
      final old = claimed.whereType<ShareCollectionAttempt>().single;
      expect(await jobs.claim(f.scope), isNull);
      now = now.add(
        ShareFullSyncJobs.leaseDuration + const Duration(seconds: 1),
      );
      final next = (await jobs.claim(f.scope))!;
      expect(next.generation, old.generation + 1);
      final before = await jobs.read(f.scope);
      await expectLater(
        jobs.finish(old, collectionComplete: true),
        throwsA(isA<ShareJobStale>()),
      );
      await expectLater(jobs.heartbeat(old), throwsA(isA<ShareJobStale>()));
      await expectLater(
        f.store.transaction((tx) => jobs.checkedIn(tx, old, 'unknown')),
        throwsA(isA<ShareJobStale>()),
      );
      expect(await jobs.read(f.scope), before);
      expect(await jobs.isCurrent(next), isTrue);
    },
  );
  test(
    'busy persists due, releases only own lease and is resumable without a button',
    () async {
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(
        attempt,
        collectionComplete: false,
        waitReason: ShareUploadWaitReason.otherSyncRunning,
      );
      expect((await jobs.read(f.scope))!['phase'], 'waiting');
      expect(
        await jobs.nextDue(f.scope),
        now.add(ShareFullSyncJobs.retryDelay),
      );
      expect(await jobs.claim(f.scope), isNull);
      now = now.add(ShareFullSyncJobs.retryDelay);
      expect(await jobs.claim(f.scope), isNotNull);
    },
  );
  test(
    'pause invalidates only this attempt, recovery cannot unpause or delete upload obligations',
    () async {
      await f.seed(1);
      await f.observe(1, 'owed');
      await f.collect();
      final queue = await f.store.db.query('v3_source_queue');
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.acquireLease(
        'personal_sync',
        'unrelated-manual',
        const Duration(minutes: 1),
      );
      final personal = await f.store.leaseRow('personal_sync');
      await jobs.pause(f.scope);
      await jobs.request(f.scope, ShareUploadStartReason.recoverPending);
      expect(await jobs.claim(f.scope), isNull);
      expect(await jobs.nextDue(f.scope), isNull);
      expect(await jobs.isCurrent(attempt), isFalse);
      expect(await f.store.leaseRow('personal_sync'), personal);
      expect(await f.store.db.query('v3_source_queue'), queue);
      await jobs.request(f.scope, ShareUploadStartReason.resume);
      expect(await jobs.claim(f.scope), isNotNull);
    },
  );
  test(
    'checked checkpoint commits only with actual saved current grant journal and original tx',
    () async {
      await f.seed(1);
      await f.observe(1, 'saved');
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      final key = '${attempt.key}:collected:${f.id(1)}';
      final cp = jsonDecode((await f.store.meta(key))!) as Map;
      expect(cp['source_id'], f.id(1));
      expect(cp['journal_revision'], isA<int>());

      Future<LegacyProducerInventory> inspectProducer(
        Map<String, Object?>? replacement,
      ) => f.store.transaction((tx) async {
        final meta = await tx.query(
          'meta',
          where: 'key IN (?, ?)',
          whereArgs: [attempt.key, key],
        );
        return readLegacyProducerRows(
          tx,
          meta: {
            for (final row in meta) row['key'] as String: row['value'],
            if (replacement != null) key: jsonEncode(replacement),
          },
          tables: const [],
          knownMeta: (_) => false,
          leases: await readLegacyProducerLeases(tx),
          knownLease: (_) => true,
        );
      });

      final producer = await inspectProducer(null);
      expect(producer.sharedJournal, RecoveryIntakeReadStatus.present);
      expect(producer.recoveryHistory, RecoveryIntakeReadStatus.present);
      expect(producer.unclassified, RecoveryIntakeReadStatus.absent);
      final changed = await inspectProducer({
        ...cp.cast<String, Object?>(),
        'journal_revision': (cp['journal_revision'] as int) + 1,
      });
      expect(changed.sharedJournal, RecoveryIntakeReadStatus.malformed);
      await expectLater(
        f.store.transaction((tx) async {
          await jobs.checkedIn(tx, attempt, f.id(1));
          throw StateError('cut-before-commit');
        }),
        throwsStateError,
      );
      expect(jsonDecode((await f.store.meta(key))!), cp);
      await expectLater(
        f.store.transaction((tx) => jobs.checkedIn(tx, attempt, 'missing')),
        throwsFormatException,
      );
    },
  );
  test(
    'collection complete marker survives restart and does not fabricate receipt completion',
    () async {
      await jobs.request(
        f.scope,
        ShareUploadStartReason.existingConsentAfterUpdate,
      );
      final attempt = (await jobs.claim(f.scope))!;
      await jobs.finish(attempt, collectionComplete: true);
      final restarted = ShareFullSyncJobs(
        db: f.store.db,
        write: f.store.transaction,
        now: () => now,
      );
      final original = await restarted.read(f.scope);
      expect(original!['phase'], 'confirming');
      expect(await restarted.claim(f.scope), isNull);
      expect(
        await restarted.request(
          f.scope,
          ShareUploadStartReason.existingConsentAfterUpdate,
        ),
        original,
      );
      expect(await restarted.nextDue(f.scope), isNull);
      expect(await f.state.entries('ack:'), isEmpty);
      expect(await f.state.entries('receipt:'), isEmpty);
    },
  );
  test(
    'N/M/K read persisted sources and receipt proof; ACK-only and empty run cannot complete',
    () async {
      await f.seed(2);
      await f.observe(1, 'A');
      await f.observe(2, 'B');
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) async {
        await jobs.checkedIn(tx, attempt, f.id(1));
        await jobs.checkedIn(tx, attempt, f.id(2));
      });
      Future<ShareUploadProgress> snapshot() async => readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      var p = await snapshot();
      expect(
        [p.checkedReports, p.completedReports, p.pendingReports],
        [2, 0, 2],
      );
      await f.drainAll();
      p = await snapshot();
      expect(
        [p.checkedReports, p.completedReports, p.pendingReports],
        [2, 2, 0],
      );
      expect(p.isComplete, isFalse, reason: 'collection not finished');
      final receiptKey = (await f.state.entries('receipt:')).keys.first;
      final receipt = (await f.state.read(receiptKey))!;
      await f.state.remove(receiptKey);
      await jobs.finish(attempt, collectionComplete: true);
      p = await snapshot();
      expect(
        [p.checkedReports, p.completedReports, p.pendingReports],
        [2, 1, 1],
      );
      expect(p.phase, ShareUploadPhase.confirming);
      await f.state.write(receiptKey, receipt);
      p = await snapshot();
      expect(p.isComplete, isTrue);
      await f.state.write(receiptKey, {...receipt, 'state': 'superseded'});
      p = await snapshot();
      expect(p.pendingReports, 1);
      expect(p.isComplete, isFalse);
    },
  );
  test(
    'orphan checkpoint blocks completion without inventing N or hiding known K',
    () async {
      await f.seed(1);
      await f.observe(1, 'A');
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      await f.store.setMeta(
        '${attempt.key}:collected:lost',
        'corrupt-old-checkpoint',
      );
      await jobs.finish(attempt, collectionComplete: true);
      final p = await readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [1, 0, 1, 1],
      );
      expect(p.phase, ShareUploadPhase.blocked);
      expect(p.isComplete, isFalse);
    },
  );
  test(
    'a current completion pointer with lost original receipt stays K and explicit unconfirmed',
    () async {
      await f.seed(1);
      await f.observe(1, 'A');
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, f.id(1)));
      await jobs.finish(attempt, collectionComplete: true);
      await f.drainAll();
      f.context = {
        ...f.context,
        'connection_id': '77777777-7777-4777-8777-777777777777',
        'writer_epoch': 8,
      };
      await f.bind();
      expect((await f.collect()).inputs, isEmpty);
      final pointer = (await f.state.read(f.bridge.completionKey(f.id(1))))!;
      await f.state.remove(pointer['receipt_key'] as String);
      final p = await readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      expect(
        [
          p.checkedReports,
          p.completedReports,
          p.pendingReports,
          p.unconfirmedReports,
        ],
        [1, 0, 1, 1],
      );
      expect(p.phase, ShareUploadPhase.blocked);
      expect(p.waitReason, ShareUploadWaitReason.historicalEvidenceUnconfirmed);
      expect(f.server.sent, hasLength(1));
      expect(await f.state.read(f.bridge.completionKey(f.id(1))), pointer);
    },
  );
}
