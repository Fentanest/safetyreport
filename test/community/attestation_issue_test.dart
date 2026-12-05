import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/attestation/attestation_issue.dart';
import 'package:safetyreport/community/attestation/local_spike_harness.dart';
import 'package:safetyreport/widgets/attestation_issue_notice.dart';
import 'local_spike_harness_test.dart' show config;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final reason in [
    'attestation_configuration_error',
    'attestation_temporary',
  ]) {
    test('$reason is retryable and starts again from a new proof', () async {
      final harness = LocalSpikeHarness(
        config(),
        MockClient(
          (_) async => http.Response(
            jsonEncode({
              'error': {
                'code': reason == 'attestation_temporary'
                    ? 'attestation_unavailable'
                    : reason,
                'reason_code': reason,
                'retryable': true,
              },
            }),
            503,
          ),
        ),
      );
      await expectLater(
        harness.nonce({'public_key_jwk': {}}),
        throwsA(
          isA<SpikeHarnessFailure>()
              .having((e) => e.retryable, 'retryable', true)
              .having((e) => e.requiresNewProof, 'fresh nonce/proof', true),
        ),
      );
      await AttestationIssueStore.save(
        'ownerA',
        AttestationIssue(
          code: 'attestation_unavailable',
          reason: reason,
          retryable: true,
        ),
      );
      expect((await AttestationIssueStore.load('ownerA'))!.retryable, true);
    });
  }
  test('mobile accepts exactly the public contract reason allowlist', () {
    final schema =
        jsonDecode(
              File(
                'contracts/community-ingest-v3/error.schema.json',
              ).readAsStringSync(),
            )
            as Map;
    final expected =
        ((((schema['properties'] as Map)['error'] as Map)['properties']
                    as Map)['reason_code']
                as Map)['enum']
            as List;
    expect(publicAttestationReasons, expected.toSet());
    expect(publicAttestationReason('certificate_mismatch'), isNull);
    expect(publicAttestationReason({'secret': 'value'}), isNull);
  });
  test('reason is primary while generic API code is retained', () async {
    final harness = LocalSpikeHarness(
      config(),
      MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {
              'code': 'attestation_failed',
              'reason_code': 'device_integrity_failed',
              'secondary_reasons': ['private_detail'],
            },
          }),
          403,
        ),
      ),
    );
    await expectLater(
      harness.nonce({'public_key_jwk': {}}),
      throwsA(
        isA<SpikeHarnessFailure>()
            .having((e) => e.code, 'code', 'attestation_failed')
            .having((e) => e.reason, 'primary', 'device_integrity_failed'),
      ),
    );
  });
  test('unknown server reason cannot reach persisted notice', () async {
    await AttestationIssueStore.save(
      'ownerA',
      const AttestationIssue(
        code: 'attestation_failed',
        reason: 'private_detail',
      ),
    );
    expect((await AttestationIssueStore.load('ownerA'))!.reason, isNull);
    expect(await AttestationIssueStore.load('ownerB'), isNull);
    await AttestationIssueStore.save('ownerA', null);
    expect(await AttestationIssueStore.load('ownerA'), isNull);
  });
  testWidgets(
    'settings notice displays primary reason and hides another owner record',
    (tester) async {
      var owner = 'ownerA';
      await AttestationIssueStore.save(
        owner,
        const AttestationIssue(
          code: 'attestation_failed',
          reason: 'device_integrity_failed',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AttestationIssueNotice(owner: () async => owner),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('기기 확인 실패 (device_integrity_failed)'), findsOneWidget);
      expect(find.text('이 휴대폰은 기기 확인(Google Play 확인)을 통과하지 못했어요.'), findsOneWidget);
      expect(
        find.text(
          '이 휴대폰에서는 지도에 신고를 보낼 수 없어요. 휴대폰 소프트웨어를 바꿨다면(루팅 등) 이 확인을 통과하지 못해요. 다른 휴대폰에서 공유해 주세요.',
        ),
        findsOneWidget,
      );
      owner = 'ownerB';
      AttestationIssueStore.changed.value++;
      await tester.pumpAndSettle();
      expect(find.textContaining('기기 확인 실패'), findsNothing);
    },
  );

  const nextSteps = {
    'device_integrity_failed':
        '이 휴대폰에서는 지도에 신고를 보낼 수 없어요. 휴대폰 소프트웨어를 바꿨다면(루팅 등) 이 확인을 통과하지 못해요. 다른 휴대폰에서 공유해 주세요.',
    'app_unrecognized':
        'Play 스토어에서 설치한 앱에서만 보낼 수 있어요. Play 스토어에서 앱을 설치해 주세요.',
    'play_services_unavailable':
        'Google Play 서비스를 켜거나 업데이트한 뒤 다시 확인해 주세요.',
    'attestation_configuration_error':
        '서버를 고치면 자동으로 이어서 보내요. 따로 할 일은 없어요.',
  };
  for (final MapEntry(key: reason, value: nextStep) in nextSteps.entries) {
    test('$reason explains what the user can do next', () {
      final issue = AttestationIssue(
        code: 'attestation_failed',
        reason: reason,
        retryable: reason == 'attestation_configuration_error',
      );
      expect(issue.message, isNotEmpty);
      expect(issue.nextStep, nextStep);
    });

    testWidgets('settings notice shows the next step for $reason', (
      tester,
    ) async {
      await AttestationIssueStore.save(
        'ownerA',
        AttestationIssue(
          code: 'attestation_failed',
          reason: reason,
          retryable: reason == 'attestation_configuration_error',
        ),
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AttestationIssueNotice(owner: _ownerA),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(nextStep), findsOneWidget);
      expect(find.textContaining(reason), findsOneWidget);
    });
  }

  test('temporary failure keeps its retry in the reason sentence only', () {
    const issue = AttestationIssue(
      code: 'attestation_unavailable',
      reason: 'attestation_temporary',
      retryable: true,
    );
    expect(issue.message, '기기 확인을 지금은 할 수 없어요. 나중에 다시 시도해요.');
    expect(issue.nextStep, isNull);
  });

  test('unknown reason offers automatic retry only when it is scheduled', () {
    expect(
      const AttestationIssue(code: 'attestation_failed', retryable: true).nextStep,
      '잠시 뒤 자동으로 다시 시도해요. 계속되면 설정의 도움·문의로 알려 주세요.',
    );
    expect(
      const AttestationIssue(code: 'attestation_failed').nextStep,
      '설정의 도움·문의로 알려 주세요.',
    );
    expect(
      const AttestationIssue(code: 'rate_limited', retryable: true).nextStep,
      '잠시 뒤 다시 시도해 주세요.',
    );
  });
}

Future<String?> _ownerA() async => 'ownerA';
