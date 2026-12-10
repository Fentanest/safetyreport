import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/metadata.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/ownership_pending.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fake_account.dart';
import '../sharing_fixture.dart';
import '../uploader_test.dart' show FakeGate, FakeTokens;

const _url = 'https://example.supabase.co';
const _owner = 'synthetic-owner';
const _local = 'synthetic-local';
const _dataset = 'synthetic-dataset';
const _grant = 'synthetic-grant';
const _binding = {
  'connection_id': 'synthetic-connection',
  'writer_epoch': 7,
  'consent_grant_id': _grant,
};
final _raw = 'a' * 64;
final _supplement = 'b' * 64;
final _clientSha = 'c' * 64;

class _Auth extends StubAuthService {
  @override
  Future<String?> sessionUserId() async => _owner;
}

class _Fixture {
  final statements = <SqfliteLoggerSqlEvent>[];
  final scope = ShareUploadScope(
    projectNamespace: projectNamespace(_url),
    ownerId: _owner,
    datasetKey: _dataset,
    localDatasetId: _local,
    consentGrantId: _grant,
  );
  final context = <String, Object?>{
    ..._binding,
    'dataset_key': _dataset,
    'contributor_fingerprint': normalContributor(_owner),
  };
  late final Directory dir;
  late final CommunityStore store;
  late final SqlV3State state;
  Database get db => store.db;
  int revision = 0;

  Future<void> open() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('normal-backlog-batch-');
    final path = '${dir.path}/community.db';
    store = await CommunityStore.open(
      path: path,
      scopeRoot: '$path.scope',
      // Public logger API used by the other SQL budget tests.
      // ignore: experimental_member_use
      factory: SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          type: SqfliteDatabaseFactoryLoggerType.all,
          log: (event) {
            if (event is SqfliteLoggerSqlEvent) statements.add(event);
          },
        ),
      ),
    );
    await store.setContext(context);
    await store.setMeta('local_dataset_id', _local);
    state = SqlV3State(
      db,
      v3StateScope(owner: _owner, dataset: _dataset, local: _local),
    );
    await state.initialize();
  }

  Future<void> close() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  }

  ({String id, int revision}) observation(
    Batch batch,
    String source, {
    String save = 'saved',
    String? blocked,
    String grant = _grant,
    String? sha,
    bool compact = false,
    bool estimate = false,
  }) {
    final version = ++revision;
    final id = 'journal-$version';
    batch.insert('source_journal', {
      ..._binding,
      'event_id': id,
      'project_namespace': scope.projectNamespace,
      'local_dataset_id': _local,
      'dataset_key': _dataset,
      'contributor_fingerprint': context['contributor_fingerprint'],
      'consent_grant_id': grant,
      'source_report_id': source,
      'source_revision': version,
      'event_type': 'completed_observation',
      'captured_at': DateTime.utc(2026, 11, 1, 0, 0, version).toIso8601String(),
      'capture_trigger': estimate ? fineEstimateResendTrigger : 'realtime',
      'schema_version': 1,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': _clientSha,
      'eligible': 1,
      'personal_save_state': save,
      'blocked_reason': blocked,
      'raw_event_json': jsonEncode({
        'compact': compact,
        'raw': {
          'sha256': sha ?? _raw,
          if (!compact) ...{'fetched_at': '2026-11-01', 'source': 'test'},
        },
        'supplement_sha256': _supplement,
      }),
    });
    return (id: id, revision: version);
  }

  void put(Batch batch, String key, Map<String, Object?> value) =>
      putJson(batch, key, jsonEncode(value));

  void putJson(Batch batch, String key, String value) {
    batch.insert('v3_client_state', {
      'scope': state.scope,
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  void evidence(
    Batch batch,
    String source,
    ({String id, int revision}) origin, {
    String receiptState = 'published',
    String? clientSha,
    String kind = 'tracked',
    String grant = _grant,
    String? headPadding,
  }) {
    final id = 'v3-$source';
    final event = {
      'event_id': id,
      'source_report_id': source,
      'source_revision': 1,
      'raw': {'sha256': _raw},
      'supplement_sha256': _supplement,
      'client_observation_sha256': ?clientSha,
    };
    final binding = {..._binding, 'consent_grant_id': grant};
    final body = <String, Object?>{
      ...binding,
      'protocol': 3,
      'contract': 'community-ingest-v3',
      'purpose': 'upload',
      'account_id': _owner,
      'dataset_key': _dataset,
      'request_id': 'req-$source',
      'events': [event],
    };
    final witness = {
      'journal_event_id': origin.id,
      'journal_revision': origin.revision,
      'raw_sha256': _raw,
      'supplement_sha256': _supplement,
    };
    final content = {
      'source_report_key': v3SourceKey(source),
      'raw_sha256': _raw,
      'supplement_sha256': _supplement,
      'content_revision': 1,
    };
    final receipt = {
      'event_id': id,
      'receipt_id': 'receipt-$source',
      'content': content,
      '_validated': true,
      'attested': true,
      'state': receiptState,
    };
    final digest = v3HashForRequest(body);
    put(batch, 'head:$source', {
      'revision': 1,
      'event': event,
      'padding': ?headPadding,
    });
    put(batch, 'rev:$source', {'max': 1});
    put(batch, 'observation:$id', {...witness, 'source_revision': 1});

    if (kind == 'hold') {
      put(batch, '$v3OwnershipUnconfirmed$id', {
        ...v3WriteIdentity(id, body)!,
        ...witness,
        'awaiting_renewal': true,
      });
      put(batch, 'renewal:$id', {'code': 'ownership_blocked', 'body': body});
      return;
    }
    if (kind == 'recovered') {
      put(batch, 'batch:$id', body);
      put(batch, 'binding_recovery:$id', {
        'request_id': body['request_id'],
        'request_digest': digest,
        'account_id': _owner,
        'dataset_key': _dataset,
        'binding': compactV3Binding(body),
        'event': {
          'event_id': id,
          'source_report_id': source,
          'source_revision': 1,
          'raw_sha256': _raw,
          'supplement_sha256': _supplement,
        },
        'receipt': receipt,
      });
      return;
    }
    put(batch, 'tracking:$id', {
      'event_id': id,
      'account_id': _owner,
      'dataset_key': _dataset,
      'purpose': 'upload',
      'head_namespace': '',
      'binding': binding,
      'event': event,
      'request_id': body['request_id'],
      'request_digest': kind == 'corrupt' ? 'corrupt' : digest,
      if (kind == 'superseded') 'disposition': 'serverSuperseded',
      'ack': {
        'protocol': 3,
        'request_id': body['request_id'],
        'request_digest': digest,
        'results': [
          {
            'event_id': id,
            'receipt_id': receipt['receipt_id'],
            'content': content,
            'attested': true,
            'durable': true,
            'status': kind == 'superseded' ? 'superseded' : 'stored',
          },
        ],
      },
    });
    if (kind != 'superseded') put(batch, 'receipt:$id', receipt);
    if (kind == 'corrupt') {
      put(
        batch,
        'completion_ref:${normalObligationScope(scope)}:${v3SourceKey(source)}',
        witness,
      );
    }
  }

  Future<void> seedHistory(int completed, {int pending = 0}) async {
    final batch = db.batch();
    for (var i = 0; i < completed + pending; i++) {
      final source = 'source-${i.toString().padLeft(5, '0')}';
      final row = observation(batch, source);
      if (i < completed) evidence(batch, source, row);
    }
    await batch.commit(noResult: true);
  }

  Future<NormalUploadBacklog> read({bool Function()? isCancelled}) =>
      readNormalUploadBacklog(
        db: db,
        namespace: scope.projectNamespace,
        local: _local,
        context: context,
        owner: _owner,
        isCancelled: isCancelled,
      );

  // Reference path uses the original point reads, including the published
  // receipt lookup and the receipt-less unconfirmed classifications.
  Future<NormalUploadBacklog> readIndividually() async {
    final rows = await db.rawQuery(
      '''SELECT $normalObservationColumns,j.personal_save_state,j.blocked_reason
      FROM source_journal j WHERE $normalJournalScope
      AND j.source_revision = (
        SELECT MAX(k.source_revision) FROM source_journal k
        WHERE k.project_namespace=j.project_namespace AND k.local_dataset_id=j.local_dataset_id
        AND k.dataset_key=j.dataset_key AND k.contributor_fingerprint=j.contributor_fingerprint
        AND k.consent_grant_id=j.consent_grant_id AND k.source_report_id=j.source_report_id)
      ORDER BY j.source_report_id''',
      normalJournalArgs(scope),
    );
    var complete = 0, published = 0, unconfirmed = 0, blocked = 0, awaiting = 0;
    String? oldest;
    for (final row in rows) {
      if (row['personal_save_state'] != 'saved') {
        awaiting++;
        continue;
      }
      if (row['blocked_reason'] != null) {
        blocked++;
        continue;
      }
      final observation = NormalObservation.tryRead(row);
      final proof = observation == null
          ? null
          : await normalCompletionReference(
              db: db,
              state: state,
              scope: scope,
              observation: observation,
            );
      if (proof != null) {
        complete++;
        final key = proof['receipt_key'] as String;
        final stored = await state.read(key);
        final receipt = key.startsWith('binding_recovery:')
            ? (stored?['receipt'])
            : stored;
        if (receipt is Map && receipt['state'] == 'published') published++;
        continue;
      }
      final pointer = await state.read(
        'completion_ref:${normalObligationScope(scope)}:${v3SourceKey(row['source_report_id'] as String)}',
      );
      if (pointer != null &&
              pointer['journal_event_id'] == row['event_id'] &&
              pointer['journal_revision'] == row['source_revision'] &&
              pointer['raw_sha256'] == row['raw_sha256'] &&
              pointer['supplement_sha256'] == row['supplement_sha256'] ||
          observation != null &&
              (await normalSupersededEventForObservation(
                        state,
                        scope,
                        observation,
                      ) !=
                      null ||
                  await normalOwnershipHoldForObservation(
                        state,
                        scope,
                        observation,
                      ) !=
                      null)) {
        unconfirmed++;
      }
      final captured = row['captured_at'] as String;
      if (oldest == null || captured.compareTo(oldest) < 0) oldest = captured;
    }
    return NormalUploadBacklog(
      owed: rows.length,
      completed: complete,
      published: published,
      blocked: blocked,
      awaitingPersonalSave: awaiting,
      unconfirmed: unconfirmed,
      oldest: oldest,
    );
  }
}

Object _fields(NormalUploadBacklog b) => (
  owed: b.owed,
  completed: b.completed,
  published: b.published,
  pending: b.pending,
  blocked: b.blocked,
  awaiting: b.awaitingPersonalSave,
  unconfirmed: b.unconfirmed,
  serverProcessing: b.serverProcessing,
  cannotSend: b.cannotSend,
  oldest: b.oldest,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture f;
  setUp(() async {
    f = _Fixture();
    await f.open();
  });
  tearDown(() => f.close());

  test(
    'batched backlog preserves original evidence and lineage results',
    () async {
      final b = f.db.batch();
      f.evidence(b, 'published', f.observation(b, 'published'));
      f.evidence(
        b,
        'not-public',
        f.observation(b, 'not-public'),
        receiptState: 'not_public',
      );
      f.observation(b, 'pending');
      f.observation(b, 'blocked', blocked: 'synthetic');
      f.observation(b, 'awaiting', save: 'pending');
      f.evidence(b, 'compact', f.observation(b, 'compact', compact: true));
      f.evidence(
        b,
        'recovered',
        f.observation(b, 'recovered'),
        kind: 'recovered',
      );
      f.evidence(b, 'corrupt', f.observation(b, 'corrupt'), kind: 'corrupt');
      f.evidence(
        b,
        'superseded',
        f.observation(b, 'superseded'),
        kind: 'superseded',
      );
      f.evidence(b, 'hold', f.observation(b, 'hold'), kind: 'hold');
      f.evidence(b, 'aba', f.observation(b, 'aba'));
      f.observation(b, 'aba', sha: 'd' * 64);
      f.observation(b, 'aba');
      f.evidence(b, 'failed-b', f.observation(b, 'failed-b'));
      f.observation(b, 'failed-b', sha: 'd' * 64, save: 'failed');
      f.observation(b, 'failed-b');
      f.evidence(
        b,
        'estimate-matching',
        f.observation(b, 'estimate-matching', estimate: true),
        clientSha: _clientSha,
      );
      f.evidence(
        b,
        'estimate-mismatch',
        f.observation(b, 'estimate-mismatch', estimate: true),
        clientSha: 'd' * 64,
      );
      f.evidence(
        b,
        'grant-origin',
        f.observation(b, 'grant-origin', grant: 'other-grant'),
      );
      f.observation(b, 'grant-origin');
      f.evidence(
        b,
        'grant-binding',
        f.observation(b, 'grant-binding'),
        grant: 'other-grant',
      );
      f.observation(b, 'grant-excluded', grant: 'other-grant');
      f.evidence(
        b,
        'oversized',
        f.observation(b, 'oversized'),
        headPadding: 'x' * (3 * 1024 * 1024),
      );
      f.evidence(b, 'bad-json', f.observation(b, 'bad-json'));
      f.putJson(b, 'repair:v3-bad-json', '{not-json');
      await b.commit(noResult: true);
      final expected = await f.readIndividually();
      expect(_fields(expected), (
        owed: 18,
        completed: 6,
        published: 5,
        pending: 8,
        blocked: 1,
        awaiting: 1,
        unconfirmed: 3,
        serverProcessing: 0,
        cannotSend: 0,
        oldest: '2026-11-01T00:00:03.000Z',
      ));
      expect(_fields(await f.read()), _fields(expected));
    },
  );

  for (final size in [100, 1000]) {
    test('batches $size completed obligations and five pending', () async {
      await f.seedHistory(size, pending: 5);
      f.statements.clear();
      final clock = Stopwatch()..start();
      final actual = await f.read();
      final batchMs = clock.elapsedMilliseconds;
      final batchSql = f.statements.length;
      expect(f.statements.every((e) => e.transactionId == null), isTrue);
      // One schema probe plus four SQL statements per 256-row page
      // (page scan, first state batch, observation body batch, second state
      // batch), plus at most one trailing empty page on an exact boundary.
      expect(batchSql, lessThanOrEqualTo(1 + 4 * ((size + 5 + 255) ~/ 256) + 1));
      expect(batchSql, lessThan(size));
      expect(batchSql, lessThanOrEqualTo(500));

      f.statements.clear();
      clock.reset();
      final expected = await f.readIndividually();
      final singleMs = clock.elapsedMilliseconds;
      final singleSql = f.statements.length;
      expect(singleSql, greaterThanOrEqualTo(size * 12));
      expect(_fields(actual), _fields(expected));
      expect(actual.completed, size);
      expect(actual.pending, 5);
      // ignore: avoid_print
      print(
        'backlog $size + 5: batched $batchSql SQL / ${batchMs}ms, single $singleSql SQL / ${singleMs}ms',
      );
    });
  }

  for (final throughStatus in [false, true]) {
    test(
      'cancel after first page via ${throughStatus ? 'uploadStatus' : 'backlog'}',
      () async {
        await f.seedHistory(450);
        final priorAuth = CommunityAuthService.instance;
        final priorBranch = CommunityUploader.stagingBranchForTest;
        CommunityAuthService.instance = _Auth();
        CommunityUploader.stagingBranchForTest = true;
        addTearDown(() {
          CommunityAuthService.instance = priorAuth;
          CommunityUploader.stagingBranchForTest = priorBranch;
        });
        final uploader = CommunityUploader(
          sharing: AllowedSharing(),
          gate: FakeGate(),
          tokens: FakeTokens(),
          appMode: () async => AppMode.standalone,
          supabaseUrl: _url,
          publishableKey: 'synthetic',
          clientVersion: 'test',
          openStore: () async => f.store,
        );
        f.statements.clear();
        bool cancelled() =>
            f.statements
                .where(
                  (e) => e.sql.contains(
                    'FROM wanted w CROSS JOIN v3_client_state s',
                  ),
                )
                .length >=
            2;
        await expectLater(
          throughStatus
              ? uploader.uploadStatus(isCancelled: cancelled)
              : f.read(isCancelled: cancelled),
          throwsA(isA<NormalUploadBacklogCancelled>()),
        );
        final pages = f.statements.where(
          (e) => e.sql.contains('COLLATE BINARY LIMIT 256'),
        );
        final stateBatches = f.statements.where(
          (e) => e.sql.contains('FROM wanted w CROSS JOIN v3_client_state s'),
        );
        final bodyBatches = f.statements.where(
          (e) => e.sql.contains('WITH validated AS MATERIALIZED'),
        );
        expect(pages, hasLength(1));
        expect(stateBatches, hasLength(2));
        expect(bodyBatches, hasLength(1));
        final queryCount = f.statements.length;
        if (!throughStatus) expect(queryCount, 5);
        // ignore: avoid_print
        print(
          'cancel ${throughStatus ? 'uploadStatus' : 'backlog'}: $queryCount SQL, one page',
        );
        expect((await f.read()).completed, 450);
      },
    );
  }
}
