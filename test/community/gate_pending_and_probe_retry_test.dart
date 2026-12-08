// 이슈 157 회귀: 합성 cloud_cooldown 은 짧게 재시도하고, V3 활성화 뒤 배너 건수는
// 구판 outbox 가 아니라 지도 카드와 같은 V3 backlog 를 센다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';
import 'v3/normal_source_fixture.dart';

class _V3Auth extends StubAuthService {
  @override
  Future<String?> sessionFingerprint() async =>
      normalContributor(NormalSourceFixture.owner);

  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });

  test(
    'a synthetic cloud_cooldown retries in seconds, not 30 seconds (이슈 157)',
    () async {
      final dir = await Directory.systemTemp.createTemp('probe-retry-');
      final path = '${dir.path}/community.db';
      final store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfiNoIsolate,
      );
      final cfg = testAuthConfig();
      final cloud = CloudAvailability(store, cfg.supabaseUrl);
      CloudAvailability.shared = cloud;
      var requests = 0;
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: cfg,
        auth: StubAuthService()
          ..setPhase(CommunityAccountPhase.connected),
        store: store,
        httpClient: MockClient((_) async {
          requests++;
          return http.Response('{}', 200);
        }),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      try {
        // 다른 isolate 가 probe lease 를 쥐고 있어 실제 서버에 묻지 못하는 상황.
        expect(
          await store.acquireLease(
            '${cloud.key}:probe',
            'one-normal-probe',
            const Duration(seconds: 45),
          ),
          isTrue,
        );
        await gate.refreshNow();
        expect(requests, 0);
        expect(gate.serverWaitActive, isFalse);
        expect(gate.state.state, 'cloud_unavailable');
        expect(gate.notice, CommunityGate.localCheckNotice);
        final attempt = gate.nextCloudAttempt;
        expect(attempt, isNotNull);
        final remaining = attempt!.difference(DateTime.now());
        // 옛 코드는 합성 쿨다운에도 30초를 잡아 띠가 오래 남았다.
        expect(remaining, lessThanOrEqualTo(const Duration(seconds: 5)));
        expect(remaining, greaterThan(Duration.zero));
      } finally {
        gate.dispose();
        CloudAvailability.shared = null;
        await CommunityStore.closeForTest(path);
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'V3 active pending uses the V3 backlog, not the legacy outbox (이슈 157)',
    () async {
      final fixture = NormalSourceFixture();
      await fixture.open();
      final auth = _V3Auth();
      final previousAuth = CommunityAuthService.instance;
      CommunityAuthService.instance = auth;
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: fixture.store,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        projectNamespace: () => fixture.scope.projectNamespace,
      );
      try {
        await fixture.seed(2);
        await fixture.observe(1, 'pending upload');
        await fixture.observe(2, 'blocked upload');
        // 한 건은 보낼 수 없음(blocked)으로 V3 대기에서 빠진다. 구판 outbox 조회는
        // 이 행도 'blocked' 상태로 세므로 두 값이 서로 다르다.
        await fixture.store.db.update(
          'source_journal',
          {'blocked_reason': 'missing'},
          where: "source_report_id=?",
          whereArgs: [fixture.id(2)],
        );
        await fixture.store.setMeta(
          'v3_activation:${NormalSourceFixture.owner}/'
          '${fixture.context['dataset_key']}',
          '{}',
        );
        final expected = (await readNormalUploadBacklog(
          db: fixture.store.db,
          namespace: fixture.scope.projectNamespace,
          local: fixture.scope.localDatasetId,
          context: fixture.context,
          owner: NormalSourceFixture.owner,
        )).pending;
        expect(expected, 1);
        // 구판 outbox 만 세던 옛 코드는 여기서 2 를 돌려줬다.
        expect(await gate.pendingUploads(), expected);
      } finally {
        gate.dispose();
        CommunityAuthService.instance = previousAuth;
        await fixture.close();
      }
    },
  );
}
