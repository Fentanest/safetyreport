import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/ownership_pending.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:sqflite_common/sqflite.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show databaseFactoryFfi;

import '../community/v3/normal_source_fixture.dart';
import '../community/v3/panel_backlog_fixture.dart';
import '../support/pump_until.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture fixture;
  var selectCount = 0;

  setUp(() async {
    fixture = NormalSourceFixture()
      ..communityFactory = DatabaseStorage.decorateFactory(
        databaseFactoryFfi,
        // ignore: experimental_member_use
        (factory) => SqfliteDatabaseFactoryLogger(
          factory,
          options: SqfliteLoggerOptions(
            type: SqfliteDatabaseFactoryLoggerType.all,
            log: (event) {
              if (event is SqfliteLoggerSqlEvent &&
                  (event.sql.trimLeft().startsWith('SELECT') ||
                      event.sql.trimLeft().startsWith('WITH'))) {
                selectCount++;
              }
            },
          ),
        ),
      );
    await fixture.open();
  });
  tearDown(() => fixture.close());

  Future<NormalUploadBacklog> read(DatabaseExecutor db) =>
      readNormalUploadBacklog(
        db: db,
        namespace: fixture.scope.projectNamespace,
        local: fixture.scope.localDatasetId,
        context: fixture.context,
        owner: fixture.scope.ownerId,
      );

  String retryKey(String eventId) => '${fixture.bridge.retryPrefix}$eventId';

  var revisionSeq = 100;

  Future<Map<String, Object?>> insertJournal({
    required String eventId,
    required String sourceId,
    String saveState = 'saved',
    String trigger = 'realtime',
    bool compact = false,
    bool includeRaw = true,
    String? blockedReason,
    int? revision,
  }) async {
    final rev = revision ?? ++revisionSeq;
    final rawSha = 'a' * 64;
    final row = <String, Object?>{
      'event_id': eventId,
      'project_namespace': fixture.scope.projectNamespace,
      'local_dataset_id': fixture.scope.localDatasetId,
      ...fixture.context,
      'source_report_id': sourceId,
      'source_revision': rev,
      'event_type': 'upsert',
      'captured_at': '2026-11-21T12:00:00.000Z',
      'capture_trigger': trigger,
      'schema_version': 3,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': rawSha,
      'raw_event_json': includeRaw
          ? jsonEncode({
              'compact': compact,
              'raw': {
                'sha256': rawSha,
                if (!compact) ...{
                  'fetched_at': '2026-11-21T12:00:00.000Z',
                  'source': 'crawl',
                },
              },
              'supplement_sha256': 'b' * 64,
            })
          : null,
      'eligible': 1,
      'personal_save_state': saveState,
      'blocked_reason': blockedReason,
    }..remove('policy_version');
    await fixture.store.db.insert('source_journal', row);
    return row;
  }

  Future<void> writeRetry(
    String eventId,
    String sourceId,
    String reason, {
    required int nextRetryMs,
  }) => fixture.state.write(retryKey(eventId), {
    'source_id': sourceId,
    'journal_event_id': eventId,
    'retries': 1,
    'reason': reason,
    'next_retry_ms': nextRetryMs,
  });

  test(
    '3,000 mixed journal rows keep the status counts and a page-size SQL budget',
    () async {
      await seedPanelBacklog(fixture, 300);
      selectCount = 0;
      final small = await read(fixture.store.db);
      final smallReads = selectCount;
      expect(small.owed, 300);
      expect(small.pending, 100);

      await seedPanelBacklog(fixture, 2700, offset: 300);
      selectCount = 0;
      final large = await read(fixture.store.db);
      expect(large.owed, 3000);
      expect(large.completed, 1000);
      expect(large.published, 500);
      expect(large.blocked, 500);
      expect(large.awaitingPersonalSave, 500);
      expect(large.unconfirmed, 500);
      expect(large.pending, 1000);
      expect(large.oldest, '2026-11-20T12:00:00.000Z');
      // ignore: avoid_print
      print('[PANEL-SQL] 300 rows=$smallReads, 3000 rows=$selectCount');
      expect(smallReads, lessThanOrEqualTo(10));
      expect(selectCount, lessThanOrEqualTo(62));
      expect(selectCount, lessThan(smallReads * 8));
    },
  );

  test(
    'batched lineage keeps the saved origin, intervening change and exact pointer rules',
    () async {
      await seedPanelBacklog(fixture, 6);
      final db = fixture.store.db;
      for (var i = 0; i < 2; i++) {
        final origin = (await db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: ['panel-journal-$i'],
        )).single;
        await db.insert('source_journal', {
          ...origin,
          'event_id': 'intervening-$i',
          'source_revision': 10100 + i,
          'personal_save_state': i == 0 ? 'saved' : 'failed',
          'raw_event_json': jsonEncode({
            'compact': true,
            'raw': {'sha256': 'c' * 64},
            'supplement_sha256': 'b' * 64,
          }),
        });
        await db.insert('source_journal', {
          ...origin,
          'event_id': 'latest-$i',
          'source_revision': 10200 + i,
        });
      }
      final before = await read(db);
      expect(
        before.completed,
        1,
        reason: 'a failed personal save cannot break lineage',
      );
      expect(
        before.published,
        0,
        reason: 'a saved A→B→A invalidates the old published receipt',
      );
      expect(
        before.unconfirmed,
        1,
        reason: 'only the exact superseded observation',
      );
      expect(before.pending, 3);

      await fixture.state.write(fixture.bridge.completionKey('panel-00000'), {
        'journal_event_id': 'latest-0',
        'journal_revision': 10200,
        'raw_sha256': 'a' * 64,
        'supplement_sha256': 'b' * 64,
      });
      final after = await read(db);
      expect(after.completed, 1);
      expect(after.unconfirmed, 2);
      expect(after.pending, 2);
    },
  );

  for (final (marker, cannotSend) in [
    ('quarantined', 1),
    ('superseded', 0),
    ('repair', 0),
    ('blocked', 1),
  ]) {
    test(
      'the batched panel keeps the $marker marker ahead of a receipt',
      () async {
        await seedPanelBacklog(fixture, 2);
        await fixture.state.write('$marker:panel-event-0', {'fixture': true});
        final status = await read(fixture.store.db);
        expect(
          (
            status.completed,
            status.published,
            status.unconfirmed,
            status.pending,
            status.cannotSend,
          ),
          (1, 0, 0, 1 - cannotSend, cannotSend),
        );
      },
    );
  }

  group('D540 cannotSend split', () {
    test('transient and recapturable retries stay in pending', () async {
      const cases = <(String, bool)>[
        ('unavailable', false),
        ('personal_raw_unavailable', false),
        ('original_ack_unconfirmed', false),
        ('raw_hash_changed_refetch', false),
        ('raw_observation_mismatch', false),
        ('personal_snapshot_changed', false),
        // D528: 비완료 관측을 영구 보류로 남긴 옛 사유도 이제 재캡처 대상이다.
        ('ineligible_current_status', false),
        // Compaction no longer turns a recapture target into a non-send.
        ('raw_observation_mismatch', true),
        ('personal_snapshot_changed', true),
        ('ineligible_current_status', true),
      ];
      final nextRetry = fixture.now
          .add(const Duration(minutes: 15))
          .millisecondsSinceEpoch;
      for (var i = 0; i < cases.length; i++) {
        final (reason, compact) = cases[i];
        final event = 'transient-event-$i', source = 'transient-source-$i';
        await insertJournal(eventId: event, sourceId: source, compact: compact);
        await writeRetry(event, source, reason, nextRetryMs: nextRetry);
        final b = await read(fixture.store.db);
        expect(b.pending, i + 1, reason: '$reason compact=$compact');
        expect(b.cannotSend, 0, reason: '$reason compact=$compact');
        expect(b.oldest, isNotNull);
      }
    });

    test('permanent capture retries are cannotSend, not pending', () async {
      const cases = <(String, bool)>[
        ('personal_raw_missing', false),
        ('personal_raw_corrupt', false),
        ('personal_raw_unsupported', false),
        ('recapture_failed_cap', false),
        ('compact_raw_mismatch', false),
        ('compact_raw_mismatch', true),
      ];
      final nextRetry = fixture.now
          .add(const Duration(minutes: 15))
          .millisecondsSinceEpoch;
      for (var i = 0; i < cases.length; i++) {
        final (reason, compact) = cases[i];
        final event = 'permanent-event-$i', source = 'permanent-source-$i';
        await insertJournal(eventId: event, sourceId: source, compact: compact);
        await writeRetry(event, source, reason, nextRetryMs: nextRetry);
        final b = await read(fixture.store.db);
        expect(b.pending, 0, reason: '$reason compact=$compact');
        expect(b.cannotSend, i + 1, reason: '$reason compact=$compact');
        expect(b.oldest, isNull, reason: '$reason compact=$compact');
      }
    });

    test(
      'failed save and an unrecoverable pending trigger are cannotSend',
      () async {
        await insertJournal(
          eventId: 'failed-event',
          sourceId: 'failed-source',
          saveState: 'failed',
        );
        await insertJournal(
          eventId: 'manual-event',
          sourceId: 'manual-source',
          saveState: 'pending',
          trigger: 'manual',
        );
        final b = await read(fixture.store.db);
        expect(b.owed, 2);
        expect(b.pending, 0);
        expect(b.cannotSend, 2);
        expect(b.awaitingPersonalSave, 0);
      },
    );

    // A saved row whose raw event body is still missing is not a V3 non-send.
    // It is the legacy V1 durable obligation that raw backfill must complete,
    // so it stays pending (and keeps its waiting time) until backfill catches up.
    test('a saved row awaiting raw backfill stays a pending obligation', () async {
      await insertJournal(
        eventId: 'noraw-event',
        sourceId: 'noraw-source',
        includeRaw: false,
      );
      final b = await read(fixture.store.db);
      expect(b.owed, 1);
      expect(b.pending, 1);
      expect(b.cannotSend, 0);
      expect(b.oldest, isNotNull);
    });

    test('a missing raw that is blocked as raw_required counts as blocked', () async {
      await insertJournal(
        eventId: 'raw-required-event',
        sourceId: 'raw-required-source',
        includeRaw: false,
        blockedReason: 'raw_required',
      );
      final b = await read(fixture.store.db);
      expect(b.blocked, 1);
      expect(b.pending, 0);
      expect(b.cannotSend, 0);
    });

    test('a missing raw with a permanent capture retry is cannotSend', () async {
      await insertJournal(
        eventId: 'noraw-permanent-event',
        sourceId: 'noraw-permanent-source',
        includeRaw: false,
      );
      await writeRetry(
        'noraw-permanent-event',
        'noraw-permanent-source',
        'personal_raw_missing',
        nextRetryMs: fixture.now
            .add(const Duration(minutes: 15))
            .millisecondsSinceEpoch,
      );
      final b = await read(fixture.store.db);
      expect(b.pending, 0);
      expect(b.cannotSend, 1);
    });

    test('a recoverable pending trigger still counts as waiting', () async {
      await insertJournal(
        eventId: 'sync-event',
        sourceId: 'sync-source',
        saveState: 'pending',
        trigger: 'sync',
      );
      final b = await read(fixture.store.db);
      expect(b.owed, 1);
      expect(b.pending, 1);
      expect(b.awaitingPersonalSave, 1);
      expect(b.cannotSend, 0);
    });

    for (final state in [
      'missing',
      'corrupt',
      'unsupported',
      'raw_too_large',
    ]) {
      test('a linked queue row in $state is cannotSend', () async {
        final row = await insertJournal(
          eventId: 'link-event-$state',
          sourceId: 'link-source-$state',
        );
        final itemId = 'link-item-$state', queueScope = fixture.queue.scope;
        await fixture.state.write(
          'capture_link:$queueScope:${row['event_id']}',
          {
            'queue_item_id': itemId,
            'scope': normalObligationScope(fixture.scope),
          },
        );
        await fixture.store.db.insert('v3_source_queue', {
          'scope': queueScope,
          'item_id': itemId,
          'source_id': row['source_report_id'],
          'identity': 'fixture',
          'source_state': state,
          'delivery': 'pending',
        });
        final b = await read(fixture.store.db);
        expect(b.pending, 0, reason: state);
        expect(b.cannotSend, 1, reason: state);
      });
    }

    test('a linked ready queue row stays pending', () async {
      final row = await insertJournal(
        eventId: 'ready-link-event',
        sourceId: 'ready-link-source',
      );
      final itemId = 'ready-link-item', queueScope = fixture.queue.scope;
      await fixture.state.write('capture_link:$queueScope:${row['event_id']}', {
        'queue_item_id': itemId,
        'scope': normalObligationScope(fixture.scope),
      });
      await fixture.store.db.insert('v3_source_queue', {
        'scope': queueScope,
        'item_id': itemId,
        'source_id': row['source_report_id'],
        'identity': 'fixture',
        'source_state': 'ready',
        'delivery': 'pending',
      });
      final b = await read(fixture.store.db);
      expect(b.pending, 1);
      expect(b.cannotSend, 0);
    });

    test('a quarantined current head is cannotSend', () async {
      final row = await insertJournal(
        eventId: 'quarantine-event',
        sourceId: 'quarantine-source',
      );
      final eventId = row['event_id'] as String,
          revision = row['source_revision'] as int;
      await fixture.state.write('head:quarantine-source', {
        'revision': 1,
        'event': {
          'event_id': eventId,
          'source_report_id': 'quarantine-source',
          'source_revision': 1,
          'raw': {'sha256': 'a' * 64},
          'supplement_sha256': 'b' * 64,
        },
      });
      await fixture.state.write('observation:$eventId', {
        'journal_event_id': eventId,
        'journal_revision': revision,
        'raw_sha256': 'a' * 64,
        'supplement_sha256': 'b' * 64,
        'source_revision': 1,
      });
      await fixture.state.write('quarantined:$eventId', {'fixture': true});
      final b = await read(fixture.store.db);
      expect(b.pending, 0);
      expect(b.cannotSend, 1);
    });

    test(
      'an older quarantined head with a new revision stays pending',
      () async {
        await insertJournal(
          eventId: 'old-head-event',
          sourceId: 'replaced-source',
          revision: 1,
        );
        final latest = await insertJournal(
          eventId: 'new-head-event',
          sourceId: 'replaced-source',
          revision: 2,
        );
        await fixture.state.write('head:replaced-source', {
          'revision': 1,
          'event': {
            'event_id': 'old-head-event',
            'source_report_id': 'replaced-source',
            'source_revision': 1,
            'raw': {'sha256': 'c' * 64},
            'supplement_sha256': 'b' * 64,
          },
        });
        await fixture.state.write('observation:old-head-event', {
          'journal_event_id': 'old-head-event',
          'journal_revision': 1,
          'raw_sha256': 'c' * 64,
          'supplement_sha256': 'b' * 64,
          'source_revision': 1,
        });
        await fixture.state.write('quarantined:old-head-event', {
          'fixture': true,
        });
        final b = await read(fixture.store.db);
        expect(latest['source_revision'], 2);
        expect(b.owed, 1);
        expect(b.pending, 1);
        expect(b.cannotSend, 0);
      },
    );

    test('normalJournalNextDue excludes only permanent retries', () async {
      final now = fixture.now;
      final transientAt = now
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final recaptureAt = now
          .add(const Duration(hours: 2))
          .millisecondsSinceEpoch;
      final compactRecaptureAt = now
          .add(const Duration(hours: 3))
          .millisecondsSinceEpoch;
      final permanentAt = now
          .add(const Duration(minutes: 1))
          .millisecondsSinceEpoch;
      final compactMismatchAt = now
          .add(const Duration(minutes: 2))
          .millisecondsSinceEpoch;
      await insertJournal(
        eventId: 'due-transient',
        sourceId: 'due-transient-source',
      );
      await writeRetry(
        'due-transient',
        'due-transient-source',
        'unavailable',
        nextRetryMs: transientAt,
      );
      await insertJournal(
        eventId: 'due-recapture',
        sourceId: 'due-recapture-source',
      );
      await writeRetry(
        'due-recapture',
        'due-recapture-source',
        'raw_observation_mismatch',
        nextRetryMs: recaptureAt,
      );
      // A compact recapture target is still included in the due wake.
      await insertJournal(
        eventId: 'due-compact-recapture',
        sourceId: 'due-compact-recapture-source',
        compact: true,
      );
      await writeRetry(
        'due-compact-recapture',
        'due-compact-recapture-source',
        'raw_observation_mismatch',
        nextRetryMs: compactRecaptureAt,
      );
      await insertJournal(
        eventId: 'due-permanent',
        sourceId: 'due-permanent-source',
      );
      await writeRetry(
        'due-permanent',
        'due-permanent-source',
        'personal_raw_missing',
        nextRetryMs: permanentAt,
      );
      await insertJournal(
        eventId: 'due-compact-mismatch',
        sourceId: 'due-compact-mismatch-source',
        compact: true,
      );
      await writeRetry(
        'due-compact-mismatch',
        'due-compact-mismatch-source',
        'compact_raw_mismatch',
        nextRetryMs: compactMismatchAt,
      );

      final due = await normalJournalNextDue(
        db: fixture.store.db,
        scope: fixture.scope,
        context: fixture.context,
        now: now,
      );
      // Part 2A activates an immediate due for untried recapturable rows
      // (including compact). The earliest due is therefore `now`, while the
      // permanent rows still contribute nothing.
      expect(
        due,
        DateTime.fromMillisecondsSinceEpoch(
          now.millisecondsSinceEpoch,
          isUtc: true,
        ),
      );
    });

    test('a permanent-only retry set has no next due', () async {
      await insertJournal(
        eventId: 'only-permanent',
        sourceId: 'only-permanent-source',
      );
      await writeRetry(
        'only-permanent',
        'only-permanent-source',
        'personal_raw_missing',
        nextRetryMs: fixture.now
            .add(const Duration(days: 3))
            .millisecondsSinceEpoch,
      );
      expect(
        await normalJournalNextDue(
          db: fixture.store.db,
          scope: fixture.scope,
          context: fixture.context,
          now: fixture.now,
        ),
        isNull,
      );
    });

    test('an unreadable retry witness does not break the due read', () async {
      await insertJournal(eventId: 'bad-json', sourceId: 'bad-json-source');
      await fixture.store.db.insert('v3_client_state', {
        'scope': fixture.state.scope,
        'key': retryKey('bad-json'),
        'value': '{not-json',
      });
      final due = await normalJournalNextDue(
        db: fixture.store.db,
        scope: fixture.scope,
        context: fixture.context,
        now: fixture.now,
      );
      expect(due, isNotNull);
    });
  });

  const originalEvent = 'panel-event-0';
  const originalSource = 'panel-00000';
  Future<Map<String, Object?>> originalBody() async {
    final head = (await fixture.state.read('head:$originalSource'))!;
    return {
      'protocol': 3,
      'contract': 'community-ingest-v3',
      'purpose': 'upload',
      'request_id': 'synthetic-original-request',
      'account_id': fixture.scope.ownerId,
      'dataset_key': fixture.scope.datasetKey,
      for (final key in ['connection_id', 'consent_grant_id', 'writer_epoch'])
        key: fixture.context[key],
      'events': [head['event']],
    };
  }

  for (final renewal in [false, true]) {
    test(
      'the batched panel counts a recovered receipt using ${renewal ? 'renewal' : 'batch'}',
      () async {
        await seedPanelBacklog(fixture, 1);
        final body = await originalBody();
        final identity = v3WriteIdentity(originalEvent, body)!;
        final receipt = (await fixture.state.read('receipt:$originalEvent'))!;
        await fixture.state.remove('tracking:$originalEvent');
        await fixture.state.remove('receipt:$originalEvent');
        if (renewal) {
          await fixture.state.write('renewal:$originalEvent', {
            'code': 'ownership_refresh_required',
            'body': body,
          });
          await fixture.state.write(
            '$v3OwnershipUnconfirmed$originalEvent',
            await v3OwnershipMarker(fixture.state, originalEvent, identity),
          );
        } else {
          await fixture.state.write('batch:$originalEvent', body);
        }
        await fixture.state.write('binding_recovery:$originalEvent', {
          ...identity,
          'binding': {
            for (final key in [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ])
              key: body[key],
          },
          'event': {
            'event_id': originalEvent,
            'source_report_id': originalSource,
            'source_revision': 1,
            'raw_sha256': identity['raw_sha256'],
            'supplement_sha256': identity['supplement_sha256'],
          },
          'receipt': receipt,
        });
        final status = await read(fixture.store.db);
        expect(
          (
            status.completed,
            status.published,
            status.unconfirmed,
            status.pending,
          ),
          (1, 1, 0, 0),
        );
      },
    );
  }

  test(
    'the batched panel counts an ownership hold as needing confirmation',
    () async {
      await seedPanelBacklog(fixture, 1);
      final body = await originalBody();
      final witness = (await fixture.state.read('observation:$originalEvent'))!;
      await fixture.state.write('observation:$originalEvent', {
        ...witness,
        'source_report_id': originalSource,
      });
      await fixture.state.remove('tracking:$originalEvent');
      await fixture.state.remove('receipt:$originalEvent');
      await fixture.state.write('renewal:$originalEvent', {
        'code': 'ownership_refresh_required',
        'body': body,
      });
      await fixture.state.write(
        '$v3OwnershipUnconfirmed$originalEvent',
        await v3OwnershipMarker(
          fixture.state,
          originalEvent,
          v3WriteIdentity(originalEvent, body)!,
          awaitingRenewal: true,
        ),
      );
      final status = await read(fixture.store.db);
      expect(
        (
          status.completed,
          status.published,
          status.unconfirmed,
          status.pending,
        ),
        (0, 0, 1, 0),
      );
    },
  );

  test(
    'the writer accepts only a saved original observation for completion',
    () async {
      await seedPanelBacklog(fixture, 1);
      final db = fixture.store.db;
      final origin = (await db.query('source_journal')).single;
      await db.insert('source_journal', {
        ...origin,
        'event_id': 'saved-latest',
        'source_revision': 10010,
      });
      final latest = (await readNormalObservation(
        db,
        fixture.scope,
        originalSource,
      ))!;
      expect(latest.eventId, 'saved-latest');
      Future<Map<String, Object?>?> reference() => normalCompletionReference(
        db: db,
        state: fixture.state,
        scope: fixture.scope,
        observation: latest,
      );
      expect((await reference())?['origin_event_id'], originalEvent);
      for (final state in ['pending', 'failed']) {
        await db.update(
          'source_journal',
          {'personal_save_state': state},
          where: 'event_id=?',
          whereArgs: [origin['event_id']],
        );
        expect(
          await reference(),
          isNull,
          reason: 'the original journal row is $state',
        );
      }
    },
  );

  testWidgets(
    'marker changes and replacement panels coalesce 3,000-row reads',
    (tester) async {
      late Zone real;
      await tester.runAsync(() async {
        real = Zone.current;
        await seedPanelBacklog(fixture, 3000);
      });
      final entered = Completer<void>(), release = Completer<void>();
      final enteredSecond = Completer<void>(),
          releaseSecond = Completer<void>();
      final thirdDone = Completer<void>();
      var calls = 0, inFlight = 0, peak = 0;
      var disposing = false;
      Future<CommunityPanelData> load({
        CommunityServerUploadClient? serverClient,
      }) {
        final call = ++calls;
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        return real.run(() async {
          try {
            final data = await fixture.store.db.transaction((tx) async {
              if (call == 1) {
                entered.complete();
                await release.future;
              }
              if (call == 2) {
                enteredSecond.complete();
                await releaseSecond.future;
              }
              if (disposing && call != 1) return null;
              return read(tx);
            });
            return CommunityPanelData(
              clientMode: false,
              pending: data?.pending ?? 0,
            );
          } finally {
            inFlight--;
            if (call == 3) thirdDone.complete();
          }
        });
      }

      Widget panel(String key) => MaterialApp(
        home: Scaffold(
          body: CommunityUploadPanelHost(
            key: ValueKey(key),
            sharing: const UploadPanelSharingUnavailable(),
            loader: load,
          ),
        ),
      );
      try {
        await tester.pumpWidget(panel('first'));
        await pumpUntil(
          tester,
          () => entered.isCompleted,
          reason: 'first SQL read entered',
        );
        for (var i = 0; i < 5; i++) {
          RawBackfillRuntime.changed.value++;
          await tester.pump(const Duration(seconds: 2));
        }
        expect(calls, 1);
        expect(peak, 1);
        real.run(release.complete);
        await pumpUntil(
          tester,
          () => inFlight == 0,
          reason: 'first SQL read finished',
        );
        expect(calls, 1);
        await tester.pump(const Duration(seconds: 1));
        await pumpUntil(
          tester,
          () => enteredSecond.isCompleted,
          reason: 'one coalesced SQL read entered',
        );
        expect(
          calls,
          2,
          reason: 'all the marker changes request one follow-up',
        );
        await tester.pumpWidget(panel('replacement'));
        expect(calls, 2, reason: 'the old panel still owns its SQLite read');
        real.run(releaseSecond.complete);
        await pumpUntil(
          tester,
          () => thirdDone.isCompleted,
          reason: 'replacement SQL read finished',
        );
        expect(calls, 3);
        expect(peak, 1);
        expect(find.byType(CommunityUploadPanel), findsOneWidget);
      } finally {
        disposing = true;
        if (!release.isCompleted) real.run(release.complete);
        if (!releaseSecond.isCompleted) real.run(releaseSecond.complete);
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpUntil(
          tester,
          () => inFlight == 0,
          reason: 'all panel reads settled',
        );
      }
    },
  );
}
