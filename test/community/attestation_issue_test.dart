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
      owner = 'ownerB';
      AttestationIssueStore.changed.value++;
      await tester.pumpAndSettle();
      expect(find.textContaining('기기 확인 실패'), findsNothing);
    },
  );
}
