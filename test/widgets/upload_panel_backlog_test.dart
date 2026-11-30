import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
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

  for (final marker in ['quarantined', 'superseded', 'repair', 'blocked']) {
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
          ),
          (1, 0, 0, 1),
        );
      },
    );
  }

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
