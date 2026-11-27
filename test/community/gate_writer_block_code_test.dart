// 검수 7회차 P2: 실제 게이트의 writerConnectionBlockCode를 값으로 지킨다(가짜 게이트의 override가
// 실제 판정을 가리지 않게). 실제 확인(_refresh → 쓰기 연결)으로 세 경우를 만든다:
// - 실패 없음 → null
// - 비일시 실패(공식 계정 없음: official_account_required) → 그 code
// - 일시 실패(연결 요청 중 네트워크 오류: offline, transient) → null(막힘이 아니라 지연)
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('writer-block-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
  });

  /// 실제 게이트: 로그인된 카카오 대역 + 가짜 계정 서버(필요하면 연결 요청만 네트워크 오류).
  CommunityGate realGate({
    required Future<String?> Function() officialAccountId,
    bool connectionOffline = false,
  }) {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    auth.connectedAt = DateTime.now().toUtc().toIso8601String();
    final server = FakeAccountServer(status: () => statusJson());
    final http.Client client = connectionOffline
        ? MockClient((req) async {
            if (req.url.path.endsWith('/connections')) {
              throw const SocketException('offline fixture');
            }
            // 받은 요청은 이미 끝난 객체라 그대로 다시 보낼 수 없다: 같은 내용으로 새로 만든다.
            final copy = http.Request(req.method, req.url)
              ..headers.addAll(req.headers)
              ..bodyBytes = req.bodyBytes;
            return http.Response.fromStream(await server.client.send(copy));
          })
        : server.client;
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      accountClient: CommunityAccountClient(
        supabaseUrl: 'https://proj.supabase.test',
        publishableKey: 'sb_publishable_test',
        client: client,
        statusReads: StatusReadCache(),
      ),
      store: store,
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: officialAccountId,
    );
    addTearDown(gate.dispose);
    return gate;
  }

  test('no connection failure: no block code', () async {
    final gate = realGate(officialAccountId: () async => 'user1');
    await gate.refreshNow();
    expect(gate.writerConnectionDelayed, isFalse);
    expect(gate.writerConnectionBlockCode, isNull);
    expect(LiveGateCheck(gate).writerDecision, SharingServerDecision.allowed);
  });

  test('a non-transient connection failure is a block with its code', () async {
    final gate = realGate(officialAccountId: () async => null);
    await gate.refreshNow();
    expect(gate.writerConnectionBlockCode, 'official_account_required');
    expect(gate.writerConnectionDelayed, isFalse);
    expect(LiveGateCheck(gate).writerDecision, SharingServerDecision.denied);
  });

  test('a transient connection failure is a delay, not a block', () async {
    final gate = realGate(
      officialAccountId: () async => 'user1',
      connectionOffline: true,
    );
    await gate.refreshNow();
    expect(gate.writerConnectionDelayed, isTrue, reason: '일시 실패가 실제로 났다');
    expect(LiveGateCheck(gate).writerDecision, SharingServerDecision.unknown);
    expect(
      gate.writerConnectionBlockCode,
      isNull,
      reason: '일시 실패는 막힘으로 읽지 않는다',
    );
  });
}
