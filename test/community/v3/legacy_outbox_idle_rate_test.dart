// D124 (U-C.local rate): the legacy scan must be skipped — no driver, unit or write — when it cannot change
// anything, and its DDL initialization must run once per process/connection.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';

void main() {
  const owner = '33333333-3333-4333-8333-333333333333';
  final dataset = 'a' * 64;
  final scope = LegacyScope(
    owner: owner,
    dataset: dataset,
    local: 'local',
    fingerprint: 'fp',
    binding: const {
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 1,
    },
  );
  late Directory dir;
  late CommunityStore store;
  late LegacyOutbox legacy;

  Future<void> open() async {
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    legacy = LegacyOutbox(
      sqlState: (tx, s) => SqlV3State(tx, s),
      db: store.db,
      scope: scope,
      current: (_) async => true,
      load: (_) async => const RawSnapshotLoad(RawSnapshotState.missing),
    );
  }

  Future<void> seedRow(int n) async {
    await store.db.insert('source_journal', {
      'event_id': 'journal$n',
      'project_namespace': 'ns',
      'local_dataset_id': 'local',
      'dataset_key': dataset,
      'source_report_id': 'source$n',
      'source_revision': n,
      'event_type': 'completed_observation',
      'captured_at': '2026-11-02T00:00:00Z',
      'capture_trigger': 'synthetic',
      'schema_version': 1,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': 'payload',
      'eligible': 1,
      'contributor_fingerprint': 'fp',
      'connection_id': scope.binding['connection_id'],
      'consent_grant_id': scope.binding['consent_grant_id'],
      'writer_epoch': 1,
      'personal_save_state': 'saved',
      'raw_event_json': jsonEncode({'raw': {}}),
    });
    await store.db.insert('outbox', {
      'event_id': 'journal$n',
      'state': 'dead_letter',
      'last_error_code': 'event_conflict',
      'enqueued_trigger': 'synthetic',
      'enqueued_at': '2026-11-02T00:00:00Z',
    });
  }

  Future<int> fullScan() async {
    await legacy.initialize();
    var n = 0;
    do {
      n = await legacy.scan();
    } while ((await store.db.query('legacy_outbox_scan')).single['complete'] != 1);
    return n;
  }

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('d124-legacy-');
    await open();
    LegacyOutbox.initializeRuns = 0;
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test('no outbox rows: never needed, even when forced', () async {
    expect(await LegacyOutbox.scanNeeded(store.db, scope), isFalse);
    expect(await LegacyOutbox.scanNeeded(store.db, scope, force: true), isFalse);
  });

  test('rows never scanned: needed; scanned and idle: not needed; new row / force / due waiting: needed', () async {
    await seedRow(1);
    expect(await LegacyOutbox.scanNeeded(store.db, scope), isTrue, reason: 'first scan');
    await fullScan();
    final scanRows = await store.db.query('legacy_outbox_scan');
    expect(scanRows.single['complete'], 1);
    // an hour of idle runs (one per minute): the pre-check never asks for a unit
    var asked = 0;
    for (var minute = 0; minute < 60; minute++) {
      if (await LegacyOutbox.scanNeeded(
        store.db,
        scope,
        now: DateTime.utc(2026, 11, 5).add(Duration(minutes: minute)),
      )) {
        asked++;
      }
    }
    expect(asked, 0, reason: 'idle scans open no driver/unit/write');
    expect(await LegacyOutbox.scanNeeded(store.db, scope, force: true), isTrue,
        reason: 'a run that settled something re-evaluates');
    await seedRow(2);
    expect(await LegacyOutbox.scanNeeded(store.db, scope), isTrue, reason: 'a new outbox row');
  });

  test('a waiting disposition that came due asks for a scan; a future one does not', () async {
    await seedRow(1);
    await fullScan();
    final now = DateTime.utc(2026, 11, 5);
    await store.db.insert('legacy_outbox_disposition', {
      'id': 'd1',
      'physical_id': 1,
      'fingerprint': 'f',
      'scan_scope': scope.stateScope,
      'decision': 'waiting',
      'version': 1,
      'retry_ms': now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      'value': '{}',
    });
    expect(await LegacyOutbox.scanNeeded(store.db, scope, now: now), isFalse);
    expect(await LegacyOutbox.scanNeeded(store.db, scope, now: now.add(const Duration(hours: 2))), isTrue);
  });

  test('a due TRANSFERRED retry asks for a scan exactly like a waiting one (core scan() retries both)', () async {
    await seedRow(1);
    await fullScan();
    final now = DateTime.utc(2026, 11, 5);
    Future<void> setDisposition(String decision, int retryMs) async {
      await store.db.delete('legacy_outbox_disposition');
      await store.db.insert('legacy_outbox_disposition', {
        'id': 'd1',
        'physical_id': 1,
        'fingerprint': 'f',
        'scan_scope': scope.stateScope,
        'decision': decision,
        'version': 1,
        'retry_ms': retryMs,
        'value': '{}',
      });
    }

    final future = now.add(const Duration(hours: 1)).millisecondsSinceEpoch;
    final due = now.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch;
    for (final decision in ['waiting', 'transferred']) {
      await setDisposition(decision, future);
      expect(await LegacyOutbox.scanNeeded(store.db, scope, now: now), isFalse, reason: '$decision not yet due');
      await setDisposition(decision, due);
      expect(await LegacyOutbox.scanNeeded(store.db, scope, now: now), isTrue, reason: '$decision due');
    }
    // terminal verdicts never ask for a scan on their own
    for (final decision in ['sealed', 'closed_stored', 'closed_unsent']) {
      await setDisposition(decision, due);
      expect(await LegacyOutbox.scanNeeded(store.db, scope, now: now), isFalse, reason: '$decision is terminal');
    }
  });

  test('initialization runs once per connection and again only when the schema vanished', () async {
    await legacy.initialize();
    expect(LegacyOutbox.initializeRuns, 1);
    for (var i = 0; i < 10; i++) {
      await legacy.initialize();
    }
    expect(LegacyOutbox.initializeRuns, 1, reason: 'idempotent DDL is not re-run');
    await store.db.execute('DROP TABLE legacy_outbox_deferred_scan');
    await legacy.initialize();
    expect(LegacyOutbox.initializeRuns, 2, reason: 'a changed schema is repaired');
    expect((await store.db.rawQuery("SELECT name FROM sqlite_master WHERE name='legacy_outbox_deferred_scan'")), isNotEmpty);
  });
}
