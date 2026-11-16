// D117 / INT-P2-A: B9 recovery of a 2.6.4 `schema_invalid` dead_letter row.
//
// P0 seed shape = real 2.6.4 capture output. P1 legacy transfer characterization (always sealed for real
// raw rows). P2 recovery = v3 stored-source discovery (not the legacy transfer) re-sends the report from the
// personal DB's original raw; negatives = what cannot recover. Staging flavor only (needs the staging seed).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawCanonicalHash;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash, v3SourceKey;
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/staging/seed_fixture.dart';
import '../community/v3/upload_test.dart' as fixture;
import '../support/kakao_owner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  if (!isStagingBuild) {
    test(
      'B9 recovery tests run on the staging flavor only',
      () {},
      skip: 'staging flavor only',
    );
    return;
  }
  late Directory dir;
  // The app's store open with this test's explicit creation scope root (never guessed on a host).
  Future<CommunityStore> openStore() => CommunityStore.open(scopeRoot: '${dir.path}/scope');
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_b9_recovery_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest((await CommunityStore.open(scopeRoot: '${dir.path}/scope')).path);
    await dir.delete(recursive: true);
  });

  const requiredKeys = [
    'address',
    'agency_name',
    'amount',
    'category',
    'completed_date',
    'disposition',
    'location',
    'manager_name',
    'report_date',
    'status',
    'status_raw',
    'vehicle_raw',
    'violation_law',
    'source_agency_code',
    'rating',
  ];
  const allKeys = [...requiredKeys, 'fine_estimate'];
  const events = [
    stagingB9RejectedEvent,
    stagingB9OtherDeadEvent,
    stagingB9PendingEvent,
  ];

  Future<Map<String, Object?>> journal(CommunityStore store, String id) async =>
      (await store.db.query(
        'source_journal',
        where: 'event_id=?',
        whereArgs: [id],
      )).single;

  Future<LegacyOutbox> legacyOf(CommunityStore store) async {
    final dataset = datasetKeyForOfficialId('staging-fixture');
    await store.setMeta('v3_activation:owner/$dataset', jsonEncode({}));
    final legacy = LegacyOutbox(
      sqlState: (tx, scope) => SqlV3State(tx, scope),
      db: store.db,
      scope: LegacyScope(
        owner: '33333333-3333-4333-8333-333333333333',
        dataset: dataset,
        local: await store.localDatasetId(),
        fingerprint: 'fp',
        binding: const {
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'consent_grant_id': '66666666-6666-4666-8666-666666666666',
          'writer_epoch': 1,
        },
      ),
      current: (_) async => true,
      load: loadStoredRawSnapshot,
    );
    await legacy.initialize();
    return legacy;
  }

  Future<V3SourceQueue> queueOf(CommunityStore store, String scope) async {
    final q = V3SourceQueue(store.db, scope, current: (_) async => true);
    await q.initialize();
    return q;
  }

  Future<V3OutboxDrain> drain(
    V3SourceQueue q, {
    Set<String> excluded = const {},
  }) async => collectV3OutboxInputs(
    source: V3StoredSource(
      db: await LocalDbService.db,
      current: () async => true,
    ),
    queue: q,
    excludedSourceKeys: excluded,
  );

  group('P0 seed rows have the real 2.6.4 capture shape', () {
    test(
      'observation = buildPayload 15 keys, no extras; hashes line up',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final db = await LocalDbService.db;
        final contract =
            jsonDecode(
                  File(
                    'contracts/community-ingest/observation.schema.json',
                  ).readAsStringSync(),
                )
                as Map;
        expect(contract['required'], unorderedEquals(requiredKeys));
        expect(contract['additionalProperties'], false);
        for (final id in events) {
          final row = await journal(store, id);
          final observation = (jsonDecode(row['payload_json'] as String) as Map)
              .cast<String, Object?>();
          for (final k in requiredKeys) {
            expect(
              observation.containsKey(k),
              isTrue,
              reason: '$id missing $k',
            );
          }
          expect(
            observation.keys.toSet().difference(allKeys.toSet()),
            isEmpty,
            reason: '$id extra keys',
          );
          expect(row['payload_sha256'], rawCanonicalHash(observation));
          final event = (jsonDecode(row['raw_event_json'] as String) as Map)
              .cast<String, Object?>();
          expect(event['client_observation'], observation);
          expect(
            event['client_observation_sha256'],
            rawCanonicalHash(observation),
          );
          expect(event['supplement_sha256'], v3Hash(event['supplement']));
          final stored = (await db.query(
            'report_detail_raw',
            where: 'ID=?',
            whereArgs: [row['source_report_id']],
          )).single;
          expect((event['raw'] as Map)['sha256'], stored['raw_sha256']);
        }
      },
    );
  });

  group('P1 the legacy transfer seals every real raw row (characterization)', () {
    test(
      'rejected, other dead_letter and pending rows: sealed/raw_evidence_missing, nothing queued, rows untouched',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final legacy = await legacyOf(store);
        final before = {for (final id in events) id: await journal(store, id)};
        final outboxBefore = await store.db.query(
          'outbox',
          orderBy: 'event_id',
        );
        for (final id in events) {
          final physical =
              (await store.db.rawQuery(
                    'SELECT rowid r FROM outbox WHERE event_id=?',
                    [id],
                  )).single['r']
                  as int;
          expect(await legacy.process(physical), 'sealed', reason: id);
        }
        final decisions = await store.db.query('legacy_outbox_disposition');
        expect(decisions, hasLength(3));
        for (final d in decisions) {
          expect(d['decision'], 'sealed');
          expect(
            jsonDecode(d['value'] as String)['reason'],
            'raw_evidence_missing',
          );
        }
        expect(await store.db.query('v3_source_queue'), isEmpty);
        expect(
          await store.db.query('outbox', orderBy: 'event_id'),
          outboxBefore,
        );
        for (final id in events) {
          expect(await journal(store, id), before[id]);
        }
        // without a historical-owner proof (none exists for 2.6.4 rows) the summary line is the 'unknown' one;
        // the 'sealed' line (reworded by D117) needs an origin proof and is covered by upload_panel_test
        final summary = await LegacyOutbox.summary(
          store.db,
          v3StateScope(
            owner: '33333333-3333-4333-8333-333333333333',
            dataset: datasetKeyForOfficialId('staging-fixture'),
            local: await store.localDatasetId(),
          ),
        );
        expect(
          summary.lines.join(' '),
          contains('이전 버전에서 보낸 기록 3건은 어느 계정의 것인지 확인하지 못해 그대로 두었어요. 신고는 휴대폰에 저장된 내용으로 다시 확인해서 올려요.'),
        );
      },
    );
  });

  group('P2 recovery is the v3 stored-source discovery', () {
    test(
      'sealed row, same DB: discovery queues the report ready/pending, upload ACKs, rediscovery adds nothing',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final legacy = await legacyOf(store);
        final physical =
            (await store.db.rawQuery(
                  'SELECT rowid r FROM outbox WHERE event_id=?',
                  [stagingB9RejectedEvent],
                )).single['r']
                as int;
        expect(await legacy.process(physical), 'sealed');

        final q = await queueOf(store, 'b9-scope');
        final first = await drain(q);
        final input = first.inputs.singleWhere(
          (i) => i['source_report_id'] == stagingB9ReportId,
        );
        final queued = await store.db.query(
          'v3_source_queue',
          where: 'source_id=?',
          whereArgs: [stagingB9ReportId],
        );
        expect(queued.single['source_state'], 'ready');
        expect(queued.single['delivery'], 'pending');
        // same original raw as the 2.6.4 journal row and the personal DB; no client report number on the wire
        final rejectedRaw =
            (jsonDecode(
                      (await journal(
                            store,
                            stagingB9RejectedEvent,
                          ))['raw_event_json']
                          as String,
                    )
                    as Map)['raw']
                as Map;
        expect((input['raw'] as Map)['sha256'], rejectedRaw['sha256']);
        expect(input.containsKey('report_number'), isFalse);

        final state = fixture.Memory(), api = fixture.Api();
        final lane = V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          state: state,
          api: api,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
        );
        final result = await lane.run(
          inputs: first.inputs,
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        expect(result['acked'], first.inputs.length);
        final sentIds = [
          for (final b in api.sent)
            for (final e in b['events'] as List) (e as Map)['source_report_id'],
        ];
        expect(sentIds, contains(stagingB9ReportId));
        await q.acknowledge(first.deliveredIds);

        final again = await drain(q);
        expect(again.inputs, isEmpty);
        expect(
          await store.db.query(
            'v3_source_queue',
            where: 'source_id=?',
            whereArgs: [stagingB9ReportId],
          ),
          hasLength(1),
          reason: 'no duplicate queue row for the same identity',
        );
        // the original rows stay as 2.6.4 left them (no closure table, D117)
        expect(
          (await store.db.query(
            'outbox',
            where: 'event_id=?',
            whereArgs: [stagingB9RejectedEvent],
          )).single['state'],
          'dead_letter',
        );
      },
    );

    test(
      'cannot recover: the original raw is gone from the personal DB',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final legacy = await legacyOf(store);
        final physical =
            (await store.db.rawQuery(
                  'SELECT rowid r FROM outbox WHERE event_id=?',
                  [stagingB9RejectedEvent],
                )).single['r']
                as int;
        await legacy.process(physical);
        final db = await LocalDbService.db;
        await db.delete(
          'report_detail_raw',
          where: 'ID=?',
          whereArgs: [stagingB9ReportId],
        );
        final q = await queueOf(store, 'b9-missing');
        final result = await drain(q);
        expect(
          result.inputs.map((i) => i['source_report_id']),
          isNot(contains(stagingB9ReportId)),
        );
        final row = (await store.db.query(
          'v3_source_queue',
          where: 'source_id=?',
          whereArgs: [stagingB9ReportId],
        )).single;
        expect(v3FinalSourceStates, contains(row['source_state']));
        expect(
          (await store.db.query(
            'outbox',
            where: 'event_id=?',
            whereArgs: [stagingB9RejectedEvent],
          )).single['state'],
          'dead_letter',
        );
      },
    );

    test(
      'cannot recover: an ownership-excluded report is never sent',
      () async {
        await seedStagingFixture(openStore: openStore);
        final store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
        final q = await queueOf(store, 'b9-excluded');
        final result = await drain(
          q,
          excluded: {v3SourceKey(stagingB9ReportId)},
        );
        expect(
          result.inputs.map((i) => i['source_report_id']),
          isNot(contains(stagingB9ReportId)),
        );
        expect(
          result.inputs,
          isNotEmpty,
        ); // the other fixture reports still flow
        expect(
          (await store.db.query(
            'v3_source_queue',
            where: 'source_id=?',
            whereArgs: [stagingB9ReportId],
          )).single['delivery'],
          'delivered',
        );
      },
    );
  });
}
