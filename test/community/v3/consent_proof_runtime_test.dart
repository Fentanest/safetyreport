// M1b/D25: 정식 consent proof 진입점 — project number 누락 시 설정 오류 차단(P1-A).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';

void main() {
  test('주입 없는 proof 진입은 설정 오류로 실패한다 (P1-A)', () async {
    // 시험 빌드에는 project number dart-define이 없으므로 실제 proof 진입은
    // 네트워크·기기 호출 전에 attestation_configuration_error로 막힌다.
    // 정식 빌드 누락을 위젯이 아닌 진입점 수준에서 검증한다.
    expect(
      v3CloudProject,
      0,
      reason: 'test env must not inject a project number',
    );
    const policy = CommunityPolicy(
      version: '2026-09-28.1',
      consentTextSha256: 'abc',
      consentText: '본문',
    );
    await expectLater(
      V3AppRuntime.consentProof(policy),
      throwsA(
        isA<V3Failure>().having(
          (e) => e.code,
          'code',
          'attestation_configuration_error',
        ),
      ),
    );
  });
}
