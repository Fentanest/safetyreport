// 중립 community.db 판정과 그 판정을 쓰는 복원 경로 3곳의 fail-closed 시험.
//
// - 앱 시작이 먼저 만든 중립 community.db 는 공유 이력이 아니다(false).
// - 공유 흔적·알 수 없는 표/메타·형식 위반·읽기 오류는 하나라도 있으면 true.
//   공유 이력이 있는 DB 를 중립으로 잘못 보는 경우(false-neutral)가 0이어야 한다.
// - fresh 복원·publishPersonalOnly·format 2 recover 가 그 판정을 그대로 쓴다.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/safepeople_adapter.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_service.dart';

import '../support/community_shared_history.dart';

const _datasetKey =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _cloudNamespace = '0123456789abcdef';

Map<String, dynamic>? _contractBaseCache;

Map<String, dynamic> _contractBase() => _contractBaseCache ??= () {
  final contract =
      jsonDecode(File('contracts/safepeople-read-vectors.json').readAsStringSync())
          as Map;
  return jsonDecode(jsonEncode(contract['base'])) as Map<String, dynamic>;
}();

Map<String, dynamic> _restoreEnvelope(String id) {
  final base = jsonDecode(jsonEncode(_contractBase())) as Map<String, dynamic>;
  base['report_id'] = id;
  (base['detail'] as Map)['singoList']['cNo'] = id;
  (base['vehicle'] as Map)['C_NO'] = id;
  (base['detail'] as Map)['singoList']['cNow'] = '20';
  (base['vehicle'] as Map)['C_NOW'] = '20';
  return normalizeNativeDetail(
    reportId: id,
    detail: base['detail'] as Map<String, dynamic>,
    vehicle: base['vehicle'] as Map<String, dynamic>,
    supplement: base['supplement'] as Map<String, dynamic>?,
    previous: base['previous'] as Map<String, dynamic>?,
  );
}

Map<String, Object?> _restoreItem(String id) {
  final body = jsonEncode(_restoreEnvelope(id));
  final bytes = utf8.encode(body);
  final supp = <String, Object?>{
    'rating': 4,
    'rating_cause': '처리 완료',
    'survey_state': '참여 완료',
    'photo_first_at': '2026-03-01T01:10:00Z',
    'photo_last_at': '2026-03-01T01:12:00Z',
    'photo_count': 2,
    'list': <String, Object?>{
      'title': '신고 $id',
      'report_date': '2026-03-01',
      'status': '답변완료',
      'entry_value': '교통위반신고',
      'ssnpc_cd': 'TV',
      'ssnpc_type': '01',
    },
  };
  return {
    'source_report_id': id,
    'report_number': 'SPP-$id',
    'captured_at': '2026-03-01T01:00:00.000Z',
    'raw': {
      'body': body,
      'sha256': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'fetched_at': '2026-03-01T01:00:05.000Z',
      'source': 'safetyreport',
    },
    'supplement': supp,
    'supplement_sha256': v3Hash(supp),
  };
}

http.Response _pageResponse(List<Map<String, Object?>> items) => http.Response(
  jsonEncode({
    'protocol': 1,
    'total': items.length,
    'items': items,
    'next_cursor': null,
    'restore_token': 'restore-token-next',
    'restore_token_expires_at': '2026-12-07T03:15:00.000Z',
    'server_time': '2026-12-07T03:00:00.000Z',
  }),
  200,
  headers: {'content-type': 'application/json'},
);

Future<Map<String, String>> _communityMeta(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final rows = await db.query('meta');
    return {
      for (final row in rows) row['key']! as String: row['value']! as String,
    };
  } finally {
    await db.close();
  }
}

Future<Map<String, int>> _communityNonMetaCounts(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    );
    final counts = <String, int>{};
    for (final row in tables) {
      final name = row['name']! as String;
      if (name == 'meta' || name == 'android_metadata') continue;
      final count = await db.rawQuery('SELECT COUNT(*) AS n FROM "$name"');
      counts[name] = count.single['n']! as int;
    }
    return counts;
  } finally {
    await db.close();
  }
}

Future<List<Map<String, Object?>>> _communityLeases(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
  );
  try {
    return await db.query('leases');
  } finally {
    await db.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String communityPath;
  late String personalPath;
  late String scopeRoot;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('sr_shared_history_');
    await databaseFactory.setDatabasesPath(dir.path);
    communityPath = p.join(dir.path, communityStoreFileName);
    personalPath = p.join(dir.path, 'standalone_reports.db');
    scopeRoot = p.join(dir.path, 'creation-scope');
    await LocalDbService.closeDb();
  });

  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(communityPath);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> seedNeutral() async {
    if (File(communityPath).existsSync()) {
      File(communityPath).deleteSync();
    }
    await CommunityStore.open(path: communityPath, scopeRoot: scopeRoot);
    await CommunityStore.closeForTest(communityPath);
  }

  Future<void> editDb(Future<void> Function(Database db) body) async {
    final db = await databaseFactory.openDatabase(communityPath);
    try {
      await body(db);
    } finally {
      await db.close();
    }
  }

  ServerRestoreService freshService() => ServerRestoreService(
    client: ServerRestoreClient(
      origin: Uri.parse('https://example.test'),
      client: MockClient((_) async => http.Response('{}', 500)),
    ),
    communityDbPath: () async => communityPath,
    now: () => '2026-12-07T00:00:00.000Z',
  );

  ServerRestoreService successService() => ServerRestoreService(
    client: ServerRestoreClient(
      origin: Uri.parse('https://example.test'),
      client: MockClient((_) async => _pageResponse([_restoreItem('R-1')])),
    ),
    communityDbPath: () async => communityPath,
    now: () => '2026-12-07T00:00:00.000Z',
  );

  Future<ServerRestoreOutcome> restoreFresh() => successService().restore(
    mode: ServerRestoreMode.fresh,
    datasetKey: _datasetKey,
    idToken: RestoreTokenHolder()..put('id-token'),
    memberId: '910001',
  );

  Map<String, String> cloudWaits({
    String namespace = _cloudNamespace,
    String? at = '2026-12-07T00:00:00.000Z',
    String? failures = '1',
    String? policy = '429',
  }) => {
    'cloud_availability:$namespace': ?at,
    'cloud_availability:$namespace:failures': ?failures,
    'cloud_availability:$namespace:server_wait_v1': ?policy,
  };

  Future<void> seedCloud(
    Map<String, String> meta, {
    List<Map<String, Object?>> leases = const [],
  }) async {
    await seedNeutral();
    await editDb((db) async {
      for (final entry in meta.entries) {
        await db.insert(
          'meta',
          {'key': entry.key, 'value': entry.value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      for (final row in leases) {
        await db.insert('leases', row);
      }
    });
  }

  test(
    'a neutral community.db created by the app start is not shared history',
    () async {
      await seedNeutral();
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    },
  );

  test(
    'the real app-start assembly keeps the neutral community.db neutral and '
    'fresh restore keeps it byte-for-byte',
    () async {
      final start = await startNeutralCommunityForeground(
        communityPath: communityPath,
        scopeRoot: scopeRoot,
      );
      addTearDown(start.cleanup);
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);

      final beforeMeta = await _communityMeta(communityPath);
      final beforeCounts = await _communityNonMetaCounts(communityPath);
      final beforeHash = sha256
          .convert(File(communityPath).readAsBytesSync())
          .toString();
      expect(beforeCounts.values.every((n) => n == 0), isTrue);

      final outcome = await restoreFresh();
      expect(outcome.restored, 1);
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
      expect(await _communityMeta(communityPath), beforeMeta);
      expect(await _communityNonMetaCounts(communityPath), beforeCounts);
      expect(
        sha256.convert(File(communityPath).readAsBytesSync()).toString(),
        beforeHash,
      );
    },
  );

  test(
    '429 and 503 server waits during the real app start stay neutral and '
    'fresh restore keeps the community.db unchanged',
    () async {
      final start = await startNeutralCommunityForeground(
        communityPath: communityPath,
        scopeRoot: scopeRoot,
      );
      addTearDown(start.cleanup);
      await start.cloud.failed(statusCode: 429, retryAfterSeconds: 120);
      await start.cloud.failed(statusCode: 503);
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);

      final beforeMeta = await _communityMeta(communityPath);
      final beforeCounts = await _communityNonMetaCounts(communityPath);
      final beforeHash = sha256
          .convert(File(communityPath).readAsBytesSync())
          .toString();
      final namespace = projectNamespace(start.cloud.url);
      expect(beforeMeta.keys, contains('cloud_availability:$namespace'));
      expect(
        beforeMeta.keys,
        contains('cloud_availability:$namespace:failures'),
      );
      expect(
        beforeMeta.keys,
        contains('cloud_availability:$namespace:server_wait_v1'),
      );

      final outcome = await restoreFresh();
      expect(outcome.restored, 1);
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
      expect(await _communityMeta(communityPath), beforeMeta);
      expect(await _communityNonMetaCounts(communityPath), beforeCounts);
      expect(
        sha256.convert(File(communityPath).readAsBytesSync()).toString(),
        beforeHash,
      );
    },
  );

  test(
    'an active server-wait probe lease during the real app start stays '
    'neutral and abandoning it stays neutral',
    () async {
      final start = await startNeutralCommunityForeground(
        communityPath: communityPath,
        scopeRoot: scopeRoot,
      );
      addTearDown(start.cleanup);
      final request = http.Request(
        'GET',
        Uri.parse('${start.cloud.url}/community-account/status'),
      );
      final pass = await start.cloud.admit(request);
      expect(pass.refusal, isNull);
      final leases = await _communityLeases(communityPath);
      expect(
        leases.where((row) => '${row['name']}'.endsWith(':probe')),
        isNotEmpty,
      );
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
      await start.cloud.abandon(pass);
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    },
  );

  final failClosedCloudMeta = <String, Map<String, String>>{
    'legacy base key without the policy pair': cloudWaits(
      failures: null,
      policy: null,
    ),
    'missing failures': cloudWaits(failures: null),
    'missing server_wait_v1': cloudWaits(policy: null),
    'missing base deadline': cloudWaits(at: null),
    'invalid base deadline': cloudWaits(at: 'not-a-date'),
    'zero failures': cloudWaits(failures: '0'),
    'negative failures': cloudWaits(failures: '-1'),
    'non-numeric failures': cloudWaits(failures: 'abc'),
    'unknown policy 500': cloudWaits(policy: '500'),
    'unknown policy 200': cloudWaits(policy: '200'),
    'empty policy': cloudWaits(policy: ''),
    'unknown suffix beside a full bundle': {
      ...cloudWaits(),
      'cloud_availability:$_cloudNamespace:extra': '1',
    },
    'invalid namespace': {'cloud_availability:not-hex': '2026-12-07T00:00:00.000Z'},
  };
  for (final entry in failClosedCloudMeta.entries) {
    test('cloud availability ${entry.key} fails closed', () async {
      await seedCloud(entry.value);
      expect(await hasCommunityStoreSharedHistory(communityPath), isTrue);
    });
  }

  final brokenProbeLeases = <String, Map<String, Object?>>{
    'bad owner': {
      'name': 'cloud_availability:$_cloudNamespace:probe',
      'owner': 'bad',
      'until': '2026-12-07T00:00:00.000Z',
    },
    'bad until': {
      'name': 'cloud_availability:$_cloudNamespace:probe',
      'owner': '0000a000-0000-4000-8000-00000000a001',
      'until': 'bad',
    },
    'invalid probe namespace': {
      'name': 'cloud_availability:not-hex:probe',
      'owner': '0000a000-0000-4000-8000-00000000a001',
      'until': '2026-12-07T00:00:00.000Z',
    },
  };
  for (final entry in brokenProbeLeases.entries) {
    test('cloud availability probe lease with ${entry.key} fails closed', () async {
      await seedCloud(const {}, leases: [entry.value]);
      expect(await hasCommunityStoreSharedHistory(communityPath), isTrue);
    });
  }

  final sharedTracesBesideCloudWaits = <String, Future<void> Function()>{
    'context row': () => editDb(
      (db) => db.insert('context', {'id': 1, 'state': 'inactive'}),
    ),
    'upload_pause meta': () => editDb(
      (db) => db.insert('meta', {'key': 'upload_pause', 'value': '{}'}),
    ),
    'client_notice meta': () => editDb(
      (db) => db.insert('meta', {'key': 'client_notice', 'value': '{}'}),
    ),
    'last_status_work_at meta': () => editDb(
      (db) => db.insert('meta', {
        'key': 'last_status_work_at',
        'value': '2026-12-07T00:00:00.000Z',
      }),
    ),
    'schedule_runs row': () => editDb(
      (db) => db.insert('schedule_runs', {
        'project_namespace': _cloudNamespace,
        'contributor_fingerprint': 'f',
        'local_dataset_id': 'd',
        'writer_epoch': 1,
        'schedule_key': 'k',
        'scheduled_date_kst': '2026-12-07',
        'due_at_utc': '2026-12-07T00:00:00.000Z',
        'state': 'due',
      }),
    ),
  };
  for (final entry in sharedTracesBesideCloudWaits.entries) {
    test(
      'valid 429/503 keys plus a ${entry.key} still fail closed',
      () async {
        await seedCloud(cloudWaits());
        await entry.value();
        expect(await hasCommunityStoreSharedHistory(communityPath), isTrue);
      },
    );
  }

  test('a missing community.db is false and is never created', () async {
    expect(File(communityPath).existsSync(), isFalse);
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    expect(File(communityPath).existsSync(), isFalse);
  });

  test('personal leases alone stay neutral', () async {
    await seedNeutral();
    await editDb((db) async {
      for (final name in ['personal_sync', 'rebuild']) {
        await db.insert('leases', {'name': name, 'owner': 'o', 'until': 'd'});
      }
    });
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
  });

  test('a non-SQLite community.db fails closed', () async {
    File(communityPath).writeAsBytesSync(List<int>.filled(128, 0x41));
    expect(await hasCommunityStoreSharedHistory(communityPath), isTrue);
  });

  Future<void> createDb(String path, {String table = 'marker'}) async {
    final db = await databaseFactory.openDatabase(path);
    try {
      await db.execute('CREATE TABLE IF NOT EXISTS $table (x TEXT)');
    } finally {
      await db.close();
    }
  }

  test(
    'publishPersonalOnly keeps a neutral community.db byte-for-byte',
    () async {
      await seedNeutral();
      await createDb(personalPath, table: 'old');
      final prepared = p.join(dir.path, 'prepared.db');
      await createDb(prepared, table: 'new');
      final before = sha256
          .convert(File(communityPath).readAsBytesSync())
          .toString();

      await LocalDatabaseExchange.publishPersonalOnly(
        destination: personalPath,
        prepared: prepared,
      );

      expect(
        sha256.convert(File(communityPath).readAsBytesSync()).toString(),
        before,
      );
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
      final db = await databaseFactory.openDatabase(
        personalPath,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table'",
        );
        expect(tables.map((r) => r['name']), contains('new'));
      } finally {
        await db.close();
      }
    },
  );

  test('format 2 recover keeps a neutral community.db byte-for-byte', () async {
    await seedNeutral();
    await createDb(personalPath);
    final before = sha256
        .convert(File(communityPath).readAsBytesSync())
        .toString();
    final targetHash = sha256
        .convert(File(personalPath).readAsBytesSync())
        .toString();
    final journal = File('$personalPath.exchange.json');
    await journal.writeAsString(
      jsonEncode({
        'format_version': 2,
        'personal_only': true,
        'operation_id': 'op',
        'stage': 'published',
        'previous_good': null,
        'previous_sha256': null,
        'previous_target_sha256': null,
        'prepared_sha256': targetHash,
      }),
    );

    await LocalDatabaseExchange.recover(personalPath);

    expect(journal.existsSync(), isFalse);
    expect(
      sha256.convert(File(communityPath).readAsBytesSync()).toString(),
      before,
    );
    expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
  });

  for (final entry in communitySharedHistoryVariants.entries) {
    test('${entry.key} is shared history in the predicate, fresh restore and '
        'personal-only publish', () async {
      await seedNeutral();
      await entry.value(communityPath);
      expect(
        await hasCommunityStoreSharedHistory(communityPath),
        isTrue,
        reason: entry.key,
      );

      await expectLater(
        freshService().restore(
          mode: ServerRestoreMode.fresh,
          datasetKey: _datasetKey,
          idToken: RestoreTokenHolder()..put('id-token'),
          memberId: '910001',
        ),
        throwsA(
          isA<ServerRestoreFailure>().having(
            (e) => e.kind,
            'kind',
            ServerRestoreErrorKind.sharedStorePresent,
          ),
        ),
        reason: entry.key,
      );

      await expectLater(
        LocalDatabaseExchange.publishPersonalOnly(
          destination: personalPath,
          prepared: p.join(dir.path, 'prepared.db'),
        ),
        throwsA(
          isA<PersonalOnlyPublishRefused>().having(
            (e) => e.code,
            'code',
            'shared_store_present',
          ),
        ),
        reason: entry.key,
      );

      final journal = File('$personalPath.exchange.json');
      await journal.writeAsString(
        jsonEncode({
          'format_version': 2,
          'personal_only': true,
          'operation_id': 'op',
          'stage': 'published',
          'previous_good': null,
          'previous_sha256': null,
          'previous_target_sha256': null,
          'prepared_sha256': sha256.convert(utf8.encode('x')).toString(),
        }),
      );
      await expectLater(
        LocalDatabaseExchange.recover(personalPath),
        throwsA(isA<FormatException>()),
        reason: entry.key,
      );
      if (journal.existsSync()) journal.deleteSync();
    });
  }
}
