// v2.7.5-7864bb5a-legacy_empty_owner_observation 의 시나리오를 현재 dev 계약에 맞춰 고정한다.
// v2.7.5 사본은 'configured standalone + dbOwner() == null + /connections 503' 에서
// canBrowse/canEnter 가 열리고 동기화가 자료를 쌓는 것을 기대했다. 현재 dev 는 주인을
// 확인하지 않은 개인 DB 를 서버 장애로 통과시키지 않는다(community_gate.dart 의
// "Never stamp a missing owner to make an outage pass"). 이 시험은 그 보호를 고정한다:
//  - 게이트는 ownerEmpty 로 막고, /connections 를 부르거나 주인을 채우지 않는다.
//  - SyncEngine 은 local_account_unverified 로 거부하고 목록·상세 요청을 보내지 않는다.
//  - 신고 행 0건, 개인 DB 주인은 계속 비어 있다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart'
    show backgroundCaptureJudge;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late CommunityStore store;
  late ReportProvider provider;
  late CommunityGate gate;
  late FakeAccountServer server;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    setUpSecureStorage();
    dir = await Directory.systemTemp.createTemp('legacy-empty-owner-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official-fixture',
      'official_session_epoch': 'e1',
    });
    const storage = FlutterSecureStorage();
    await storage.write(
      key: StandaloneAuthService.sessionStorageKey,
      value: const OfficialSession(
        token: 't',
        username: 'official-fixture',
        epoch: 'e1',
        cookies: {'JSESSIONID': 'j'},
      ).encode(),
    );
    provider = ReportProvider();
    await provider.init();
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    final auth = StubAuthService()
      ..setPhase(CommunityAccountPhase.connected);
    server = FakeAccountServer();
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/connections')) {
        // v2.7.5 시나리오의 일시 장애: 이 응답이 주인 없는 DB 를 통과시키면 안 된다.
        return http.Response(
          jsonEncode({
            'error': {'code': 'busy', 'message': 'synthetic', 'retryable': true},
          }),
          503,
        );
      }
      return server.client.post(
        request.url,
        headers: request.headers,
        body: request.body,
      );
    });
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: testAuthConfig().publishableKey,
        client: client,
      ),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => provider.standaloneUsername,
    );
  });

  tearDown(() async {
    gate.dispose();
    provider.dispose();
    server.client.close();
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.localAccessAllowed = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test(
    'configured standalone with an empty owner stays blocked when /connections is temporarily unavailable',
    () async {
      expect(provider.isConfigured, isTrue);
      expect(await LocalDbService.dbOwner(), isNull);

      final verdict = await gate.refreshNow();
      expect(verdict.canEnter, isFalse);
      expect(gate.canBrowse, isFalse);
      expect(gate.personalStatus, PersonalAccessStatus.ownerEmpty);
      expect(await gate.requireLocalAccess(), isFalse);
      // The temporary 503 must not be reached as a registration attempt: the
      // missing owner is decided locally, before any writer registration.
      expect(server.count('/connections'), 0);
      expect(await LocalDbService.dbOwner(), isNull,
          reason: 'an outage must never stamp a missing owner');

      final listCalls = <String>[];
      final detailCalls = <String>[];
      StandaloneApiService.listForTest = (start, end) async {
        listCalls.add('$start-$end');
        return {
          'totalCnt': 1,
          'result': [
            {'C_NO': 'legacy-one', 'C_TITLE': '합성 신고', 'C_NOW': 0},
          ],
        };
      };
      StandaloneApiService.detailForTest = (id) async {
        detailCalls.add(id);
        final detail = <String, dynamic>{
          'C_NO': id,
          'STTEMNT_NO': 'SPP-synthetic',
          'C_NOW': 0,
          'C_TITLE': '합성 신고',
          'C_DATE': '2026-11-01',
          'C_CONTENT': '합성',
        };
        return (result: detail, envelope: {'result': detail});
      };
      SyncEngine.localAccessAllowed = gate.requireLocalAccess;
      SyncEngine.openCommunityStoreForTest = () async => store;
      SyncEngine.projectNamespaceForTest = 'baseline';
      SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
      SyncEngine.backfillForTest = () async => const PhotoBackfillResult();

      final result = await SyncEngine.start(
        backgroundWorker: true,
        sharing: backgroundCaptureJudge(store: store),
      );

      expect(result.failed, isTrue);
      expect(result.errorMessage, 'local_account_unverified');
      expect(result.done, 0);
      expect(listCalls, isEmpty);
      expect(detailCalls, isEmpty);
      final rows = await (await LocalDbService.db).query('reports');
      expect(rows, isEmpty);
      expect(await LocalDbService.dbOwner(), isNull);
    },
  );
}
