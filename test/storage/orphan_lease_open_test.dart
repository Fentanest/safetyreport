import '../support/darwin_host_storage.dart';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sqlite_connection.dart';

import '../community/fake_account.dart';

/// 2026-11-08 fold: a destroyed engine left its personal-DB connection (and possibly an open SQL
/// transaction in its FFI helper) behind. That lease must keep file exchange refused until the real
/// close ACK, but it must not stop the next engine's ordinary open: the consent gate reads the data
/// owner and passes in the same process, without a restart.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String path;
  late Database orphan;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('orphan-lease-open-');
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(root.path);
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    path = await LocalDbService.getDbPath();
    // First engine: create the current-version DB with an owner, then close normally.
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    await LocalDbService.closeDb();
    // The "destroyed engine": an open connection lease with an uncommitted write transaction
    // that is never closed by its owner (until the late close below).
    orphan = await openAppDatabase(path, singleInstance: false);
    await orphan.execute('BEGIN IMMEDIATE');
    await orphan.insert('sync_meta', {
      'key': 'orphan_uncommitted',
      'value': 'x',
    });
  });

  tearDown(() async {
    await LocalDbService.closeDb();
    if (orphan.isOpen) await orphan.close();
    await root.delete(recursive: true);
  });

  test(
    'the next engine opens normally and reads the owner while exchange stays refused',
    () async {
      expect(await LocalDbService.checkOwner('910001'), 'ok');
      expect(
        await LocalDbService.getMeta('orphan_uncommitted'),
        isNull,
        reason: '미완료 쓰기는 보이지 않는다',
      );
      await expectLater(
        DatabaseStorage.withExchange(path, () async => true),
        throwsA(isA<DatabaseStorageBusy>()),
        reason: '실제 닫기 확인 전에는 파일 교체 권한을 주지 않는다',
      );
      // Late real completion of the orphan: its transaction ends and it really closes.
      await orphan.execute('ROLLBACK');
      await orphan.close();
      await LocalDbService.closeDb();
      expect(
        await DatabaseStorage.withExchange(path, () async => true),
        isTrue,
      );
      expect(await LocalDbService.checkOwner('910001'), 'ok');
    },
  );

  test(
    'the consent gate passes on its first check with the orphan still holding a transaction',
    () async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer();
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: null,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(gate.dispose);
      final state = await gate.refreshNow();
      expect(state.reasons, isNot(contains('local_db_unavailable')));
      expect(state.canEnter, isTrue);
    },
  );

  test(
    'a background worker stopped mid-transaction does not lock the app out of its DB',
    () async {
      // End the setUp orphan first; this case uses a worker isolate as the abandoned holder.
      await orphan.execute('ROLLBACK');
      await orphan.close();
      final ready = ReceivePort(), exited = ReceivePort();
      await Isolate.spawn(_stoppedWorker, [
        ready.sendPort,
        path,
      ], onExit: exited.sendPort);
      await ready.first;
      await exited
          .first; // the worker's isolate is gone; its SQLite helper and lease are not closed
      expect(await LocalDbService.checkOwner('910001'), 'ok');
      expect(await LocalDbService.getMeta('worker_uncommitted'), isNull);
      await expectLater(
        DatabaseStorage.withExchange(path, () async => true),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      ready.close();
      exited.close();
    },
  );
}

/// Models a WorkManager engine destroyed (onStopped / 8-minute limit) while its SQL is in flight.
Future<void> _stoppedWorker(List<Object> args) async {
  final ready = args[0] as SendPort;
  final path = args[1] as String;
  configureDarwinHostForTest();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final db = await openAppDatabase(path, singleInstance: false);
  await db.execute('BEGIN IMMEDIATE');
  await db.insert('sync_meta', {'key': 'worker_uncommitted', 'value': 'x'});
  ready.send(true);
  Isolate.exit();
}
