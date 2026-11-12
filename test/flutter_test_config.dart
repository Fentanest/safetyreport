import 'dart:async';
import 'support/darwin_host_storage.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';

import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

/// 모든 시험 공통: 공식 사이트 요청 간격·429 기다림(실제 초 단위)을 건너뛴다.
/// 기다린 시간은 시험이 [StandaloneApiService.sleepForTest] 를 바꿔 직접 확인한다.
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
  await testMain();
}
