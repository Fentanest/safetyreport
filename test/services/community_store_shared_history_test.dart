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
import 'package:safetyreport/services/control_bootstrap_inspection.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_service.dart';

import '../support/community_shared_history.dart';

const _datasetKey =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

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

  test(
    'a neutral community.db created by the app start is not shared history',
    () async {
      await seedNeutral();
      expect(await hasCommunityStoreSharedHistory(communityPath), isFalse);
    },
  );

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
