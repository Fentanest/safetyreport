import 'dart:async';
import 'support/darwin_host_storage.dart';
import 'support/fixture_teardown.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/installation_identity_port.dart';

import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

/// 모든 시험 공통: 공식 사이트 요청 간격·429 기다림(실제 초 단위)을 건너뛴다.
/// 기다린 시간은 시험이 [StandaloneApiService.sleepForTest] 를 바꿔 직접 확인한다.
/// 호스트 시험의 합성 설치 ID(실제 기기 값 아님).
const hostTestInstallationId = '0000a000-0000-4000-8000-00000000a001';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  configureDarwinHostForTest();
  StandaloneApiService.sleepForTest = (_) async {};
  // Existing suites explicitly exercise the portal contract. Native integration
  // tests opt in with a mocked transport and exercise the actual routing path.
  SafepeopleApiService.enabledForTest = false;
  // Production readers intentionally share this process-local cache. Tests
  // model independent app sessions/DBs and must not inherit another test's
  // synthetic token/connection result; reuse WITHIN each test stays enabled.
  setUp(StatusReadCache.shared.invalidate);
  // Notice exposure reads a real monotonic Stopwatch in production. Tests drive
  // it with the fake time that pump()/delayed() advance, never real waiting.
  setUp(() {
    DateTime? start;
    debugSrSnackElapsed = () {
      // Resolved lazily: only widget tests have a binding.
      final now = TestWidgetsFlutterBinding.instance.clock.now();
      return now.difference(start ??= now);
    };
  });
  tearDown(() => debugSrSnackElapsed = null);
  // 호스트에는 native 설치 ID 플러그인이 없다. 공유 저장소 genesis는 설치 ID를 할당·재사용해 Present여야
  // 시작한다(CREATION-SCOPE B행·F1). 시험마다 합성 Present 값으로 되돌려 둔다 — genesis 경계 자체를 보는
  // 시험은 이 값을 null로 두고 채널 흉내나 실패 값을 직접 넣는다.
  // setUpAll은 setUp보다 먼저 돌므로 처음에 한 번 두고, 시험이 바꿔도 다음 시험·다음 묶음의 setUpAll 전에
  // 되돌아오도록 setUp·tearDown 양쪽에서 다시 둔다.
  void hostGenesisInstall() => InstallationIdentityPort.genesisReadForTest =
      () async => const InstallationIdentityRead.present(hostTestInstallationId);
  hostGenesisInstall();
  setUp(hostGenesisInstall);
  tearDown(hostGenesisInstall);
  tearDown(closeRemainingFixtures);
  await testMain();
}
