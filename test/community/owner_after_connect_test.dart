// D131: a rejected or interrupted connection cannot become the personal DB owner.
import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late StubAuthService auth;
  late FakeAccountServer server;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    dir = await Directory.systemTemp.createTemp('d131-owner-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    server = FakeAccountServer();
  });

  tearDown(() async {
    server.client.close();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
  });

  final disposers = <CommunityGate, void Function()>{};

  CommunityGate gate({CommunityAccountClient? client}) {
    final g = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: client ?? server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official-fixture',
      deviceLabel: () => 'fixture',
      platformName: () => 'android',
    );
    var disposed = false;
    void dispose() {
      if (!disposed) {
        g.dispose();
        disposed = true;
      }
    }

    disposers[g] = dispose;
    addTearDown(() async {
      dispose();
      // Disconnect can queue another refresh that reads the personal DB.
      await g.idleForTest();
      disposers.remove(g);
    });
    return g;
  }

  for (final code in [
    'official_account_taken',
    'official_account_mismatch',
    'writer_conflict',
    'connection_suspended',
    'consent_required',
    'policy_mismatch',
  ]) {
    test(
      '$code preserves the empty owner; T can subsequently connect',
      () async {
        auth.kakaoId = '10001'; // O
        server.registerThrows = {'code': code};
        final g = gate();
        await g.refreshNow();
        expect(server.count('/connections'), 1);
        expect(g.canEnter, isFalse);
        expect(g.canBrowse, isFalse);
        if (code == 'writer_conflict') expect(g.writerConflict, isNotNull);
        expect(await LocalDbService.dbOwner(), isNull);
        expect((await store.context())?['state'], isNot('active'));
        disposers[g]!();

        auth.kakaoId = '10002'; // T, a fresh gate as after app restart.
        server.registerThrows = null;
        final next = gate();
        expect((await next.refreshNow()).canEnter, isTrue);
        expect(await LocalDbService.dbOwner(), '10002');
      },
    );
  }

  test(
    'first owner is empty during connection and set before context activation',
    () async {
      final reached = Completer<void>();
      final resume = Completer<void>();
      final client = CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: testAuthConfig().publishableKey,
        client: MockClient((req) async {
          if (req.url.path.endsWith('/connections')) {
            expect(await LocalDbService.dbOwner(), isNull);
            reached.complete();
            await resume.future;
          }
          return server.client.post(
            req.url,
            headers: req.headers,
            body: req.body,
          );
        }),
      );
      final g = gate(client: client);
      final pending = g.refreshNow();
      await reached.future;
      expect(await LocalDbService.dbOwner(), isNull);
      expect((await store.context())?['state'], isNot('active'));
      resume.complete();
      expect((await pending).canEnter, isTrue);
      expect(await LocalDbService.dbOwner(), auth.kakaoId);
      expect(await store.context(), isNotNull);
    },
  );

  test(
    'interruption while server connection is pending never stamps an owner',
    () async {
      final reached = Completer<void>();
      final resume = Completer<void>();
      final client = CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: testAuthConfig().publishableKey,
        client: MockClient((req) async {
          if (req.url.path.endsWith('/connections')) {
            reached.complete();
            await resume.future;
          }
          return server.client.post(
            req.url,
            headers: req.headers,
            body: req.body,
          );
        }),
      );
      final g = gate(client: client);
      final pending = g.refreshNow();
      await reached.future;
      disposers[g]!();
      resume.complete();
      await pending;
      expect(await LocalDbService.dbOwner(), isNull);
      expect((await store.context())?['state'], isNot('active'));
    },
  );

  test(
    'a rejected connection preserves an existing owner without automatic repair',
    () async {
      await LocalDbService.adoptOwnerIfEmpty(auth.kakaoId);
      server.registerThrows = {'code': 'official_account_taken'};
      final g = gate();
      expect((await g.refreshNow()).state, 'official_account_taken');
      expect(await LocalDbService.dbOwner(), auth.kakaoId);
    },
  );

  test(
    'a matching existing owner can still browse during writer conflict',
    () async {
      await LocalDbService.adoptOwnerIfEmpty(auth.kakaoId);
      server.registerThrows = {'code': 'writer_conflict'};
      final g = gate();
      expect((await g.refreshNow()).canEnter, isTrue);
      expect(await LocalDbService.dbOwner(), auth.kakaoId);
      expect((await store.context())?['state'], isNot('active'));
    },
  );

  for (final quarantine in [false, true]) {
    test(
      'connection success rechecks changed owner protection (quarantine=$quarantine)',
      () async {
        final reached = Completer<void>();
        final resume = Completer<void>();
        final client = CommunityAccountClient(
          supabaseUrl: testAuthConfig().supabaseUrl,
          publishableKey: testAuthConfig().publishableKey,
          client: MockClient((req) async {
            if (req.url.path.endsWith('/connections')) {
              reached.complete();
              await resume.future;
            }
            return server.client.post(
              req.url,
              headers: req.headers,
              body: req.body,
            );
          }),
        );
        final g = gate(client: client);
        final pending = g.refreshNow();
        await reached.future;
        if (quarantine) {
          await LocalDbService.quarantineUnverifiedOwner();
        } else {
          await LocalDbService.adoptOwnerIfEmpty('10002');
        }
        resume.complete();
        expect((await pending).state, 'db_owner_mismatch');
        expect(await LocalDbService.dbOwner(), quarantine ? isNull : '10002');
        expect((await store.context())?['state'], isNot('active'));
      },
    );
  }

  test(
    'existing owner mismatch blocks before server registration and is preserved',
    () async {
      await LocalDbService.adoptOwnerIfEmpty('10002');
      auth.kakaoId = '10001';
      final g = gate();
      expect((await g.refreshNow()).state, 'db_owner_mismatch');
      expect(server.count('/connections'), 0);
      expect(await LocalDbService.dbOwner(), '10002');
    },
  );

  test('consent refusal before connection leaves the owner empty', () async {
    server = FakeAccountServer(
      status: () => statusJson(consentState: 'revoked'),
    );
    await gate().refreshNow();
    expect(server.count('/connections'), 0);
    expect(await LocalDbService.dbOwner(), isNull);
  });

  for (final owned in [false, true]) {
    test(
      'offline grace requires an existing matching owner (owned=$owned)',
      () async {
        // 새 모델: 개인 사용은 공식 계정·로컬 주인·DB 범위만 본다(서버 유예 불필요).
        // 서버가 닿지 않아도 둘이 맞으면 앱을 쓴다.
        databaseFactory = databaseFactoryFfi;
        final personalPath = await LocalDbService.getDbPath();
        await deleteDatabase(personalPath);
        addTearDown(() async {
          await LocalDbService.closeDb();
          await deleteDatabase(personalPath);
        });
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(AppPrefsKeys.appMode, 'standalone');
        await prefs.setString(
          AppPrefsKeys.standaloneUsername,
          'official-fixture',
        );
        await prefs.setString('official_session_epoch', 'e1');
        const storage = FlutterSecureStorage();
        await storage.write(
          key: 'official_session_v1',
          value: const OfficialSession(
            token: 't',
            username: 'official-fixture',
            epoch: 'e1',
            cookies: {'JSESSIONID': 'j'},
          ).encode(),
        );
        if (owned) await LocalDbService.adoptOwnerIfEmpty(auth.kakaoId);
        await ConsentHistory(store).event(
          (await auth.sessionFingerprint())!,
          'ok',
          'server-status',
          status: statusJson()
            ..['official_account'] = {
              'dataset_key': datasetKeyForOfficialId('official-fixture'),
            },
          grant: 'grant-1',
        );
        server.statusFailures = 5;
        final g = gate();
        await g.refreshNow();
        expect(g.canBrowse, owned);
        expect(await LocalDbService.dbOwner(), owned ? auth.kakaoId : isNull);
        expect(server.count('/connections'), 0);
      },
    );
  }
}
