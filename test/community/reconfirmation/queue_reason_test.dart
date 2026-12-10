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
      await v3(scope, 'handoff', reportId: 'report-handoff');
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
          'storage_scope': v3StateScope(
            owner: _owner,
            dataset: _dataset,
            local: _local,
          ),
          'stage': 'reserved',
          'proof': {
            'project_namespace': _namespace,
            'contributor_fingerprint': _fingerprint,
            'dataset_key': _dataset,
            'local_dataset_id': _local,
            'consent_grant_id': _grant,
            'source_report_id': 'report-handoff',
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
          jsonEncode({'source_id': 'report-1', 'identity': 'reupload:req:3'}),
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
          jsonEncode({'source_id': 'report-1', 'identity': 'reupload:req:3'}),
        );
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

  test('missing context fields name queue_context_invalid', () async {
    await expectReject(
      verdict(ctx: {...context, 'writer_epoch': '7'}),
      ReconfirmationQueueReason.contextInvalid,
    );
  });
}
