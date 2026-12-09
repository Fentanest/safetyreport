// 이슈 176 0단계: maintenance 대기열 판정이 거절될 때 닫힌 사유를 남긴다.
// 판정 결과(통과/거절)는 바뀌지 않는다. 행마다 조건 하나만 어긋나게 넣고
// 같은 판정값과 사유 코드를 함께 단언한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _namespace = 'fixture-namespace';
const _local = '8f0cb022-70e1-43c5-8425-121609431017';
const _retired = '11111111-1111-4111-8111-111111111111';
const _unknownLocal = '22222222-2222-4222-8222-222222222222';
const _dataset = 'fixture-dataset';
const _connection = '33333333-3333-4333-8333-333333333333';
const _grant = '44444444-4444-4444-8444-444444444444';
const _oldConnection = '55555555-5555-4555-8555-555555555555';
const _oldGrant = '66666666-6666-4666-8666-666666666666';
final _fingerprint = normalContributor(_owner);

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late String path;
  late CommunityStore store;
  var revision = 0;

  final context = <String, Object?>{
    'state': 'active',
    'contributor_fingerprint': _fingerprint,
    'connection_id': _connection,
    'writer_epoch': 7,
    'dataset_key': _dataset,
    'consent_grant_id': _grant,
  };
  final original = <String, Object?>{
    'contributor_fingerprint': _fingerprint,
    'connection_id': _oldConnection,
    'writer_epoch': 5,
    'dataset_key': _dataset,
    'consent_grant_id': _oldGrant,
  };

  String fence({Map<String, Object?>? originalContext}) => jsonEncode({
    'remote_scopes': [
      {
        'owner': _owner,
        'namespace': _namespace,
        'context': originalContext ?? original,
      },
    ],
  });

  Future<void> journal(
    String eventId, {
    String local = _local,
    String? connection,
    int? epoch,
    String? grant,
    String? blockedReason,
    String namespace = _namespace,
    String? fingerprint,
    String dataset = _dataset,
    String? ackStatus,
  }) => store.db.insert('source_journal', {
    'event_id': eventId,
    'project_namespace': namespace,
    'local_dataset_id': local,
    'dataset_key': dataset,
    'source_report_id': 'report-$eventId',
    'source_revision': ++revision,
    'event_type': 'completed_observation',
    'captured_at': '2026-11-27T11:43:00.000Z',
    'capture_trigger': 'supplement_recapture',
    'schema_version': 1,
    'parser_version': '1',
    'payload_json': '{}',
    'payload_sha256': 'a' * 64,
    'eligible': 1,
    'contributor_fingerprint': fingerprint ?? _fingerprint,
    'connection_id': connection ?? _connection,
    'writer_epoch': epoch ?? 7,
    'consent_grant_id': grant ?? _grant,
    'blocked_reason': blockedReason,
    'ack_status': ackStatus,
  });

  Future<void> outbox(
    String eventId, {
    String state = 'pending',
    String trigger = 'supplement_recapture',
  }) => store.db.insert('outbox', {
    'event_id': eventId,
    'state': state,
    'enqueued_trigger': trigger,
    'enqueued_at': '2026-11-27T11:43:00.000Z',
  });

  Future<(bool, ReconfirmationQueueReason?)> verdict({
    String? local = _local,
    Map<String, Object?>? ctx,
    Map<String, Object?>? originalContext,
    bool officialSave = false,
    bool recoveringCloud = false,
  }) => PostBindReapproval.pendingQueueVerdictForTest(
    store: store,
    local: local,
    owner: _owner,
    context: ctx ?? context,
    rawFence: fence(originalContext: originalContext),
    officialSave: officialSave,
    recoveringCloud: recoveringCloud,
  );

  setUp(() async {
    revision = 0;
    dir = await Directory.systemTemp.createTemp('queue_reason_');
    path = '${dir.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/scope',
      path: path,
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  test('a current sendable row still passes and has no reason', () async {
    await journal('current');
    await outbox('current');
    expect(await verdict(), (true, null));
  });

  test('a dead_letter row is still outside the judgement', () async {
    await journal(
      'dead',
      connection: _oldConnection,
      epoch: 1,
      grant: _oldGrant,
    );
    await outbox('dead', state: 'dead_letter');
    expect(await verdict(), (true, null));
  });

  test('missing context fields name queue_context_invalid', () async {
    expect(await verdict(ctx: {...context, 'writer_epoch': '7'}), (
      false,
      ReconfirmationQueueReason.contextInvalid,
    ));
  });

  test('an outbox row without a journal names queue_orphan', () async {
    await store.db.execute('PRAGMA foreign_keys = OFF');
    await outbox('orphan');
    expect(await verdict(), (false, ReconfirmationQueueReason.orphan));
  });

  test(
    'a live foreign tuple still rejects as queue_sendable_foreign',
    () async {
      await journal('sendable', epoch: 4);
      await outbox('sendable');
      expect(await verdict(), (
        false,
        ReconfirmationQueueReason.sendableForeign,
      ));
    },
  );

  test('a blocked foreign row rejects as queue_outbox_unattributed', () async {
    await journal('blocked', epoch: 4);
    await outbox('blocked', state: 'blocked');
    expect(await verdict(), (
      false,
      ReconfirmationQueueReason.outboxUnattributed,
    ));
  });

  test(
    'non-recovered keeps ignoring a retired local row (unchanged judgement)',
    () async {
      await journal('retiredPass', local: _retired);
      await outbox('retiredPass');
      expect(await verdict(), (true, null));
    },
  );

  test('a pending v3 item outside the scope names queue_v3_unexplained', () async {
    await store.db.execute(
      'CREATE TABLE v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT, '
      'scope TEXT NOT NULL, item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, '
      "identity TEXT NOT NULL, source_state TEXT NOT NULL, input_json TEXT, "
      "supersedes_id TEXT, delivery TEXT NOT NULL DEFAULT 'pending', "
      'retry_count INTEGER NOT NULL DEFAULT 0, next_retry_ms INTEGER)',
    );
    await store.db.insert('v3_source_queue', {
      'scope': 'v2:elsewhere',
      'item_id': 'item-1',
      'source_id': 'report-1',
      'identity': 'b' * 64,
      'source_state': 'present',
      'delivery': 'pending',
    });
    expect(await verdict(), (false, ReconfirmationQueueReason.v3Unexplained));
  });

  group('recovered queue judgement keeps its result and gains a reason', () {
    test('an original writer row still passes', () async {
      await journal(
        'original',
        connection: _oldConnection,
        epoch: 5,
        grant: _oldGrant,
      );
      await outbox('original');
      expect(await verdict(officialSave: true), (true, null));
    });

    test(
      'a live current-tuple row with an old epoch names sendable_foreign',
      () async {
        await journal('oldEpoch', epoch: 4);
        await outbox('oldEpoch');
        expect(await verdict(officialSave: true), (
          false,
          ReconfirmationQueueReason.sendableForeign,
        ));
      },
    );

    test('a known retired local names queue_outbox_unattributed', () async {
      await store.setMeta(
        'dataset_history',
        jsonEncode([
          {
            'dataset_id': _retired,
            'reason': 'full_resync',
            'rotated_at': '2026-11-01T00:00:00.000Z',
          },
        ]),
      );
      await journal('retired', local: _retired);
      await outbox('retired');
      expect(await verdict(officialSave: true), (
        false,
        ReconfirmationQueueReason.outboxUnattributed,
      ));
    });

    test('an unknown local names queue_retired_unknown', () async {
      await journal('unknown', local: _unknownLocal);
      await outbox('unknown');
      expect(await verdict(officialSave: true), (
        false,
        ReconfirmationQueueReason.retiredUnknown,
      ));
    });

    test('a foreign v3 item names queue_v3_unexplained', () async {
      await store.db.execute(
        'CREATE TABLE v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT, '
        'scope TEXT NOT NULL, item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, '
        "identity TEXT NOT NULL, source_state TEXT NOT NULL, input_json TEXT, "
        "supersedes_id TEXT, delivery TEXT NOT NULL DEFAULT 'pending', "
        'retry_count INTEGER NOT NULL DEFAULT 0, next_retry_ms INTEGER)',
      );
      await store.db.insert('v3_source_queue', {
        'scope': 'v2:elsewhere',
        'item_id': 'item-2',
        'source_id': 'report-2',
        'identity': 'c' * 64,
        'source_state': 'present',
        'delivery': 'pending',
      });
      expect(await verdict(officialSave: true), (
        false,
        ReconfirmationQueueReason.v3Unexplained,
      ));
    });
  });
}
