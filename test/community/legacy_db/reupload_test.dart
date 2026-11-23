import '../sharing_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixture_support.dart' as f;

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic-token');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  CommunityStore? store;
  late String path;
  final sent = <Map<String, dynamic>>[];
  final advertisements = <Map<String, Object?>?>[];

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 'synthetic-token',
        'refresh_token': 'synthetic-refresh',
        'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        'user_id': 'synthetic-owner',
        'display_name': 'synthetic',
        'has_email': false,
        'connected_at': null,
        'state': 'active',
      }),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (_) async => null);
    dir = await Directory.systemTemp.createTemp('sr-m5-synthetic-');
    await databaseFactory.setDatabasesPath(dir.path);
    path = '${dir.path}/community.db';
    store = null;
    sent.clear();
    advertisements.clear();
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      expect(advertisements, isNotEmpty, reason: 'unexpected capability fetch');
      return advertisements.removeAt(0);
    };
  });
  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
    await dir.delete(recursive: true);
  });

  CommunityUploader uploader() => CommunityUploader(sharing: AllowedSharing(),
    gate: _Gate(),
    tokens: _Tokens(),
    appMode: () async => AppMode.standalone,
    supabaseUrl: f.origin,
    publishableKey: 'synthetic-public-key',
    clientVersion: '2.7.0',
    openStore: () async => store!,
    random: Random(8),
    // Freeze due-time and skip request pacing only; selection/ACK SQL stays real.
    now: () => DateTime.utc(2026, 11, 1),
    sleep: (_) async {},
    httpClient: MockClient((request) async {
      final bodyBytes = request.headers['content-encoding'] == 'gzip'
          ? gzip.decode(request.bodyBytes)
          : request.bodyBytes;
      final body = (jsonDecode(utf8.decode(bodyBytes)) as Map)
          .cast<String, dynamic>();
      sent.add(body);
      return http.Response(
        jsonEncode({
          'protocol': body['protocol'],
          'request_id': 'synthetic-request-${sent.length}',
          'results': [
            for (final event in body['events'] as List)
              {
                'event_id': event['event_id'],
                'status': 'accepted',
                'durable': true,
                'receipt_id': f.receipt,
                'projection_status': 'published',
              },
          ],
        }),
        200,
      );
    }),
  );

  Future<void> reopen() async {
    await CommunityStore.closeForTest(path);
    store = await CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi);
  }

  // Mixed release data is made by applying 2.6.x's historical initialization
  // to a seeded 2.5.2 DB, then appending new rows, before opening current code.
  Future<Database> oldDatabase(String label) async {
    final db = await f.createCommunity(
      path,
      label == 'mixed-2.5.2-to-2.6.4' ? 'v2.5.2' : label,
    );
    await f.seedJournal(db);
    if (label == 'mixed-2.5.2-to-2.6.4') {
      await f.applyHistorical(db, 'v2.6.4');
      await f.seedJournal(db, prefix: 'new-');
    }
    return db;
  }

  Set<String> sentIds() => {
    for (final body in sent)
      for (final event in body['events'] as List) event['event_id'] as String,
  };

  final labels = [...f.sources.keys, 'mixed-2.5.2-to-2.6.4'];
  for (final label in labels) {
    final mixed = label.startsWith('mixed-');
    final prefixes = ['', if (mixed) 'new-'];
    final expected = {
      for (final prefix in prefixes)
        for (final id in f.selectedLegacy) '$prefix$id',
    };

    test(
      '$label: open/migrate/reopen preserves all historical journal values',
      () async {
        final old = await oldDatabase(label);
        final before = await old.query(
          'source_journal',
          orderBy: 'source_revision',
        );
        final outboxBefore = await f.snapshot(old, 'outbox');
        final runsBefore = await old.query('upload_runs');
        expect(
          await old.rawQuery(
            "SELECT name FROM sqlite_master WHERE name LIKE 'v3_%'",
          ),
          isEmpty,
        );
        await old.close();
        await reopen();
        expect(
          await store!.meta('schema_version'),
          '$communityStoreSchemaVersion',
        );
        expect(await store!.meta('local_dataset_id'), 'synthetic-local');
        expect(await store!.meta('next_revision'), '100');
        final after = await store!.db.query(
          'source_journal',
          orderBy: 'source_revision',
        );
        expect(after.length, before.length);
        for (var i = 0; i < before.length; i++) {
          expect({
            for (final key in before[i].keys) key: after[i][key],
          }, before[i]);
        }
        expect(
          (await store!.db.rawQuery(
            'PRAGMA table_info(source_journal)',
          )).map((r) => r['name']),
          containsAll(['report_number', 'raw_event_json']),
        );
        expect(await f.snapshot(store!.db, 'outbox'), outboxBefore);
        expect(await store!.db.query('upload_runs'), runsBefore);
        await reopen();
        expect(
          await store!.db.query('source_journal', orderBy: 'source_revision'),
          after,
        );
        expect(await f.snapshot(store!.db, 'outbox'), outboxBefore);
        expect(
          (await store!.db.rawQuery(
            'PRAGMA integrity_check',
          )).single.values.single,
          'ok',
        );
        expect(await store!.db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      },
    );

    test(
      '$label: inactive [2] selects exact legacy rows; durable/future/NULL policies',
      () async {
        final old = await oldDatabase(label);
        await old.close();
        await reopen();
        advertisements.add({
          'ingest': {
            'contracts': [2],
          },
        });
        final result = await uploader().requestCommunityUpload('manual');
        expect(
          result.counts['sent'],
          expected.length,
          reason: '${result.result}/${result.errorCode}',
        );
        expect(result.counts['acked'], expected.length);
        expect(sentIds(), expected);
        expect(
          sent.expand((b) => b['events'] as List),
          hasLength(expected.length),
          reason: 'no duplicate submission',
        );
        expect(
          await store!.meta('v3_activation:synthetic-owner/synthetic-dataset'),
          isNull,
        );
        for (final prefix in prefixes) {
          for (final id in ['null-fingerprint', 'foreign-owner']) {
            final row = (await store!.db.query(
              'outbox',
              where: 'event_id=?',
              whereArgs: ['$prefix$id'],
            )).single;
            expect(row['state'], 'blocked');
            expect(row['last_error_code'], 'context_mismatch');
          }
          expect(
            await store!.db.query(
              'outbox',
              where: 'event_id=?',
              whereArgs: ['${prefix}durable'],
            ),
            isEmpty,
          );
          for (final id in ['future', 'later', 'blocked']) {
            expect(
              await store!.db.query(
                'outbox',
                where: 'event_id=?',
                whereArgs: ['$prefix$id'],
              ),
              hasLength(1),
            );
          }
          final raw =
              sent
                      .expand((b) => b['events'] as List)
                      .where((e) => e['event_id'] == '${prefix}raw')
                      .single
                  as Map;
          final hadRaw = label.startsWith('schema-') ? false : true;
          expect(raw.containsKey('raw'), hadRaw);
        }
        // A second manual recovery must not resend confirmed events.
        sent.clear();
        advertisements.add({
          'ingest': {
            'contracts': [2],
          },
        });
        final second = await uploader().requestCommunityUpload('manual');
        expect(second.counts['sent'], 0);
        expect(sent, isEmpty);
      },
    );

    test(
      '$label: [3] seal survives reopen, [2], missing/malformed/[1]/[] and local rotation',
      () async {
        final old = await oldDatabase(label);
        await old.close();
        await reopen();
        final journal = await store!.db.query(
          'source_journal',
          orderBy: 'source_revision',
        );
        final outbox = await f.snapshot(store!.db, 'outbox');
        final responses = <Map<String, Object?>?>[
          {
            'ingest': {
              'contracts': [3],
            },
          },
          {
            'ingest': {
              'contracts': [2],
            },
          },
          null,
          {
            'ingest': {'contracts': 'malformed'},
          },
          {
            'ingest': {
              'contracts': [1],
            },
          },
          {
            'ingest': {'contracts': []},
          },
        ];
        final errors = [
          'attestation_configuration_error',
          'attestation_configuration_error',
          'capability_unavailable',
          'capability_unavailable',
          'capability_unavailable',
          'attestation_configuration_error',
        ];
        for (var i = 0; i < responses.length; i++) {
          advertisements.add(responses[i]);
          final result = await uploader().requestCommunityUpload('manual');
          expect(result.result, 'cooldown');
          expect(result.errorCode, errors[i]);
          expect(result.counts['sent'], 0);
          expect(sent, isEmpty);
          expect(
            await store!.db.query('source_journal', orderBy: 'source_revision'),
            journal,
          );
          expect(await f.snapshot(store!.db, 'outbox'), outbox);
          expect(
            await store!.meta(
              'v3_activation:synthetic-owner/synthetic-dataset',
            ),
            isNotNull,
          );
          await reopen();
          if (i == 0) await store!.rotateDataset('synthetic-restore');
        }
      },
    );

    for (final wideSeal in [false, true]) {
      test(
        '$label: ${wideSeal ? 'old dataset-wide' : 'fingerprint'} seal excludes old rows, keeps NULL dataset selectable',
        () async {
          final old = await oldDatabase(label);
          await old.close();
          await reopen();
          await store!.setMeta(
            'v3_activation:previous-owner/synthetic-dataset',
            jsonEncode({
              'since': f.at,
              if (!wideSeal)
                'contributor_fingerprint': f.context['contributor_fingerprint'],
            }),
          );
          final sealWhere = wideSeal
              ? 'dataset_key IS NOT NULL'
              : 'dataset_key IS NOT NULL AND contributor_fingerprint=?';
          final args = wideSeal
              ? <Object?>[]
              : [f.context['contributor_fingerprint']];
          final sealed = await store!.db.query(
            'source_journal',
            where: sealWhere,
            whereArgs: args,
            orderBy: 'source_revision',
          );
          final ids = sealed.map((r) => r['event_id']).toList();
          final outboxWhere =
              'event_id IN (${List.filled(ids.length, '?').join(',')})';
          final outbox = await f.snapshot(
            store!.db,
            'outbox',
            where: outboxWhere,
            args: ids,
          );
          await store!.rotateDataset('synthetic-owner-change');
          await store!.setContext({
            ...f.context,
            'dataset_key': 'new-unactivated-dataset',
          });
          await reopen();
          advertisements.add({
            'ingest': {
              'contracts': [2],
            },
          });
          final result = await uploader().requestCommunityUpload('manual');
          expect(result.counts['sent'], prefixes.length);
          expect(sentIds(), {
            for (final prefix in prefixes) '${prefix}null-dataset',
          });
          expect(
            await store!.db.query(
              'source_journal',
              where: sealWhere,
              whereArgs: args,
              orderBy: 'source_revision',
            ),
            sealed,
          );
          expect(
            await f.snapshot(
              store!.db,
              'outbox',
              where: outboxWhere,
              args: ids,
            ),
            outbox,
          );
        },
      );
    }
  }

  for (final label in [
    ...f.sources.keys.where((s) => !s.startsWith('schema-')),
    'mixed-2.5.2-to-2.6.4',
  ]) {
    test(
      '$label: historical personal v18 opens; v3 stored-raw discovery selects 1 ready / 4 sources',
      () async {
        final source = label.startsWith('mixed-') ? 'v2.5.2' : label;
        final personalPath = await LocalDbService.getDbPath();
        await f.createPersonal(personalPath, source);
        final historicalPersonal = await databaseFactoryFfi.openDatabase(
          personalPath,
        );
        final before = <String, List<Map<String, Object?>>>{};
        for (final table in [
          'reports',
          'report_detail_raw',
          'report_override',
          'sync_meta',
        ]) {
          before[table] = [
            for (final row in await historicalPersonal.query(table))
              {
                ...row,
                // v18→v19는 기존 값과 원본 BLOB을 보존하고 두 칸만 NULL로 추가한다.
                if (table == 'reports') ...{
                  '보완_첨부사진': null,
                  '보완_첨부파일': null,
                },
              },
          ];
        }
        await historicalPersonal.close();
        final old = await oldDatabase(label);
        await old.close();
        await reopen();
        final personal = await LocalDbService.db;
        expect(await personal.getVersion(), LocalDbService.dbVersion);
        for (final entry in before.entries) {
          expect(
            await personal.query(entry.key),
            entry.value,
            reason:
                'opening the historical DB must preserve ${entry.key}, including raw BLOB bytes',
          );
        }
        expect(await personal.query('reports'), hasLength(4));
        expect(
          (await personal.query(
            'reports',
            where: 'ID=?',
            whereArgs: ['ready'],
          )).single['별점'],
          isNull,
        );
        expect(
          (await personal.query('report_override')).single['value'],
          '합성 사용자 수정',
        );
        final sourceAdapter = V3StoredSource(
          db: personal,
          current: () async => true,
          now: () => DateTime.utc(2026, 11, 1),
        );
        final page = await sourceAdapter.page();
        expect(
          {for (final item in page.items) item.sourceId: item.state},
          {
            'ready': 'ready',
            'missing': 'missing',
            'corrupt': 'corrupt',
            'unsupported': 'unsupported',
          },
        );
        final queue = V3SourceQueue(
          store!.db,
          'synthetic-owner/synthetic-dataset/synthetic-local/binding',
          current: (_) async => true,
        );
        await queue.initialize();
        expect(await queue.captureNext(sourceAdapter), 4);
        final pending = await queue.pending();
        expect(pending, hasLength(4));
        expect(
          pending.where((r) => r['source_state'] == 'ready'),
          hasLength(1),
        );
        expect(pending.map((r) => r['delivery']).toSet(), {'pending'});
        await LocalDbService.closeDb();
        await reopen();
        final reopened = V3SourceQueue(
          store!.db,
          queue.scope,
          current: (_) async => true,
        );
        await reopened.initialize();
        expect(await reopened.pending(), pending);
        expect(
          await reopened.captureNext(
            V3StoredSource(
              db: await LocalDbService.db,
              current: () async => true,
            ),
          ),
          0,
        );
        expect(
          await reopened.pending(),
          pending,
          reason: 'no duplicated or fabricated ACK after reopen',
        );
        expect(
          await store!.db.query('outbox'),
          hasLength(label.startsWith('mixed-') ? 20 : 10),
          reason: 'v3 discovery never consumes the historical legacy outbox',
        );
      },
    );
  }
}
