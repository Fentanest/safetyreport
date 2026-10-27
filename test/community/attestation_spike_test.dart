import 'package:community_attestation/community_attestation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/attestation_spike_main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const control = MethodChannel(
    'com.fentanest.mysafetyreport/attestation_spike',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? finished;
  int project = 882468728845;
  String? failure;
  setUp(() {
    calls.clear();
    finished = null;
    failure = null;
    project = 882468728845;
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'ready') {
        return {'cloud_project_number': project, 'attempt_id': 'synthetic-run'};
      }
      if (call.method == 'finish') finished = call.arguments;
      return null;
    });
    messenger.setMockMethodCallHandler(AndroidAttestationProvider.channel, (
      call,
    ) async {
      calls.add(call);
      switch (call.method) {
        case 'key':
          return {'fingerprint_sha256': 'synthetic'};
        case 'sign':
          return Uint8List.fromList([1, 2]);
        case 'verify':
          return true;
        case 'token':
          if (failure != null) {
            throw PlatformException(code: failure!, message: 'secret detail');
          }
          return 'opaque-synthetic-token';
        case 'persistSpikeToken':
          return null;
        case 'scheduleSpike':
          return 'synthetic-work-id';
        case 'spikeStatus':
          return [
            {'state': 'SUCCEEDED', 'result_code': 'headless_token_obtained'},
          ];
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(control, null);
    messenger.setMockMethodCallHandler(
      AndroidAttestationProvider.channel,
      null,
    );
  });

  test(
    'headless path signs, verifies, requests opaque hash and privately persists token',
    () async {
      await runAttestationSpike();
      expect(calls.map((c) => c.method), [
        'loadSpikeState',
        'key',
        'sign',
        'verify',
        'token',
        'persistSpikeToken',
      ]);
      final args =
          calls.firstWhere((c) => c.method == 'token').arguments as Map;
      expect(args['cloud_project_number'], project);
      expect(args['request_hash'], matches(r'^[0-9a-f]{64}$'));
      expect(finished, {
        'ok': true,
        'phase': 'persist',
        'result_code': 'headless_token_obtained',
      });
      expect('$finished', isNot(contains('opaque-synthetic-token')));
    },
  );
  test(
    'Integrity failure remains failure and no token persistence occurs',
    () async {
      failure = 'integrity_-17';
      await runAttestationSpike();
      expect(finished, {'ok': false, 'phase': 'token', 'result_code': failure});
      expect(calls.map((c) => c.method), isNot(contains('persistSpikeToken')));
      expect('$finished', isNot(contains('secret detail')));
    },
  );
  test(
    'missing project reports key-only test rather than token success',
    () async {
      project = 0;
      await runAttestationSpike();
      expect(calls.map((c) => c.method), [
        'loadSpikeState',
        'key',
        'sign',
        'verify',
      ]);
      expect(
        (finished as Map)['result_code'],
        'key_verified_token_not_configured',
      );
    },
  );
  testWidgets('token success screen explicitly awaits server verdict', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: AttestationSpikeScreen()));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('표준 요청 토큰 발급 완료 · 서버 판정 확인 전'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
