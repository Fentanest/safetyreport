// Reviewer(sol) gatedb-10013afb P2: a real DatabaseStorageBusy from wipeReportData (another connection still
// holds the personal DB) must reach the user as the plain fact, without promising a later retry.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/kakao_logout.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_account.dart';

class _CountingAuth extends StubAuthService {
  int disconnects = 0;

  @override
  Future<CommunityDisconnectResult> disconnect() async {
    disconnects++;
    return super.disconnect();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late _CountingAuth auth;
  late FakeAccountServer server;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    tmp = await Directory.systemTemp.createTemp('kakao_logout_test');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', 
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    auth = _CountingAuth()..setPhase(CommunityAccountPhase.connected);
    server = FakeAccountServer();
  });

  tearDown(() async {
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityGate gateWith(
    Future<String> Function(String?) check, {
    String mode = 'standalone',
  }) {
    final gate = CommunityGate(
      checkDataOwner: check,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => mode,
      officialAccountId: () async => 'User@Example.com',
    );
    addTearDown(gate.dispose);
    return gate;
  }

  Future<Database> blockPersonalExchange() async {
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(tmp.path);
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    final path = await LocalDbService.getDbPath();
    await LocalDbService.closeDb();
    final held = await openAppDatabase(path, singleInstance: false);
    addTearDown(() async {
      await LocalDbService.closeDb();
      await held.close();
    });
    return held;
  }

  test('review busy logout does not promise a later retry', () async {
    await blockPersonalExchange();
    Object? actualError;
    final error = await KakaoLogout.run(
      gate: null,
      auth: auth,
      wipes: true,
      wipe: (r) async {
        try {
          await LocalDbService.wipeReportData(r, scopeRoot: '${tmp.path}/scope');
        } catch (e) {
          actualError = e;
          rethrow;
        }
      },
    );
    expect(actualError, isA<DatabaseStorageBusy>());
    expect(auth.disconnects, 0);
    expect(
      error,
      isNot(contains('잠시 뒤')),
      reason: 'a detached lease has no A-stage recovery',
    );
    expect(error, contains('지금은 자료를 사용 중'));
  });

  test('review busy account adoption does not promise a later retry', () async {
    await blockPersonalExchange();
    Object? actualError;
    final gate = gateWith((_) async => 'mismatch');
    expect((await gate.refreshNow()).state, 'db_owner_mismatch');
    final error = await KakaoLogout.adopt(
      gate: gate,
      auth: auth,
      localKakao: auth.currentKakaoId,
      wipe: (r, o) async {
        try {
          await LocalDbService.wipeReportData(r, thenOwner: o, scopeRoot: '${tmp.path}/scope');
        } catch (e) {
          actualError = e;
          rethrow;
        }
      },
    );
    expect(actualError, isA<DatabaseStorageBusy>());
    expect(gate.state.state, 'db_owner_mismatch');
    expect(
      error,
      isNot(contains('잠시 뒤')),
      reason: 'a detached lease has no A-stage recovery',
    );
    expect(error, contains('지금은 자료를 사용 중'));
  });
}
