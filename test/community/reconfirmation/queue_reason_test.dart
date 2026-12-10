// 이슈 176 3단계: maintenance 대기열 판정 P1 ∧ P2.
// 행마다 조건 하나만 어긋나게 넣고 (판정, 사유 코드)를 함께 단언한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    show applyPreviousOfficialAccountDeletionIn;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _namespace = 'fixture-namespace';
const _local = '8f0cb022-70e1-43c5-8425-121609431017';
const _retired = '11111111-1111-4111-8111-111111111111';
const _unknownLocal = '22222222-2222-4222-8222-222222222222';
const _dataset = 'fixture-dataset';
const _oldDataset = 'fixture-old-dataset';
const _newLocal = '99999999-9999-4999-8999-999999999999';
const _connection = '33333333-3333-4333-8333-333333333333';
const _grant = '44444444-4444-4444-8444-444444444444';
const _oldConnection = '55555555-5555-4555-8555-555555555555';
const _middleConnection = '88888888-8888-4888-8888-888888888888';
const _oldGrant = '66666666-6666-4666-8666-666666666666';
const _strangerGrant = '77777777-7777-4777-8777-777777777777';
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
    String? receiptId,
    String reportId = '',
  }) => store.db.insert('source_journal', {
    'event_id': eventId,
    'project_namespace': namespace,
    'local_dataset_id': local,
    'dataset_key': dataset,
    'source_report_id': reportId.isEmpty ? 'report-$eventId' : reportId,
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
    'receipt_id': receiptId,
  });

  Future<void> outbox(
    String eventId, {
    String state = 'pending',
    String? lastError,
    String trigger = 'supplement_recapture',
  }) => store.db.insert('outbox', {
    'event_id': eventId,
    'state': state,
    'last_error_code': lastError,
    'enqueued_trigger': trigger,
    'enqueued_at': '2026-11-27T11:43:00.000Z',
  });

  Future<void> v3(
    String scope,
    String itemId, {
    String identity = 'identity',
    String reportId = 'report-1',
    bool delivery = true,
  }) async {
    final exists = await store.db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_source_queue'",
    );
    if (exists.isEmpty) {
      await store.db.execute(
        'CREATE TABLE v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT, '
        'scope TEXT NOT NULL, item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, '
        "identity TEXT NOT NULL, source_state TEXT NOT NULL, input_json TEXT, "
        "supersedes_id TEXT, delivery TEXT NOT NULL DEFAULT 'pending', "
        'retry_count INTEGER NOT NULL DEFAULT 0, next_retry_ms INTEGER)',
      );
    }
    await store.db.insert('v3_source_queue', {
      'scope': scope,
      'item_id': itemId,
      'source_id': reportId,
      'identity': identity,
      'source_state': 'present',
      'delivery': delivery ? 'pending' : 'delivered',
    });
  }

  Future<(bool, ReconfirmationQueueReason?)> verdict({
    String? local = _local,
    Map<String, Object?>? ctx,
    Map<String, Object?>? originalContext,
  }) => PostBindReapproval.pendingQueueVerdictForTest(
    store: store,
    local: local,
    owner: _owner,
    context: ctx ?? context,
    rawFence: fence(originalContext: originalContext),
  );

  Future<void> expectPass(
    Future<(bool, ReconfirmationQueueReason?)> actual,
  ) async => expect(await actual, (true, null));

  Future<void> expectReject(
    Future<(bool, ReconfirmationQueueReason?)> actual,
    ReconfirmationQueueReason reason,
  ) async => expect(await actual, (false, reason));

  String scopeFor(String local, Map<String, Object?> ctx) => v3NormalQueueScope(
    namespace: _namespace,
    owner: _owner,
    local: local,
    context: ctx,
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

  group('P1 — the current writer can still select/revive/reenqueue', () {
    test('a current-tuple sendable row passes', () async {
      await journal('current');
      await outbox('current');
      await expectPass(verdict());
    });

    test('a dead_letter row is outside the judgement', () async {
      await journal('dead', epoch: 1, grant: _oldGrant);
      await outbox('dead', state: 'dead_letter');
      await expectPass(verdict());
    });

    test('a live row with an old epoch names queue_sendable_foreign', () async {
      await journal('sendable', epoch: 4);
      await outbox('sendable');
      await expectReject(verdict(), ReconfirmationQueueReason.sendableForeign);
    });

    test(
      'a revivable 426 row with an old epoch names sendable_foreign',
      () async {
        await journal(
          'revivable',
          epoch: 4,
          blockedReason: 'blocked:client_upgrade_required',
        );
        await outbox(
          'revivable',
          state: 'blocked',
          lastError: 'client_upgrade_required',
        );
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.sendableForeign,
        );
      },
    );

    test(
      'an outbox-less reenqueueable journal with an old epoch is refused',
      () async {
        await journal('reenqueue', epoch: 4);
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.sendableForeign,
        );
      },
    );

    test(
      'an outbox-less bad-receipt ACK with an old epoch is refused',
      () async {
        await journal(
          'badReceipt',
          epoch: 4,
          ackStatus: 'accepted',
          receiptId: 'not-a-uuid',
        );
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.sendableForeign,
        );
      },
    );

    test(
      'an outbox-less NULL-receipt ACK with an old epoch is refused',
      () async {
        await journal('nullReceipt', epoch: 4, ackStatus: 'accepted');
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.sendableForeign,
        );
      },
    );

    test('an outbox-less valid-receipt ACK is not reenqueueable', () async {
      await journal(
        'goodReceipt',
        epoch: 4,
        ackStatus: 'accepted',
        receiptId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      );
      await expectPass(verdict());
    });

    test('an outbox-less 426 journal with an old epoch is refused', () async {
      await journal(
        'upgradeJournal',
        epoch: 4,
        blockedReason: 'blocked:client_upgrade_required',
      );
      await expectReject(verdict(), ReconfirmationQueueReason.sendableForeign);
    });

    test('an outbox-less journal with the current tuple passes', () async {
      await journal('reenqueueCurrent');
      await expectPass(verdict());
    });
  });

  group('P2 — remaining outbox rows are attributed to this installation', () {
    test('an outbox row without a journal names queue_orphan', () async {
      await store.db.execute('PRAGMA foreign_keys = OFF');
      await outbox('orphan');
      await expectReject(verdict(), ReconfirmationQueueReason.orphan);
    });

    test('a blocked foreign row names queue_outbox_unattributed', () async {
      await journal('blocked', epoch: 4);
      await outbox('blocked', state: 'blocked');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test(
      'a stranger grant that cannot be selected names unattributed',
      () async {
        await journal('stranger', grant: _strangerGrant);
        await outbox('stranger');
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.outboxUnattributed,
        );
      },
    );

    test(
      'a retired local row with the same owner and dataset passes',
      () async {
        await store.setMeta(
          'dataset_history',
          jsonEncode([
            {'dataset_id': _retired},
          ]),
        );
        await journal('retired', local: _retired);
        await outbox('retired');
        await expectPass(verdict());
      },
    );

    test(
      'a retired local row with another fingerprint is unattributed',
      () async {
        await store.setMeta(
          'dataset_history',
          jsonEncode([
            {'dataset_id': _retired},
          ]),
        );
        await journal('retiredFp', local: _retired, fingerprint: 'b' * 64);
        await outbox('retiredFp');
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.outboxUnattributed,
        );
      },
    );

    test('an unknown local names queue_retired_unknown', () async {
      await journal('unknown', local: _unknownLocal);
      await outbox('unknown');
      await expectReject(verdict(), ReconfirmationQueueReason.retiredUnknown);
    });
  });

  group('damaged lineage and retired locals stay fail-closed', () {
    test('a non-string dataset_id in history closes the retired set', () async {
      await store.setMeta(
        'dataset_history',
        jsonEncode([
          {'dataset_id': 5},
          {'dataset_id': _retired},
        ]),
      );
      await journal('historyNumber', local: _retired);
      await outbox('historyNumber');
      await expectReject(verdict(), ReconfirmationQueueReason.retiredUnknown);
    });

    test('a non-map history entry closes the retired set', () async {
      await store.setMeta(
        'dataset_history',
        jsonEncode([
          null,
          {'dataset_id': _retired},
        ]),
      );
      await journal('historyNull', local: _retired);
      await outbox('historyNull');
      await expectReject(verdict(), ReconfirmationQueueReason.retiredUnknown);
    });

    test('a middle epoch on the current connection is unattributed', () async {
      await journal('currentMiddleEpoch', epoch: 6);
      await outbox('currentMiddleEpoch', state: 'blocked');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test('a middle epoch on the original connection is unattributed', () async {
      await journal(
        'originalMiddleEpoch',
        connection: _oldConnection,
        epoch: 6,
        grant: _oldGrant,
      );
      await outbox('originalMiddleEpoch', state: 'blocked');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test('a whitespace middle connection is unattributed', () async {
      await journal('blankConnection', connection: '   ', epoch: 6);
      await outbox('blankConnection', state: 'blocked');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test('a sealed retired future epoch is still unattributed', () async {
      await store.setMeta(
        'v3_activation:$_owner/$_dataset',
        jsonEncode({'contributor_fingerprint': _fingerprint}),
      );
      await store.setMeta(
        'dataset_history',
        jsonEncode([
          {'dataset_id': _retired},
        ]),
      );
      await journal(
        'retiredFuture',
        local: _retired,
        connection: _middleConnection,
        epoch: 99,
      );
      await outbox('retiredFuture');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test(
      'a sealed retired current-connection old epoch is unattributed',
      () async {
        await store.setMeta(
          'v3_activation:$_owner/$_dataset',
          jsonEncode({'contributor_fingerprint': _fingerprint}),
        );
        await store.setMeta(
          'dataset_history',
          jsonEncode([
            {'dataset_id': _retired},
          ]),
        );
        await journal(
          'retiredCurrentConnection',
          local: _retired,
          connection: _connection,
          epoch: 6,
        );
        await outbox('retiredCurrentConnection');
        await expectReject(
          verdict(),
          ReconfirmationQueueReason.outboxUnattributed,
        );
      },
    );

    test('server restore and full resync retired v3 scopes pass', () async {
      await store.setMeta('local_dataset_id', _local);
      final first = await store.rotateDataset(
        'server_restore',
        newDatasetId: _retired,
      );
      final second = await store.rotateDataset(
        'full_resync',
        newDatasetId: _unknownLocal,
      );
      await v3(scopeFor(_local, context), 'restoredOriginal');
      await v3(scopeFor(first, context), 'restoredFirst');
      await v3(scopeFor(second, context), 'restoredSecond');
      await expectPass(verdict(local: second));
    });
  });

  group('connection changed — lineage and v3 explanation', () {
    test('an original writer row passes even while live', () async {
      await journal(
        'originalLive',
        connection: _oldConnection,
        epoch: 5,
        grant: _oldGrant,
      );
      await outbox('originalLive');
      await expectPass(verdict());
    });

    test('an intermediate row with the current grant passes', () async {
      await journal(
        'middleNow',
        connection: _middleConnection,
        epoch: 6,
        grant: _grant,
      );
      await outbox('middleNow');
      await expectPass(verdict());
    });

    test('an intermediate row with the original grant passes', () async {
      await journal(
        'middleOld',
        connection: _middleConnection,
        epoch: 6,
        grant: _oldGrant,
      );
      await outbox('middleOld');
      await expectPass(verdict());
    });

    test('an intermediate stranger grant is refused (U4)', () async {
      await journal(
        'middleStranger',
        connection: _middleConnection,
        epoch: 6,
        grant: _strangerGrant,
      );
      await outbox('middleStranger');
      await expectReject(
        verdict(),
        ReconfirmationQueueReason.outboxUnattributed,
      );
    });

    test('the original v3 scope passes', () async {
      await v3(scopeFor(_local, original), 'orig');
      await expectPass(verdict());
    });

    test('a retired local v3 scope passes', () async {
      await store.setMeta(
        'dataset_history',
        jsonEncode([
          {'dataset_id': _retired},
        ]),
      );
      await v3(scopeFor(_retired, context), 'retired');
      await expectPass(verdict());
    });

    test(
      'a foreign v3 item without provenance names queue_v3_unexplained',
      () async {
        await v3('v2:elsewhere', 'foreign');
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test('a capture_link witness explains an intermediate v3 scope', () async {
      final scope = scopeFor(_local, {
        ...context,
        'connection_id': _middleConnection,
        'writer_epoch': 6,
      });
      await journal('witness', reportId: 'report-witness');
      await v3(scope, 'witnessed', reportId: 'report-witness');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(owner: _owner, dataset: _dataset, local: _local),
        'key': 'capture_link:$scope:witness',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _grant,
            ),
          ),
          'queue_item_id': 'witnessed',
        }),
      });
      await expectPass(verdict());
    });

    test('a legacy handoff explains an intermediate v3 scope', () async {
      final scope = scopeFor(_local, {
        ...context,
        'connection_id': _middleConnection,
        'writer_epoch': 6,
      });
      await journal(
        'handoffJ',
        connection: _middleConnection,
        epoch: 6,
        grant: _grant,
        reportId: 'report-handoff',
      );
      await v3(
        scope,
        'handoff',
        reportId: 'report-handoff',
        identity: 'handoffIdentity',
      );
      await store.db.execute(
        'CREATE TABLE legacy_outbox_handoff(origin TEXT PRIMARY KEY,'
        'value TEXT NOT NULL)',
      );
      await store.db.execute(
        'CREATE TABLE legacy_outbox_handoff_items(origin TEXT PRIMARY KEY,'
        'item_id TEXT NOT NULL,storage_scope TEXT,stage TEXT)',
      );
      await store.db.insert('legacy_outbox_handoff', {
        'origin': 'origin-1',
        'value': jsonEncode({
          'item_id': 'handoff',
          'queue_scope': scope,
          'identity': 'handoffIdentity',
          'storage_scope': v3StateScope(
            owner: _owner,
            dataset: _dataset,
            local: _local,
          ),
          'stage': 'reserved',
          'proof': {
            'owner': _owner,
            'project_namespace': _namespace,
            'contributor_fingerprint': _fingerprint,
            'dataset_key': _dataset,
            'local_dataset_id': _local,
            'consent_grant_id': _grant,
            'source_report_id': 'report-handoff',
            'journal_event_id': 'handoffJ',
            'writer_epoch': 6,
          },
        }),
      });
      await store.db.insert('legacy_outbox_handoff_items', {
        'origin': 'origin-1',
        'item_id': 'handoff',
        'storage_scope': v3StateScope(
          owner: _owner,
          dataset: _dataset,
          local: _local,
        ),
        'stage': 'reserved',
      });
      await expectPass(verdict());
    });

    test('a capture_link from an unknown local does not explain', () async {
      const scope =
          'v2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      await journal(
        'unknownLocalLink',
        local: _unknownLocal,
        connection: _middleConnection,
        epoch: 6,
        reportId: 'report-unknown-local',
      );
      await v3(scope, 'unknownLocalItem', reportId: 'report-unknown-local');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(
          owner: _owner,
          dataset: _dataset,
          local: _unknownLocal,
        ),
        'key': 'capture_link:$scope:unknownLocalLink',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _unknownLocal,
              consentGrantId: _grant,
            ),
          ),
          'queue_item_id': 'unknownLocalItem',
        }),
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test(
      'a capture_link on the current local with another dataset fails',
      () async {
        const scope =
            'v2:abababababababababababababababababababababababababababababababab';
        await journal(
          'otherDatasetLink',
          connection: _middleConnection,
          epoch: 6,
          dataset: _oldDataset,
          reportId: 'report-other-dataset',
        );
        await v3(scope, 'otherDatasetItem', reportId: 'report-other-dataset');
        await store.db.execute(
          'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
          'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
        );
        await store.db.insert('v3_client_state', {
          'scope': v3StateScope(
            owner: _owner,
            dataset: _oldDataset,
            local: _local,
          ),
          'key': 'capture_link:$scope:otherDatasetLink',
          'value': jsonEncode({
            'scope': normalObligationScope(
              ShareUploadScope(
                projectNamespace: _namespace,
                ownerId: _owner,
                datasetKey: _oldDataset,
                localDatasetId: _local,
                consentGrantId: _grant,
              ),
            ),
            'queue_item_id': 'otherDatasetItem',
          }),
        });
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test('a capture_link with a future epoch journal fails', () async {
      const scope =
          'v2:acacacacacacacacacacacacacacacacacacacacacacacacacacacacacacacac';
      await journal(
        'futureLink',
        connection: _middleConnection,
        epoch: 99,
        reportId: 'report-future',
      );
      await v3(scope, 'futureLinkItem', reportId: 'report-future');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(owner: _owner, dataset: _dataset, local: _local),
        'key': 'capture_link:$scope:futureLink',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _grant,
            ),
          ),
          'queue_item_id': 'futureLinkItem',
        }),
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    Future<void> handoffCase({
      required String itemId,
      required String eventId,
      required String reportId,
      Map<String, Object?> proofChanges = const {},
      String identity = 'handoffIdentity',
      String event = 'handoffJ',
      String dataset = _dataset,
      String grant = _grant,
      int epoch = 6,
      bool insertJournal = true,
      bool insertHandoff = true,
    }) async {
      final scope = scopeFor(_local, {
        ...context,
        'connection_id': _middleConnection,
        'writer_epoch': 6,
      });
      if (insertJournal) {
        await journal(
          event,
          connection: _middleConnection,
          epoch: epoch,
          grant: grant,
          dataset: dataset,
          reportId: reportId,
        );
      }
      await v3(scope, itemId, reportId: reportId, identity: identity);
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS legacy_outbox_handoff(origin TEXT PRIMARY KEY,'
        'value TEXT NOT NULL)',
      );
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS legacy_outbox_handoff_items(origin TEXT PRIMARY KEY,'
        'item_id TEXT NOT NULL,storage_scope TEXT,stage TEXT)',
      );
      if (insertHandoff) {
        await store.db.insert('legacy_outbox_handoff', {
          'origin': 'origin-$itemId',
          'value': jsonEncode({
            'item_id': itemId,
            'queue_scope': scope,
            'identity': identity,
            'storage_scope': v3StateScope(
              owner: _owner,
              dataset: _dataset,
              local: _local,
            ),
            'stage': 'reserved',
            'proof': {
              'owner': _owner,
              'project_namespace': _namespace,
              'contributor_fingerprint': _fingerprint,
              'dataset_key': dataset,
              'local_dataset_id': _local,
              'consent_grant_id': grant,
              'source_report_id': reportId,
              'journal_event_id': event,
              'writer_epoch': epoch,
              ...proofChanges,
            },
          }),
        });
        await store.db.insert('legacy_outbox_handoff_items', {
          'origin': 'origin-$itemId',
          'item_id': itemId,
          'storage_scope': v3StateScope(
            owner: _owner,
            dataset: _dataset,
            local: _local,
          ),
          'stage': 'reserved',
        });
      }
    }

    test('a handoff on the current local with another dataset fails', () async {
      await handoffCase(
        itemId: 'handoffOtherDataset',
        eventId: 'handoffOtherDatasetJ',
        event: 'handoffOtherDatasetJ',
        reportId: 'report-handoff-other',
        dataset: _oldDataset,
      );
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a handoff with another identity fails', () async {
      await handoffCase(
        itemId: 'handoffWrongIdentity',
        eventId: 'handoffWrongIdentityJ',
        event: 'handoffWrongIdentityJ',
        reportId: 'report-handoff-identity',
        identity: 'differentIdentity',
      );
      await store.db.update(
        'legacy_outbox_handoff',
        {
          'value': jsonEncode({
            'item_id': 'handoffWrongIdentity',
            'queue_scope': scopeFor(_local, {
              ...context,
              'connection_id': _middleConnection,
              'writer_epoch': 6,
            }),
            'identity': 'handoffIdentity',
            'storage_scope': v3StateScope(
              owner: _owner,
              dataset: _dataset,
              local: _local,
            ),
            'stage': 'reserved',
            'proof': {
              'owner': _owner,
              'project_namespace': _namespace,
              'contributor_fingerprint': _fingerprint,
              'dataset_key': _dataset,
              'local_dataset_id': _local,
              'consent_grant_id': _grant,
              'source_report_id': 'report-handoff-identity',
              'journal_event_id': 'handoffWrongIdentityJ',
              'writer_epoch': 6,
            },
          }),
        },
        where: "origin=?",
        whereArgs: ['origin-handoffWrongIdentity'],
      );
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a handoff with another owner fails', () async {
      await handoffCase(
        itemId: 'handoffWrongOwner',
        eventId: 'handoffWrongOwnerJ',
        event: 'handoffWrongOwnerJ',
        reportId: 'report-handoff-owner',
        proofChanges: {'owner': _strangerGrant},
      );
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a handoff with a future epoch fails', () async {
      await handoffCase(
        itemId: 'handoffFuture',
        eventId: 'handoffFutureJ',
        event: 'handoffFutureJ',
        reportId: 'report-handoff-future',
        epoch: 99,
      );
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a handoff without the original journal fails', () async {
      await handoffCase(
        itemId: 'handoffMissingJournal',
        eventId: 'handoffMissingJournalJ',
        event: 'handoffMissingJournalJ',
        reportId: 'report-handoff-missing',
        insertJournal: false,
      );
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a corrupt handoff JSON is rejected without an exception', () async {
      final scope = scopeFor(_local, {
        ...context,
        'connection_id': _middleConnection,
        'writer_epoch': 6,
      });
      // Seed at least one source_journal row so SQLite evaluates the handoff
      // JOIN predicate against `h.value`; removing the `json_valid` guard then
      // fails with a malformed JSON SQLite exception.
      await journal('brokenHandoffJ', reportId: 'report-broken');
      await v3(scope, 'brokenHandoff', reportId: 'report-broken');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS legacy_outbox_handoff(origin TEXT PRIMARY KEY,'
        'value TEXT NOT NULL)',
      );
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS legacy_outbox_handoff_items(origin TEXT PRIMARY KEY,'
        'item_id TEXT NOT NULL,storage_scope TEXT,stage TEXT)',
      );
      await store.db.insert('legacy_outbox_handoff', {
        'origin': 'origin-broken',
        'value': '{not-json',
      });
      await store.db.insert('legacy_outbox_handoff_items', {
        'origin': 'origin-broken',
        'item_id': 'brokenHandoff',
        'storage_scope': v3StateScope(
          owner: _owner,
          dataset: _dataset,
          local: _local,
        ),
        'stage': 'reserved',
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test(
      'S20U census shape: an arbitrary historical scope with a valid link passes',
      () async {
        const historicalScope =
            'v2:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff';
        await journal(
          's20uJ',
          connection: _middleConnection,
          epoch: 6,
          grant: _oldGrant,
          reportId: 'report-s20u',
        );
        await v3(
          historicalScope,
          's20uItem',
          reportId: 'report-s20u',
          identity: 's20uIdentity',
        );
        await store.db.execute(
          'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
          'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
        );
        await store.db.insert('v3_client_state', {
          'scope': v3StateScope(
            owner: _owner,
            dataset: _dataset,
            local: _local,
          ),
          'key': 'capture_link:$historicalScope:s20uJ',
          'value': jsonEncode({
            'scope': normalObligationScope(
              ShareUploadScope(
                projectNamespace: _namespace,
                ownerId: _owner,
                datasetKey: _dataset,
                localDatasetId: _local,
                consentGrantId: _oldGrant,
              ),
            ),
            'queue_item_id': 's20uItem',
          }),
        });
        // The census can only hash context/fence/known-lineage connections, so
        // a real historical writer scope shows as "other". A valid link still
        // explains it. The journal must be one of the lineage grants and the
        // link must name the same obligation.
        await expectPass(verdict());
      },
    );

    test('a link with another obligation scope does not explain', () async {
      const historicalScope =
          'v2:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
      await journal(
        's20uWrongObligation',
        connection: _middleConnection,
        epoch: 6,
        grant: _oldGrant,
        reportId: 'report-s20u-wrong',
      );
      await v3(historicalScope, 's20uWrongItem', reportId: 'report-s20u-wrong');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(owner: _owner, dataset: _dataset, local: _local),
        'key': 'capture_link:$historicalScope:s20uWrongObligation',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _grant,
            ),
          ),
          'queue_item_id': 's20uWrongItem',
        }),
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a link with another queue item does not explain', () async {
      const historicalScope =
          'v2:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';
      await journal(
        's20uWrongItemJ',
        connection: _middleConnection,
        epoch: 6,
        grant: _oldGrant,
        reportId: 'report-s20u-item',
      );
      await v3(historicalScope, 's20uRightItem', reportId: 'report-s20u-item');
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(owner: _owner, dataset: _dataset, local: _local),
        'key': 'capture_link:$historicalScope:s20uWrongItemJ',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _oldGrant,
            ),
          ),
          'queue_item_id': 's20uOtherItem',
        }),
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test('a link under another state scope does not explain', () async {
      const historicalScope =
          'v2:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
      await journal(
        's20uWrongStateJ',
        connection: _middleConnection,
        epoch: 6,
        grant: _oldGrant,
        reportId: 'report-s20u-state',
      );
      await v3(
        historicalScope,
        's20uWrongStateItem',
        reportId: 'report-s20u-state',
      );
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(
          owner: _owner,
          dataset: _dataset,
          local: _retired,
        ),
        'key': 'capture_link:$historicalScope:s20uWrongStateJ',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _oldGrant,
            ),
          ),
          'queue_item_id': 's20uWrongStateItem',
        }),
      });
      await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
    });

    test(
      'a link whose journal names a stranger grant does not explain',
      () async {
        const historicalScope =
            'v2:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
        await journal(
          's20uStrangerJ',
          connection: _middleConnection,
          epoch: 6,
          grant: _strangerGrant,
          reportId: 'report-s20u-stranger',
        );
        await v3(
          historicalScope,
          's20uStrangerItem',
          reportId: 'report-s20u-stranger',
        );
        await store.db.execute(
          'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
          'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
        );
        await store.db.insert('v3_client_state', {
          'scope': v3StateScope(
            owner: _owner,
            dataset: _dataset,
            local: _local,
          ),
          'key': 'capture_link:$historicalScope:s20uStrangerJ',
          'value': jsonEncode({
            'scope': normalObligationScope(
              ShareUploadScope(
                projectNamespace: _namespace,
                ownerId: _owner,
                datasetKey: _dataset,
                localDatasetId: _local,
                consentGrantId: _strangerGrant,
              ),
            ),
            'queue_item_id': 's20uStrangerItem',
          }),
        });
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'a reupload_source record explains an intermediate v3 scope',
      () async {
        final scope = scopeFor(_local, {
          ...context,
          'connection_id': _middleConnection,
          'writer_epoch': 6,
        });
        await v3(scope, 'reuploaded', identity: 'reupload:req:3');
        await store.setMeta(
          v3ReuploadSourceKey(scope, 'reuploaded'),
          jsonEncode({
            'source_id': 'report-1',
            'initial_identity': 'reupload:req:3',
            'resolved_identity': null,
            'project_namespace': _namespace,
            'owner': _owner,
            'contributor_fingerprint': _fingerprint,
            'local_dataset_id': _local,
            'dataset_key': _dataset,
            'consent_grant_id': _grant,
            'connection_id': _middleConnection,
            'writer_epoch': 6,
          }),
        );
        await expectPass(verdict());
      },
    );

    test(
      'a reupload_source record with another identity does not explain',
      () async {
        final scope = scopeFor(_local, {
          ...context,
          'connection_id': _middleConnection,
          'writer_epoch': 6,
        });
        await v3(scope, 'reuploadedMismatch', identity: 'reupload:req:9');
        await store.setMeta(
          v3ReuploadSourceKey(scope, 'reuploadedMismatch'),
          jsonEncode({
            'source_id': 'report-1',
            'initial_identity': 'reupload:req:3',
            'resolved_identity': null,
            'project_namespace': _namespace,
            'owner': _owner,
            'contributor_fingerprint': _fingerprint,
            'local_dataset_id': _local,
            'dataset_key': _dataset,
            'consent_grant_id': _grant,
            'connection_id': _middleConnection,
            'writer_epoch': 6,
          }),
        );
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'requeueForReupload followed by setIdentity still explains the item',
      () async {
        final scope = scopeFor(_local, {
          ...context,
          'connection_id': _middleConnection,
          'writer_epoch': 6,
        });
        final queue = V3SourceQueue(
          store.db,
          scope,
          current: (_) async => true,
        );
        await queue.initialize();
        expect(
          await queue.requeueForReupload(
            'report-resolved',
            'reupload:r:1',
            (tx) async {},
            attribution: {
              'project_namespace': _namespace,
              'owner': _owner,
              'contributor_fingerprint': _fingerprint,
              'local_dataset_id': _local,
              'dataset_key': _dataset,
              'consent_grant_id': _grant,
              'connection_id': _middleConnection,
              'writer_epoch': 6,
            },
          ),
          isTrue,
        );
        final itemId = (await queue.pending()).single['item_id'] as String;
        await expectPass(verdict());
        await queue.setIdentity(itemId, 'f' * 64, 'ready');
        await expectPass(verdict());
      },
    );

    test(
      'a reupload_source record whose resolved_identity disagrees does not explain',
      () async {
        final scope = scopeFor(_local, {
          ...context,
          'connection_id': _middleConnection,
          'writer_epoch': 6,
        });
        final queue = V3SourceQueue(
          store.db,
          scope,
          current: (_) async => true,
        );
        await queue.initialize();
        expect(
          await queue.requeueForReupload(
            'report-resolved-bad',
            'reupload:r:2',
            (tx) async {},
            attribution: {
              'project_namespace': _namespace,
              'owner': _owner,
              'contributor_fingerprint': _fingerprint,
              'local_dataset_id': _local,
              'dataset_key': _dataset,
              'consent_grant_id': _grant,
              'connection_id': _middleConnection,
              'writer_epoch': 6,
            },
          ),
          isTrue,
        );
        final itemId = (await queue.pending()).single['item_id'] as String;
        await queue.setIdentity(itemId, 'f' * 64, 'ready');
        final key = v3ReuploadSourceKey(scope, itemId);
        final stored =
            jsonDecode((await store.meta(key))!) as Map<String, Object?>;
        stored['resolved_identity'] = 'e' * 64;
        await store.setMeta(key, jsonEncode(stored));
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    Future<void> reuploadCase({
      required String itemId,
      required Map<String, Object?> changes,
      String identity = 'reupload:req:3',
      String sourceId = 'report-1',
    }) async {
      final scope = scopeFor(_local, {
        ...context,
        'connection_id': _middleConnection,
        'writer_epoch': 6,
      });
      await v3(scope, itemId, identity: identity, reportId: sourceId);
      await store.setMeta(
        v3ReuploadSourceKey(scope, itemId),
        jsonEncode({
          'source_id': sourceId,
          'initial_identity': identity,
          'resolved_identity': null,
          'project_namespace': _namespace,
          'owner': _owner,
          'contributor_fingerprint': _fingerprint,
          'local_dataset_id': _local,
          'dataset_key': _dataset,
          'consent_grant_id': _grant,
          'connection_id': _middleConnection,
          'writer_epoch': 6,
          ...changes,
        }),
      );
    }

    test(
      'a reupload_source record with another source does not explain',
      () async {
        await reuploadCase(
          itemId: 'reuploadWrongSource',
          sourceId: 'report-1',
          changes: {'source_id': 'report-other'},
        );
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'a reupload_source record with another owner does not explain',
      () async {
        await reuploadCase(
          itemId: 'reuploadWrongOwner',
          changes: {'owner': _strangerGrant},
        );
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'a reupload_source record for an unknown local does not explain',
      () async {
        await reuploadCase(
          itemId: 'reuploadUnknownLocal',
          changes: {'local_dataset_id': _unknownLocal},
        );
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'a reupload_source record with a future epoch does not explain',
      () async {
        await reuploadCase(
          itemId: 'reuploadFutureEpoch',
          changes: {'writer_epoch': 99},
        );
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test(
      'a reupload_source record with a mismatched scope does not explain',
      () async {
        await reuploadCase(
          itemId: 'reuploadWrongScope',
          changes: {'writer_epoch': 5},
        );
        // The queue row uses epoch 6, so the stored epoch 5 no longer hashes to
        // its scope.
        await expectReject(verdict(), ReconfirmationQueueReason.v3Unexplained);
      },
    );

    test('a live current-tuple row with an old epoch is still P1', () async {
      await journal('currentOldEpoch', epoch: 4);
      await outbox('currentOldEpoch');
      await expectReject(verdict(), ReconfirmationQueueReason.sendableForeign);
    });

    test('the fence original epoch must precede the current epoch', () async {
      await expectReject(
        verdict(originalContext: {...original, 'writer_epoch': 8}),
        ReconfirmationQueueReason.contextInvalid,
      );
    });
  });

  test(
    'issue 179: an old dataset_key scope passes only when explained',
    () async {
      await store.setMeta('local_dataset_id', _local);
      await journal(
        'oldDatasetJ',
        connection: _oldConnection,
        epoch: 5,
        grant: _oldGrant,
        dataset: _oldDataset,
        reportId: 'report-old-dataset',
      );
      await store.transaction(
        (tx) => applyPreviousOfficialAccountDeletionIn(
          tx,
          project: _namespace,
          ownerFingerprint: _fingerprint,
          localDataset: _local,
          previousDatasets: {_oldDataset},
        ),
      );
      await store.rotateDataset(
        'official_account_change',
        newDatasetId: _newLocal,
      );
      final oldScope = v3NormalQueueScope(
        namespace: _namespace,
        owner: _owner,
        local: _local,
        context: {
          ...context,
          'connection_id': _oldConnection,
          'writer_epoch': 5,
          'dataset_key': _oldDataset,
          'consent_grant_id': _oldGrant,
        },
      );
      await v3(
        oldScope,
        'oldDatasetItem',
        reportId: 'report-old-dataset',
        identity: 'oldDatasetIdentity',
      );
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,'
        'key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': v3StateScope(
          owner: _owner,
          dataset: _oldDataset,
          local: _local,
        ),
        'key': 'capture_link:$oldScope:oldDatasetJ',
        'value': jsonEncode({
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _oldDataset,
              localDatasetId: _local,
              consentGrantId: _oldGrant,
            ),
          ),
          'queue_item_id': 'oldDatasetItem',
        }),
      });
      await expectPass(verdict(local: _newLocal));
      await store.db.delete('v3_client_state');
      await expectReject(
        verdict(local: _newLocal),
        ReconfirmationQueueReason.v3Unexplained,
      );
    },
  );

  test('same connection requires the matching fence context', () async {
    await expectReject(
      verdict(originalContext: {...context, 'writer_epoch': 6}),
      ReconfirmationQueueReason.contextInvalid,
    );
    await expectReject(
      verdict(originalContext: {...context, 'consent_grant_id': _oldGrant}),
      ReconfirmationQueueReason.contextInvalid,
    );
  });

  test('missing context fields name queue_context_invalid', () async {
    await expectReject(
      verdict(ctx: {...context, 'writer_epoch': '7'}),
      ReconfirmationQueueReason.contextInvalid,
    );
  });
}
