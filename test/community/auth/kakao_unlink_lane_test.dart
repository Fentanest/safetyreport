// D290: 확인된 카카오 끊김의 적용을 실제 계정 변경 장치(AuthTransitionController·
// SyncOperationAdmission.runAccountChange·AccountChangeGuard) 위에서 돌린다.
// 로컬 정리는 그 줄 밖에서, 세션 끊기만 줄 안에서 한다 — 줄의 확인이 깨지지 않고,
// 멈출 때 미완 전환이 남지 않는다.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_fence_fixture.dart';

String _session(String user, String login) => jsonEncode({
  'v': 1,
  'user_id': user,
  'login_instance': login,
  'access_token': '',
  'refresh_token': '',
  'expires_at': 0,
  'state': 'reauth_required',
  'display_name': 'fixture',
  'connected_at': '2026-10-01T00:00:00Z',
  'kakao_id': '910001',
});

/// 세션 칸을 처음 읽은 뒤(줄 밖의 앞 확인) 다른 계정의 세션으로 바뀌는 저장소.
class _SwappingStorage extends FlutterSecureStorage {
  String? swapTo;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final value = await super.read(key: key);
    final next = swapTo;
    if (key == CommunityAuthService.sessionKey && next != null) {
      swapTo = null;
      await super.write(key: key, value: next);
    }
    return value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();
  late FenceFixture f;
  late CommunityAuthService auth;
  late CommunityGate gate;
  final config = CommunityAuthConfig.validate(
    url: 'https://proj.supabase.test',
    key: 'sb_publishable_test',
  );

  CommunityAuthService service(FlutterSecureStorage s) => CommunityAuthService(
    config: config,
    storage: s,
    sessionTransitions: ControllerSessionTransitions(f.controller),
    launcher: (_) async => true,
    client: MockClient((_) async => http.Response('unexpected', 500)),
  );

  setUp(() async {
    f = FenceFixture();
    await f.open();
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.sharingSelected: true,
    });
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: _session('A', 'A-1'),
    });
    auth = service(storage);
    await auth.load();
    gate = CommunityGate(
      config: config,
      auth: auth,
      store: f.store,
      httpClient: MockClient((_) async => http.Response('unexpected', 500)),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
    );
  });

  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      await gate.refreshNow(silent: true);
      gate.dispose();
      CommunityReset.resetForTest();
    }),
  );

  Future<Map<String, dynamic>?> probe() async {
    final raw = await storage.read(
      key: CommunityAuthService.kakaoUnlinkProbeKey,
    );
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  test('apply on the real lane: cleanup outside, session cut inside, '
      'no guard failure, authority ends logged out', () async {
    await auth.confirmKakaoUnlink('A', 'A-1');
    final generation = await f.store.meta('work_generation') ?? '0';

    await gate.refreshNow(silent: true);

    final authority = (await f.fence.readAuthority())!;
    expect(authority.phase, AuthPhase.loggedOut);
    expect(authority.generation, 2);
    expect(authority.pendingOpId, isNull);
    expect(await storage.read(key: CommunityAuthService.sessionKey), isNull);
    expect((await probe())!['stage'], 'notice');
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    expect(
      await f.store.meta('work_generation'),
      isNot(generation),
      reason: 'the cleanup really cancelled running work (outside the lane)',
    );
    expect(
      (await SharedPreferences.getInstance()).getBool(
        AppPrefsKeys.sharingSelected,
      ),
      isNull,
    );
  });

  test('lane busy: the apply waits with the slot kept and no pending '
      'transition, then finishes once the lane is free', () async {
    await auth.confirmKakaoUnlink('A', 'A-1');
    final entered = Completer<void>(), release = Completer<void>();
    final other = SyncOperationAdmission.runAccountChange<bool>(
      (_) async {
        entered.complete();
        await release.future;
        return true;
      },
      false,
      refreshScope: () async {},
      checkMemory: () {},
      openStore: () async => f.store,
    );
    await entered.future;

    await gate.refreshNow(silent: true);

    expect((await probe())!['stage'], 'confirmed');
    expect(
      await storage.read(key: CommunityAuthService.sessionKey),
      _session('A', 'A-1'),
    );
    var authority = (await f.fence.readAuthority())!;
    expect(authority.phase, AuthPhase.stable);
    expect(authority.generation, 1);
    expect(gate.kakaoUnlinkNoticePending, isFalse);

    release.complete();
    // 로컬 정리가 그 작업의 소유를 거뒀으므로 그 작업은 실패로 끝날 수 있다.
    await other.then((_) {}, onError: (_) {});

    await gate.refreshNow(silent: true);
    authority = (await f.fence.readAuthority())!;
    expect(authority.phase, AuthPhase.loggedOut);
    expect(await storage.read(key: CommunityAuthService.sessionKey), isNull);
    expect((await probe())!['stage'], 'notice');
  });

  test(
    'session replaced after the first check: stopped before the '
    'transition starts — nothing pending, the other session intact',
    () async {
      final swapping = _SwappingStorage();
      final swappingAuth = service(swapping);
      await swappingAuth.load();
      final confirmed = await swappingAuth.confirmKakaoUnlink('A', 'A-1');
      swapping.swapTo = _session('B', 'B-1');

      await expectLater(
        swappingAuth.retireKakaoUnlinkedSession(confirmed),
        throwsA(waitCode('auth_session_changed')),
      );

      final authority = (await f.fence.readAuthority())!;
      expect(
        authority.phase,
        AuthPhase.stable,
        reason: 'not left transitioning',
      );
      expect(authority.generation, 1);
      expect(authority.pendingOpId, isNull);
      expect(
        await storage.read(key: CommunityAuthService.sessionKey),
        _session('B', 'B-1'),
      );
      expect(f.protection.open, 0);
    },
  );
}
