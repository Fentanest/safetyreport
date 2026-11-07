// Synthetic SQLite fixtures only; no account, device or server access.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/reshare.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'uploader_test.dart' as u;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    databaseFactory = databaseFactoryFfi;
    store = await u.openStore();
  });
  tearDown(() => u.closeStore(store));

  Future<String> report(String id) async {
    final result = await capture(
      u.adapter('수용'),
      scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
      sourceReportId: id,
      trigger: 'realtime',
      store: store,
    );
    await markPersonalSave(result.eventId!, true, store: store);
    return result.eventId!;
  }

  test(
    'latest report counts exclude old blocked revisions and foreign scopes without deleting evidence',
    () async {
      final saved = await report('saved');
      final original = (await store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [saved],
      )).single;
      await store.db.update(
        'source_journal',
        {'source_revision': 60},
        where: 'event_id=?',
        whereArgs: [saved],
      );
      for (var i = 0; i < 3; i++) {
        await store.db.insert('source_journal', {
          ...original,
          'event_id': 'old-$i',
          'source_revision': 50 + i,
        });
        await store.db.insert('outbox', {
          'event_id': 'old-$i',
          'state': 'blocked',
          'last_error_code': 'context_mismatch',
          'enqueued_trigger': 'realtime',
          'enqueued_at': 't',
        });
      }
      await store.raiseRevisionFloor(60);
      await store.db.update(
        'source_journal',
        {
          'ack_status': 'stored',
          'acked_at': '2026-11-06T01:00:00Z',
          'projection_status': 'parse_pending',
        },
        where: 'event_id=?',
        whereArgs: [saved],
      );
      await report('pending');
      final blocked = await report('blocked');
      await store.db.update(
        'outbox',
        {'state': 'blocked', 'last_error_code': 'context_mismatch'},
        where: 'event_id=?',
        whereArgs: [blocked],
      );
      for (final field in [
        'dataset_key',
        'contributor_fingerprint',
        'consent_grant_id',
        'local_dataset_id',
        'project_namespace',
      ]) {
        final id = await report(field);
        await store.db.update(
          'source_journal',
          {field: 'foreign'},
          where: 'event_id=?',
          whereArgs: [id],
        );
      }
      final before = await store.db.query('outbox');
      final uploader = u.makeUploader(
        store: store,
        gate: u.FakeGate(),
        tokens: u.FakeTokens(),
        httpClient: MockClient(
          (_) async => throw StateError('no network expected'),
        ),
      );
      final status = await uploader.uploadStatus();
      expect(status.pending, 1);
      expect(status.blocked, 1);
      expect(status.blockedReasons, {'context_mismatch': 1});
      expect(status.stored, 1);
      expect(status.lastCentralAckAt, '2026-11-06T01:00:00Z');
      expect(await store.db.query('outbox'), before);
    },
  );

  test(
    'multiple pending revisions count as one latest report, ACK is not a current failure',
    () async {
      final first = await report('one');
      final old = (await store.db.query('source_journal')).single;
      await store.db.insert('source_journal', {
        ...old,
        'event_id': 'new',
        'source_revision': 2,
      });
      await store.db.insert('outbox', {
        'event_id': 'new',
        'state': 'retry_wait',
        'enqueued_trigger': 'realtime',
        'enqueued_at': 't',
      });
      await store.db.update('report_latest', {'event_id': 'new'});
      final uploader = u.makeUploader(
        store: store,
        gate: u.FakeGate(),
        tokens: u.FakeTokens(),
        httpClient: MockClient(
          (_) async => throw StateError('no network expected'),
        ),
      );
      expect((await uploader.uploadStatus()).pending, 1);
      await store.db.update(
        'source_journal',
        {'ack_status': 'stored'},
        where: 'event_id=?',
        whereArgs: ['new'],
      );
      await store.db.update(
        'outbox',
        {'state': 'blocked'},
        where: 'event_id=?',
        whereArgs: [first],
      );
      final status = await uploader.uploadStatus();
      expect((status.pending, status.blocked), (0, 0));
    },
  );

  test(
    'diagnostic export rejection logs a cause without paths or exception text',
    () async {
      final target = File('${File(store.path).parent.path}/private-canary.db');
      await target.writeAsString('existing');
      final lines = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalPrint);
      await expectLater(
        store.exportDiagnostics(target.path),
        throwsFormatException,
      );
      expect(
        lines,
        contains(
          'SR_DB_EXPORT failed step=sharingRecords code=invalid_snapshot',
        ),
      );
      expect(lines.join(), isNot(contains(target.path)));
      expect(lines.join(), isNot(contains('private 파일')));
      expect(await target.readAsString(), 'existing');
    },
  );

  test(
    'status polling leaves hidden reshare counts idle; explicit API still works',
    () async {
      await report('candidate');
      expect(await reshareCandidates(store: store), 1);
      final uploader = u.makeUploader(
        store: store,
        gate: u.FakeGate(),
        tokens: u.FakeTokens(),
        httpClient: MockClient(
          (_) async => throw StateError('no network expected'),
        ),
      );
      for (var i = 0; i < 2; i++) {
        expect((await uploader.uploadStatus()).reshareCandidateCount, 0);
      }
      expect(await reshareCandidates(store: store), 1);
    },
  );

  test(
    'diagnostic snapshot includes WAL, all shared records and deletion markers; cannot restore as personal DB',
    () async {
      await report('synthetic-report');
      await store.setMeta('deletion_pending:synthetic', '{"state":"prepared"}');
      // Commit into WAL without checkpoint. The export must use SQLite, not File.copy.
      await store.db.execute('PRAGMA wal_autocheckpoint=0');
      await store.db.execute(
        'CREATE TABLE diagnostic_types (id INTEGER PRIMARY KEY, body TEXT, nullable TEXT, bytes BLOB)',
      );
      await store.db.insert('diagnostic_types', {
        'id': 1,
        'body': '합성\n자료',
        'nullable': null,
        'bytes': Uint8List.fromList([0, 1, 255]),
      });
      final target = '${File(store.path).parent.path}/sharing_records.db';
      final tables = await store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
      );
      final before = <String, List<Map<String, Object?>>>{
        for (final t in tables)
          t['name'] as String: await store.db.query(t['name'] as String),
      };
      await store.exportDiagnostics(target);
      final copy = await databaseFactoryFfi.openDatabase(
        target,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      for (final t in before.keys) {
        expect(
          await copy.query(t),
          before[t],
          reason: '$t complete value and type preservation',
        );
        expect(
          await store.db.query(t),
          before[t],
          reason: '$t source unchanged',
        );
      }
      expect(
        (await copy.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
      await copy.close();
      expect(await File('$target-wal').exists(), isFalse);
      expect(await LocalDbService.detectDbKind(target), 'unknown');
      final bytes = await File(target).readAsBytes();
      await expectLater(store.exportDiagnostics(target), throwsFormatException);
      expect(
        await File(target).readAsBytes(),
        bytes,
        reason: 'existing export never overwritten',
      );
      await expectLater(
        store.exportDiagnostics(store.path),
        throwsFormatException,
      );
      expect(await store.db.query('source_journal'), before['source_journal']);
    },
  );
}
