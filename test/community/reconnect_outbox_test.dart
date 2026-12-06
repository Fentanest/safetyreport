import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';

import 'temp_store_cleanup.dart';
import 'uploader_test.dart' as u;
import 'package:safetyreport/community/capture/server_completed.dart'
    show beginDeletion;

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
  Future<void> recover() =>
      recoverReconnectedOutbox(store, projectNamespace: u.kNs, current: () {});

  Future<void> mismatch({String? connection}) async {
    await store.db.update('source_journal', {
      'blocked_reason': null,
      'connection_id': ?connection,
    });
    await store.db.update('outbox', {
      'state': 'blocked',
      'last_error_code': 'context_mismatch',
    });
  }

  test(
    'context mismatch from an earlier connection recovers once, preserving source evidence',
    () async {
      await mismatch(connection: 'even-older-connection');
      final before = (await store.db.query('source_journal')).single;
      await activate();
      await recover();
      await prepareReconnectOutbox(
        store,
        fingerprint: 'fp1',
        consentGrantId: oldContext['consent_grant_id'] as String,
        stored: oldContext,
        current: () {},
      );
      await recover();
      final rows = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      expect(rows, hasLength(2));
      expect(rows.first, before);
      expect(rows.last['connection_id'], 'new-connection');
      expect(
        (await store.db.query('outbox')).single['event_id'],
        rows.last['event_id'],
      );
    },
  );

  for (final (field, value) in [
    ('contributor_fingerprint', 'other-account'),
    ('consent_grant_id', 'other-grant'),
    ('dataset_key', 'other-dataset'),
    ('project_namespace', 'other-backend'),
    ('local_dataset_id', 'other-local'),
    ('blocked_reason', 'deleted_by_user'),
    ('personal_save_state', 'failed'),
    ('ack_status', 'stored'),
  ]) {
    test('context mismatch preserves protected $field', () async {
      await mismatch();
      await store.db.update('source_journal', {field: value});
      final before = await store.db.query('source_journal');
      final boxes = await store.db.query('outbox');
      await activate();
      await recover();
      expect(await store.db.query('source_journal'), before);
      expect(await store.db.query('outbox'), boxes);
    });
  }

  // D528·D542: eligible 은 지도 공개 적격 로컬 메타일 뿐이므로, 비완료(0) 행도
  // 연결 재설정 때 같은 원문 증거로 새 연결에 재발급한다.
  test('context mismatch recovers an ineligible backup row too', () async {
    await mismatch();
    await store.db.update('source_journal', {'eligible': 0});
    await activate();
    await recover();
    final rows = await store.db.query(
      'source_journal',
      orderBy: 'source_revision',
    );
    expect(rows, hasLength(2));
    expect(rows.last['eligible'], 0);
    expect(rows.last['connection_id'], 'new-connection');
    expect(
      (await store.db.query('outbox')).single['event_id'],
      rows.last['event_id'],
    );
  });

  test(
    'context mismatch with a newer saved replacement is never reissued',
    () async {
      await mismatch();
      final old = (await store.db.query('source_journal')).single;
      await store.db.insert('source_journal', {
        ...old,
        'event_id': 'replacement',
        'source_revision': 20,
        'connection_id': 'new-connection',
        'ack_status': 'stored',
      });
      await store.db.update('report_latest', {'event_id': 'replacement'});
      await activate();
      final before = await store.db.query('source_journal');
      await recover();
      expect(await store.db.query('source_journal'), before);
      expect((await store.db.query('outbox')).single['event_id'], originalId);
    },
  );

  test(
    'deletion pending blocks context mismatch recovery and retains intent',
    () async {
      await mismatch();
      await beginDeletion(store: store);
      await activate();
      final before = await store.db.query('source_journal');
      await recover();
      expect(await store.db.query('source_journal'), before);
      expect(await store.meta(reconnectOutboxKey), isNotNull);
    },
  );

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
      final path = store.path;
      await activate();
      await CommunityStore.closeForTest(path);
      store = await TempStoreDirectory.reopen(store, databaseFactoryFfi);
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
        await store.db.query(
          'outbox',
          where: 'event_id=?',
          whereArgs: [originalId],
        ),
        isEmpty,
      );
      final replacement = (await store.db.query('outbox')).single;
      expect(replacement['event_id'], after.last['event_id']);
      expect(replacement['state'], 'pending');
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

  test(
    'older superseded snapshots retire with the latest queue entry, other holds remain',
    () async {
      final old = (await store.db.query('source_journal')).single;
      await store.db.update('source_journal', {'source_revision': 3});
      await store.raiseRevisionFloor(3);
      await store.db.insert('source_journal', {
        ...old,
        'event_id': 'older',
        'source_revision': 1,
      });
      await store.db.insert('outbox', {
        'event_id': 'older',
        'state': 'blocked',
        'last_error_code': 'writer_superseded',
        'enqueued_trigger': 'realtime',
        'enqueued_at': 't',
      });
      await store.db.insert('source_journal', {
        ...old,
        'event_id': 'held',
        'source_revision': 2,
        'blocked_reason': 'blocked:ownership_excluded',
      });
      await store.db.insert('outbox', {
        'event_id': 'held',
        'state': 'blocked',
        'last_error_code': 'ownership_excluded',
        'enqueued_trigger': 'realtime',
        'enqueued_at': 't',
      });
      final before = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      await activate();
      await recover();
      final after = await store.db.query(
        'source_journal',
        orderBy: 'source_revision',
      );
      expect(after.take(3).toList(), before);
      final boxes = await store.db.query('outbox');
      expect(boxes, hasLength(2));
      expect(boxes.map((r) => r['event_id']), contains('held'));
      expect(boxes.map((r) => r['event_id']), isNot(contains('older')));
      expect(boxes.map((r) => r['event_id']), isNot(contains(originalId)));
    },
  );

  test('scope change rolls back recovery and retains durable intent', () async {
    await activate();
    final before = await store.db.query('source_journal');
    final boxesBefore = await store.db.query('outbox');
    var calls = 0;
    await expectLater(
      recoverReconnectedOutbox(
        store,
        projectNamespace: u.kNs,
        current: () {
          if (++calls > 2) throw StateError('auth changed');
        },
      ),
      throwsStateError,
    );
    expect(await store.db.query('source_journal'), before);
    expect(await store.meta(reconnectOutboxKey), isNotNull);
    expect(await store.db.query('outbox'), boxesBefore);
    await recover();
    expect(await store.db.query('source_journal'), hasLength(2));
  });
}
