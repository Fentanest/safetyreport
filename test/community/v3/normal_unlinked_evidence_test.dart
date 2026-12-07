import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show personalCaptureCommitKey;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent;
import 'package:safetyreport/community/capture/supplement_recapture.dart'
    show resyncRawObservationMismatches;
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/v3/capture_retry_policy.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../fake_account.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    f = NormalSourceFixture();
    await f.open();
    final previous = CommunityAuthService.instance;
    CommunityAuthService.instance = _Auth();
    addTearDown(() => CommunityAuthService.instance = previous);
    await f.seed(1);
  });
  tearDown(() => f.close());

  Future<NormalUploadBacklog> backlog() async => readNormalUploadBacklog(
    db: f.store.db,
    namespace: f.scope.projectNamespace,
    local: f.scope.localDatasetId,
    owner: f.scope.ownerId,
    context: f.context,
  );

  Future<Map<String, Object?>> journal(String id) async =>
      (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [id],
      )).single;

  Future<String> capture(
    String title, {
    String trigger = 'realtime',
    Map<String, Object?>? rawResult,
  }) async {
    await f.personal.update(
      'reports',
      {'신고명': title},
      where: 'ID=?',
      whereArgs: [f.id(1)],
    );
    return (await f.observe(
      1,
      'same raw text',
      trigger: trigger,
      rawResult: rawResult,
    )).eventId!;
  }

  Future<
    ({
      String journalId,
      String eventId,
      String itemId,
      Map<String, Object?> input,
    })
  >
  sendUnlinked({
    String trigger = 'realtime',
    String title = 'plain answer',
    Map<String, Object?>? rawResult,
  }) async {
    final journalId = await capture(
      title,
      trigger: trigger,
      rawResult: rawResult,
    );
    final drain = await f.collect();
    final itemId = drain.observations.single.itemId;
    final input = drain.inputs.single;
    final result = await f.send(drain, journalEvidence: (_) async => null);
    final eventId = result.settlements.single.eventId;
    final witness = await f.state.read('observation:$eventId');
    expect(witness, isNotNull);
    expect(witness!.containsKey('journal_event_id'), isFalse);
    return (
      journalId: journalId,
      eventId: eventId,
      itemId: itemId,
      input: input,
    );
  }

  /// Simulates an old observation whose journal now carries a comparison
  /// observation hash while the delivered head still may or may not.
  Future<String> promoteToClientObservation(
    ({
      String journalId,
      String eventId,
      String itemId,
      Map<String, Object?> input,
    })
    old, {
    bool headHasClientObservation = true,
  }) async {
    final row = await journal(old.journalId);
    final clientSha = v3Hash(
      (jsonDecode(row['payload_json'] as String) as Map)
          .cast<String, Object?>(),
    );
    await f.store.db.update(
      'source_journal',
      {
        'capture_trigger': fineEstimateResendTrigger,
        'payload_sha256': clientSha,
      },
      where: 'event_id=?',
      whereArgs: [old.journalId],
    );
    final linkKey = '${f.bridge.linkPrefix}${old.journalId}';
    final link = (await f.state.read(linkKey))!;
    await f.state.write(linkKey, {
      ...link,
      'capture_trigger': fineEstimateResendTrigger,
      'client_observation_sha256': clientSha,
    });
    if (headHasClientObservation) {
      final headKey = 'head:${f.id(1)}';
      final head = (await f.state.read(headKey))!;
      final event = (head['event'] as Map).cast<String, Object?>();
      await f.state.write(headKey, {
        ...head,
        'event': {...event, 'client_observation_sha256': clientSha},
      });
      final trackingKey = 'tracking:${old.eventId}';
      final tracking = (await f.state.read(trackingKey))!;
      final trackingEvent = (tracking['event'] as Map).cast<String, Object?>();
      await f.state.write(trackingKey, {
        ...tracking,
        'event': {...trackingEvent, 'client_observation_sha256': clientSha},
      });
    }
    return clientSha;
  }

  Future<void> expectFrozenCoherent() async {
    final snapshot = await inspectRecoveryFrozenSnapshot(f.store.db);
    expect(
      snapshot.disposition,
      RecoveryFrozenDisposition.coherent,
      reason: snapshot.issues.map((e) => e.code).join(','),
    );
  }

  group('capture retry policy', () {
    test('the shared constants keep one definition', () {
      expect(supplementRecaptureTrigger, 'supplement_recapture');
      expect(maxRecaptureAttempts, 5);
      expect(recoverablePendingTriggers, {
        'realtime',
        'rebuild',
        'sync',
        'reparse',
      });
      expect(
        recoverablePendingTriggersSql,
        "'realtime','rebuild','sync','reparse'",
      );
    });

    test('every listed reason classifies exactly once', () {
      for (final reason in transientCaptureRetryReasons) {
        expect(
          captureRetryClass(reason),
          CaptureRetryClass.transient,
          reason: reason,
        );
        expect(captureRetryBlocksDue(reason), isFalse, reason: reason);
      }
      for (final reason in recapturableCaptureRetryReasons) {
        expect(
          captureRetryClass(reason),
          CaptureRetryClass.recapturable,
          reason: reason,
        );
        expect(captureRetryBlocksDue(reason), isFalse, reason: reason);
        // The fold measurement showed compact rows can still be recaptured
        // when only supplemental fields changed.
        expect(
          captureRetryClass(reason, isCompact: true),
          CaptureRetryClass.recapturable,
          reason: '$reason compact',
        );
        expect(captureRetryBlocksDue(reason, isCompact: true), isFalse);
      }
      for (final reason in permanentCaptureRetryReasons) {
        expect(
          captureRetryClass(reason),
          CaptureRetryClass.permanent,
          reason: reason,
        );
        expect(captureRetryBlocksDue(reason), isTrue, reason: reason);
      }
      expect(
        captureRetryClass('compact_raw_mismatch'),
        CaptureRetryClass.permanent,
      );
      expect(
        captureRetryBlocksDue('compact_raw_mismatch', isCompact: true),
        isTrue,
      );
    });

    test('unknown reasons default to a safe temporary wait', () {
      expect(captureRetryClass(null), CaptureRetryClass.transient);
      expect(captureRetryClass(''), CaptureRetryClass.transient);
      expect(captureRetryClass('future_reason'), CaptureRetryClass.transient);
      expect(captureRetryBlocksDue('future_reason'), isFalse);
    });

    test(
      'recapture backoff doubles from fifteen minutes and caps at a day',
      () {
        expect(recaptureBackoff(1), const Duration(minutes: 15));
        expect(recaptureBackoff(2), const Duration(minutes: 30));
        expect(recaptureBackoff(3), const Duration(minutes: 60));
        expect(recaptureBackoff(4), const Duration(minutes: 120));
        expect(recaptureBackoff(99), const Duration(days: 1));
      },
    );
  });

  test(
    'recordRecaptureOutcome keeps required fields and stops at a newer revision',
    () async {
      final eventId = await capture('recapture source');
      final retryKey = '${f.bridge.retryPrefix}$eventId';
      expect(
        await f.bridge.recordRecaptureOutcome(
          f.id(1),
          eventId,
          'raw_observation_mismatch',
          f.now,
          recaptureAttempts: 1,
          lastError: 'first failure',
        ),
        isTrue,
      );
      final first = (await f.state.read(retryKey))!;
      expect(first['source_id'], f.id(1));
      expect(first['journal_event_id'], eventId);
      expect(first['retries'], isA<int>());
      expect(first['retries'] as int, greaterThanOrEqualTo(1));
      expect(first['next_retry_ms'], isA<int>());
      expect(first['reason'], 'raw_observation_mismatch');
      expect(first['recapture_attempts'], 1);
      expect(first['recapture_last_attempt_ms'], f.now.millisecondsSinceEpoch);
      expect(first['recapture_last_error'], 'first failure');

      final coherent = await inspectRecoveryFrozenSnapshot(f.store.db);
      expect(
        coherent.issues.where((e) => e.code.startsWith('capture_retry')),
        isEmpty,
        reason: coherent.issues.map((e) => e.code).join(','),
      );

      // A newer revision makes the old event stale: the writer is a no-op.
      final newer = await capture('recapture source newer');
      expect(
        await f.bridge.recordRecaptureOutcome(
          f.id(1),
          eventId,
          'recapture_failed_cap',
          f.now,
        ),
        isFalse,
      );
      final unchanged = (await f.state.read(retryKey))!;
      expect(unchanged['reason'], 'raw_observation_mismatch');
      expect(unchanged['journal_event_id'], eventId);

      expect(
        await f.bridge.recordRecaptureOutcome(
          f.id(1),
          newer,
          'recapture_failed_cap',
          f.now,
          recaptureAttempts: 2,
        ),
        isTrue,
      );
      final replaced = (await f.state.read('${f.bridge.retryPrefix}$newer'))!;
      expect(replaced['journal_event_id'], newer);
      expect(replaced['reason'], 'recapture_failed_cap');
      expect(replaced['recapture_attempts'], 2);
      // The stale entry keeps its own event id; only the current event is read.
      expect((await f.state.read(retryKey))!['journal_event_id'], eventId);
    },
  );

  test(
    'a control-free unlinked row completes from frozen evidence after a personal change',
    () async {
      final old = await sendUnlinked();
      // The personal copy moves after delivery. The frozen nine-fold chain is
      // checked first, so this row still completes with zero network.
      await f.personal.update(
        'reports',
        {'신고명': 'changed after delivery'},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      final due = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(due?.millisecondsSinceEpoch, f.now.millisecondsSinceEpoch);

      final drain = await f.collect();
      expect(drain.inputs, isEmpty);
      expect(f.server.sent, hasLength(1));
      final status = await backlog();
      expect((status.completed, status.pending), (1, 0));

      final link = (await f.state.read(
        '${f.bridge.linkPrefix}${old.journalId}',
      ))!;
      expect(link['unlinked_evidence_checked'], isTrue);
      expect(link['completion_key'], isNotNull);
      expect(link['wire_hash_checked'], isTrue);
    },
  );

  Future<void> expectRequeuedAndResent(
    ({
      String journalId,
      String eventId,
      String itemId,
      Map<String, Object?> input,
    })
    old,
  ) async {
    final before = await backlog();
    expect((before.completed, before.pending), (0, 1));

    final retry = await f.collect();
    expect(retry.inputs, hasLength(1));
    expect(retry.observations.single.itemId, isNot(old.itemId));

    final sent = await f.send(retry);
    final newEvent = sent.settlements.single.eventId;
    expect(newEvent, isNot(old.eventId));
    expect(
      await f.state.read('observation:$newEvent'),
      containsPair('journal_event_id', old.journalId),
    );
    expect(
      await f.state.read('observation:$newEvent'),
      contains('journal_revision'),
    );

    final after = await backlog();
    expect((after.completed, after.pending), (1, 0));
    expect(f.server.sent, hasLength(2));
  }

  Future<void> corruptHandoff(
    ({
      String journalId,
      String eventId,
      String itemId,
      Map<String, Object?> input,
    })
    old,
  ) async {
    final key = 'handoff:${old.eventId}:${v3Hash(f.queue.scope)}:${old.itemId}';
    final handoff = (await f.state.read(key))!;
    await f.state.write(key, {...handoff, 'identity': '0' * 64});
  }

  group('one broken link in the nine-fold evidence requeues and resends', () {
    test('a broken handoff', () async {
      final old = await sendUnlinked();
      await corruptHandoff(old);
      await expectRequeuedAndResent(old);
    });

    test('a broken acknowledgement', () async {
      final old = await sendUnlinked();
      final key = 'ack:${old.eventId}';
      final ack = (await f.state.read(key))!;
      final results = (ack['results'] as List).cast<Map>();
      await f.state.write(key, {
        ...ack,
        'results': [
          {...results.single, 'status': 'rejected'},
        ],
      });
      await expectRequeuedAndResent(old);
    });

    test('a changed tracking binding', () async {
      final old = await sendUnlinked();
      final key = 'tracking:${old.eventId}';
      final tracking = (await f.state.read(key))!;
      final binding = (tracking['binding'] as Map).cast<String, Object?>();
      await f.state.write(key, {
        ...tracking,
        'binding': {
          ...binding,
          'writer_epoch': (binding['writer_epoch'] as int) + 1,
        },
      });
      await expectRequeuedAndResent(old);
    });

    test('a changed settlement reference', () async {
      final old = await sendUnlinked();
      final key = 'settlement:${v3Hash(f.queue.scope)}:${old.itemId}';
      final settlement = (await f.state.read(key))!;
      await f.state.write(key, {
        ...settlement,
        'reference': 'tracking:${old.eventId}0',
      });
      await expectRequeuedAndResent(old);
    });

    test('a wire_hash_checked row is no longer skipped', () async {
      final old = await sendUnlinked();
      final linkKey = '${f.bridge.linkPrefix}${old.journalId}';
      final link = (await f.state.read(linkKey))!;
      await f.state.write(linkKey, {...link, 'wire_hash_checked': true});
      await corruptHandoff(old);
      await expectRequeuedAndResent(old);
    });

    test('a missing client observation hash on a resend', () async {
      final old = await sendUnlinked();
      await promoteToClientObservation(old, headHasClientObservation: false);
      await expectRequeuedAndResent(old);
    });
  });

  group('other normalCompletionReference call sites', () {
    test('raw backfill receipt accepts matching frozen evidence', () async {
      final old = await sendUnlinked();
      final backend = RawBackfillRuntimeBackend(
        f.store,
        () => true,
        slice: const Duration(minutes: 1),
        sharing: f.sharing,
        projectNamespaceOverride: f.scope.projectNamespace,
      );
      await backend.scope();
      expect(await backend.receipt(f.id(1), old.journalId), 'stored');
    });

    test('raw backfill receipt rejects one mismatched evidence', () async {
      final old = await sendUnlinked();
      await corruptHandoff(old);
      final backend = RawBackfillRuntimeBackend(
        f.store,
        () => true,
        slice: const Duration(minutes: 1),
        sharing: f.sharing,
        projectNamespaceOverride: f.scope.projectNamespace,
      );
      await backend.scope();
      expect(await backend.receipt(f.id(1), old.journalId), isNot('stored'));
    });

    test(
      'community rebuild reference shape accepts matching evidence',
      () async {
        final old = await sendUnlinked();
        final observation = (await readNormalObservation(
          f.store.db,
          f.scope,
          f.id(1),
        ))!;
        final reference = await normalCompletionReference(
          db: f.store.db,
          state: f.state,
          scope: f.scope,
          observation: observation,
        );
        expect(reference, isNotNull);
        expect(reference!['journal_event_id'], old.journalId);
      },
    );

    test('community rebuild reference shape rejects one mismatch', () async {
      final old = await sendUnlinked();
      await corruptHandoff(old);
      final observation = (await readNormalObservation(
        f.store.db,
        f.scope,
        f.id(1),
      ))!;
      final reference = await normalCompletionReference(
        db: f.store.db,
        state: f.state,
        scope: f.scope,
        observation: observation,
      );
      expect(reference, isNull);
    });

    test('fine estimate resend shape accepts matching evidence', () async {
      final old = await sendUnlinked();
      await promoteToClientObservation(old);
      final observation = (await readNormalObservation(
        f.store.db,
        f.scope,
        f.id(1),
      ))!;
      expect(observation.trigger, fineEstimateResendTrigger);
      expect(observation.clientObservationSha, isNotNull);
      final reference = await normalCompletionReference(
        db: f.store.db,
        state: f.state,
        scope: f.scope,
        observation: observation,
        requiredBinding: f.context,
        minimumJournalRevision: observation.revision,
      );
      expect(reference, isNotNull);
      expect(reference!['journal_event_id'], old.journalId);
    });

    test('fine estimate resend shape rejects a missing client hash', () async {
      final old = await sendUnlinked();
      await promoteToClientObservation(old, headHasClientObservation: false);
      final observation = (await readNormalObservation(
        f.store.db,
        f.scope,
        f.id(1),
      ))!;
      final reference = await normalCompletionReference(
        db: f.store.db,
        state: f.state,
        scope: f.scope,
        observation: observation,
        requiredBinding: f.context,
        minimumJournalRevision: observation.revision,
      );
      expect(reference, isNull);
      expect(old.eventId, isNotEmpty);
    });
  });

  test(
    'the new capture link marker still passes the frozen snapshot inspection',
    () async {
      final old = await sendUnlinked();
      final drain = await f.collect();
      expect(drain.inputs, isEmpty);
      final link = (await f.state.read(
        '${f.bridge.linkPrefix}${old.journalId}',
      ))!;
      expect(link['unlinked_evidence_checked'], isTrue);
      await expectFrozenCoherent();
    },
  );

  test('the upload event never reuses an unlinked head', () async {
    final old = await sendUnlinked();
    final revision = (await journal(old.journalId))['source_revision'];
    final evidence = {
      'journal_event_id': old.journalId,
      'journal_revision': revision,
      'raw_sha256': (old.input['raw'] as Map)['sha256'],
      'supplement_sha256': old.input['supplement_sha256'],
    };
    final upload = V3Upload(
      api: f.server,
      state: f.state,
      session: () async => IssuedUploadSession.fromJson({
        'protocol': 3,
        'purpose': 'upload',
        'session_id': f.sessionId,
        'key_id': '22222222-2222-4222-8222-222222222222',
        'account_id': f.scope.ownerId,
        'policy_version': null,
        'issued_at': f.now.toIso8601String(),
        'renew_after': f.now.add(const Duration(minutes: 50)).toIso8601String(),
        'expires_at': f.now.add(const Duration(hours: 1)).toIso8601String(),
        'upload_scope': wire.issued(overrides: f.context).scope.fields,
      }),
      sequence: (_) async => ++f.sequence,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
      current: () => f.source.current(),
      now: () => f.now,
      runId: () async => '11111111-1111-4111-8111-111111111111',
      // Deliberately omit `_lineage_changed`: only the unlinked-head guard can
      // stop a reuse of the old delivered event here.
      journalEvidence: (_) async => evidence,
    );
    final issued = await upload.event(
      old.input,
      binding: {
        for (final key in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          key: f.context[key],
      },
    );
    expect(issued['event_id'], isNot(old.eventId));
    final witness = await f.state.read('observation:${issued['event_id']}');
    expect(witness, containsPair('journal_event_id', old.journalId));
    expect(witness, contains('journal_revision'));
  });

  group('legacy compact control-character unlinked rows', () {
    Future<List<Map<String, Object?>>> rows(String sourceId) =>
        f.store.db.query(
          'source_journal',
          where: 'source_report_id=?',
          whereArgs: [sourceId],
          orderBy: 'source_revision DESC',
        );

    Future<void> compactRow(String journalId, {int? writerEpoch}) async {
      final current = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [journalId],
      )).single;
      final compact = compactRawEvent(current['raw_event_json'] as String)!;
      await f.store.db.update('source_journal', {
        'raw_event_json': compact,
        'ack_status': 'stored',
        'receipt_id': 'legacy-receipt',
        'acked_at': f.now.toIso8601String(),
        'writer_epoch': ?writerEpoch,
      }, where: 'event_id=?', whereArgs: [journalId]);
      if (writerEpoch != null) {
        // Model the original capture at the legacy epoch; the current binding
        // later moved on. The link keeps the evidence it was written with.
        final linkKey = '${f.bridge.linkPrefix}$journalId';
        final link = await f.state.read(linkKey);
        if (link != null) {
          await f.state.write(linkKey, {
            ...link,
            'original_binding': {
              ...(link['original_binding'] as Map).cast<String, Object?>(),
              'writer_epoch': writerEpoch,
            },
          });
        }
      }
    }

    Future<void> insertUnconfiguredAbove(
      Map<String, Object?> active,
    ) async {
      final revision = (active['source_revision'] as int) + 1;
      final row = <String, Object?>{
        ...active,
        'event_id': 'legacy-${active['event_id']}',
        'project_namespace': 'unconfigured',
        'source_revision': revision,
        'capture_trigger': 'raw_backfill',
        'blocked_reason': null,
      };
      await f.store.db.insert('source_journal', row);
      final next = int.tryParse(await f.store.meta('next_revision') ?? '1') ?? 1;
      if (next <= revision) await f.store.setMeta('next_revision', '${revision + 1}');
      await f.store.db.delete(
        'report_latest',
        where: 'source_report_id=?',
        whereArgs: [active['source_report_id']],
      );
      await f.store.db.insert('report_latest', {
        'local_dataset_id': row['local_dataset_id'],
        'source_report_id': row['source_report_id'],
        'event_id': row['event_id'],
        'payload_sha256': row['payload_sha256'],
        'eligible': row['eligible'],
        'source_generation': 0,
      });
    }

    Future<({String journalId, Map<String, Object?> latestActive})>
    arrangeCompact({required int? writerEpoch}) async {
      await f.personal.update(
        'reports',
        {'별점사유': '첫줄\n둘째줄', '별점': 4},
        where: 'ID=?',
        whereArgs: [f.id(1)],
      );
      final old = await sendUnlinked(
        title: 'control',
        rawResult: {'C_NOW': 10, 'answers': <Object?>[]},
      );
      // The fold's 37 rows have no personal commit witness (0/37).
      await f.personal.delete(
        'sync_meta',
        where: 'key=?',
        whereArgs: [personalCaptureCommitKey(f.id(1))],
      );
      await compactRow(old.journalId, writerEpoch: writerEpoch);
      final active = (await f.store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [old.journalId],
      )).single;
      await insertUnconfiguredAbove(active);
      final due = await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      );
      expect(due?.millisecondsSinceEpoch, f.now.millisecondsSinceEpoch);
      // No false completion is manufactured before the recapture (D541).
      expect(await f.state.read(f.bridge.completionKey(f.id(1))), isNull);
      return (journalId: old.journalId, latestActive: active);
    }

    Future<void> expectConverged(String journalId) async {
      final activeRows = (await rows(f.id(1)))
          .where((row) => row['project_namespace'] == f.scope.projectNamespace)
          .toList();
      expect(activeRows, hasLength(2));
      final latest = activeRows.first;
      expect(latest['capture_trigger'], supplementRecaptureTrigger);
      expect(latest['event_id'], isNot(journalId));
      final raw = jsonDecode(latest['raw_event_json'] as String) as Map;
      expect(raw['compact'], isNot(true));
      expect((raw['supplement'] as Map)['rating_cause'], '첫줄\n둘째줄');

      await f.collect();
      final drain = await f.collect();
      final sent = await f.send(drain);
      final newEvent = sent.settlements.single.eventId;
      final witness = await f.state.read('observation:$newEvent');
      expect(witness, containsPair('journal_event_id', latest['event_id']));
      expect(witness, contains('journal_revision'));

      final status = await backlog();
      expect(status.pending, 0);
      expect(status.cannotSend, 0);
      expect(
        await normalJournalNextDue(
          db: f.store.db,
          scope: f.scope,
          context: f.context,
          now: f.now,
        ),
        isNull,
      );
    }

    Future<int> resync() => resyncRawObservationMismatches(
      store: f.store,
      scope: f.scope,
      context: f.context,
      isRebuildBlocked: () async => false,
      recordOutcome: f.bridge.recordRecaptureOutcome,
      now: f.now,
    );

    test(
      '(a) an existing personal_snapshot_changed hold recovers',
      () async {
        final arranged = await arrangeCompact(writerEpoch: null);
        await f.state.write(
          '${f.bridge.retryPrefix}${arranged.journalId}',
          {
            'source_id': f.id(1),
            'journal_event_id': arranged.journalId,
            'retries': 1,
            'reason': 'personal_snapshot_changed',
            'next_retry_ms': f.now
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
          },
        );

        expect(await resync(), 1);
        await expectConverged(arranged.journalId);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      '(b) an upgrade with no hold wakes then recovers',
      () async {
        final arranged = await arrangeCompact(writerEpoch: 241);
        // The first link pass records the exact hold the woken run retries.
        await f.bridge.link(now: f.now);
        final hold = await f.state.read(
          '${f.bridge.retryPrefix}${arranged.journalId}',
        );
        expect(hold?['reason'], 'personal_snapshot_changed');

        expect(await resync(), 1);
        await expectConverged(arranged.journalId);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });

  test('a normally completed row never wakes the due scheduler', () async {
    await f.observe(1, 'normal complete', rawResult: {'C_NOW': 10});
    await f.drainAll();
    final row = (await f.store.db.query('source_journal')).single;
    final link = await f.state.read('${f.bridge.linkPrefix}${row['event_id']}');
    expect(link, isNotNull);
    expect(link!['completion_key'], isNull);
    expect(
      (await f.store.db.query('v3_source_queue')).single['delivery'],
      'delivered',
    );
    expect(await f.state.read('${f.bridge.retryPrefix}${row['event_id']}'),
        isNull);
    expect(
      await normalJournalNextDue(
        db: f.store.db,
        scope: f.scope,
        context: f.context,
        now: f.now,
      ),
      isNull,
    );
  });
}
