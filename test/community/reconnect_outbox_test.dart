import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';

import 'uploader_test.dart' as u;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  late Map<String, Object?> oldContext;
  late String originalId;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await u.openStore();
    oldContext = (await store.activeContext())!;
    final result = await capture(
      u.adapter('수용'),
      scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
      sourceReportId: 'report-1',
      trigger: 'realtime',
      store: store,
    );
    originalId = result.eventId!;
    await markPersonalSave(originalId, true, store: store);
    await store.db.update('outbox', {
      'event_id': originalId,
      'state': 'blocked',
      'last_error_code': 'writer_superseded',
      'enqueued_trigger': 'realtime',
      'enqueued_at': 't',
    });
    await store.db.update('source_journal', {
      'blocked_reason': 'blocked:writer_superseded',
    });
    await prepareReconnectOutbox(
      store,
      fingerprint: 'fp1',
      consentGrantId: oldContext['consent_grant_id'] as String,
      stored: oldContext,
      current: () {},
    );
  });
  tearDown(() => u.closeStore(store));

  Future<void> activate({Map<String, Object?> changes = const {}}) =>
      store.setContext({
        for (final field in contextFields) field: oldContext[field],
        'connection_id': 'new-connection',
        'writer_epoch': 4,
        ...changes,
      });
  Future<void> recover() => recoverReconnectedOutbox(store, current: () {});

  test(
    'durable intent survives reopening; original evidence preserved; recovery is idempotent',
    () async {
      await store.db.update('source_journal', {
        'raw_event_json': jsonEncode({
          'raw': {
            'body': 'synthetic retained raw',
            'sha256': 'synthetic-digest',
          },
          'supplement': {'observation': 'synthetic'},
        }),
      });
      final before = await store.db.query('source_journal');
      final box = await store.db.query('outbox');
      final path = store.path;
      await activate();
      await CommunityStore.closeForTest(path);
      store = await CommunityStore.open(
        path: path,
        factory: databaseFactoryFfi,
      );
      await recover();
      await recover();
      final after = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      expect(after, hasLength(2));
      expect(after.first, before.single);
      expect(after.last['connection_id'], 'new-connection');
      expect(after.last['writer_epoch'], 4);
      expect(after.last['payload_sha256'], before.single['payload_sha256']);
      expect(after.last['raw_event_json'], before.single['raw_event_json']);
      expect(after.last['captured_at'], before.single['captured_at']);
      expect(after.last['blocked_reason'], isNull);
      expect(
        (await store.db.query(
          'outbox',
          where: 'event_id=?',
          whereArgs: [originalId],
        )).single,
        box.single,
      );
      expect(await store.meta(reconnectOutboxKey), isNull);
    },
  );

  for (final (field, value) in [
    ('contributor_fingerprint', 'foreign'),
    ('dataset_key', 'different'),
    ('consent_grant_id', 'new-grant'),
  ]) {
    test('$field changes never resend old reports', () async {
      final before = await store.db.query('source_journal');
      await activate(changes: {field: value});
      await recover();
      expect(await store.db.query('source_journal'), before);
      expect(await store.meta(reconnectOutboxKey), isNull);
    });
  }

  for (final (reason, ack, saved) in [
    ('deleted_by_user', null, 'saved'),
    ('blocked:ownership_excluded', null, 'saved'),
    ('blocked:writer_superseded', 'accepted', 'saved'),
    ('blocked:writer_superseded', null, 'failed'),
  ]) {
    test('protected report is unchanged: $reason / $ack / $saved', () async {
      await store.db.update('source_journal', {
        'blocked_reason': reason,
        'ack_status': ack,
        'personal_save_state': saved,
      });
      final before = await store.db.query('source_journal');
      await activate();
      await recover();
      expect(await store.db.query('source_journal'), before);
    });
  }

  test(
    'pending latest report also resumes when status detects superseded before ingest',
    () async {
      await store.db.update('outbox', {
        'state': 'pending',
        'last_error_code': null,
      });
      await store.db.update('source_journal', {'blocked_reason': null});
      await activate();
      await recover();
      expect(await store.db.query('source_journal'), hasLength(2));
    },
  );

  test('sticky-v3 legacy evidence stays sealed during reconnect', () async {
    await store.setMeta(
      'v3_activation:owner/ds1',
      jsonEncode({'contributor_fingerprint': 'fp1'}),
    );
    final before = await store.db.query('source_journal');
    await activate();
    await recover();
    expect(await store.db.query('source_journal'), before);
    expect(await store.meta(reconnectOutboxKey), isNull);
  });

  test('scope change rolls back recovery and retains durable intent', () async {
    await activate();
    final before = await store.db.query('source_journal');
    var calls = 0;
    await expectLater(
      recoverReconnectedOutbox(
        store,
        current: () {
          if (++calls > 1) throw StateError('auth changed');
        },
      ),
      throwsStateError,
    );
    expect(await store.db.query('source_journal'), before);
    expect(await store.meta(reconnectOutboxKey), isNotNull);
    await recover();
    expect(await store.db.query('source_journal'), hasLength(2));
  });
}
