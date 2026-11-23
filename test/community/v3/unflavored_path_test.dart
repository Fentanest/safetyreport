import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_storage_scope.dart';

// A1-2: v3 라우팅은 서버 광고 기반 resolveV3Activation으로만 한다.
// staging 전용 진입(비밀번호 로그인·합성 seed·저장소 namespace)은 그대로 둔다.
void main() {
  test('test env is unflavored and staging sources stay gated', () {
    expect(isStagingBuild, isFalse);
    expect(
      () => requireProductionSource(),
      returnsNormally,
      reason: 'production path must not throw in an unflavored build',
    );
    final scope = File(
      'lib/services/app_storage_scope.dart',
    ).readAsStringSync();
    expect(scope, contains("appFlavor == 'staging'"));
  });

  test(
    'v3 routing goes through the capability decision, not the flavor flag',
    () {
      final hits = <String>[];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final text = entity.readAsStringSync();
        if (text.contains('V3AppRuntime')) hits.add(entity.path);
      }
      // 참조는 v3 lane·업로더·동의 proof 경로로 한정된다(M1b: 온보딩 staging 분기 해소).
      // campaign/challenge adapter는 V3AppRuntime을 직접 참조하지 않고 run_identity 경유.
      // 공유 설정 화면은 지도 공유 동의의 새 진입으로 같은 proof 경로를 쓴다.
      expect(hits.map((p) => p.replaceAll('\\', '/')).toSet(), {
        'lib/community/upload/community_uploader.dart',
        'lib/community/v3/app_runtime.dart',
        'lib/screens/community_onboarding_screen.dart',
        'lib/screens/sharing_setup_screen.dart',
      });
      final uploader = File(
        'lib/community/upload/community_uploader.dart',
      ).readAsStringSync();
      expect(uploader, contains('resolveV3Activation'));
      expect(uploader, contains('V3Activation.v3'));
      // 업로드 lane과 nextDueAt의 분기는 활성화 판정을 통한다(직접 flavor 분기 없음).
      expect(uploader, contains('await _resolveV3Activation(ctx)'));
      expect(uploader, contains('if (await _isV3ActiveLocal(ctx))'));
      final onboarding = File(
        'lib/screens/community_onboarding_screen.dart',
      ).readAsStringSync();
      // M1b/D25: proof는 staging 분기로 가리지 않는다. 정식 fresh·reconsent 모두 생성.
      expect(onboarding, isNot(contains('isStagingBuild')));
      expect(onboarding, contains('consentProof'));
      expect(onboarding, contains('isConsentProofStale'));
      final sharingSetup = File(
        'lib/screens/sharing_setup_screen.dart',
      ).readAsStringSync();
      // 지도 공유 동의도 같은 규칙: staging 분기 없이 정식 proof만 쓴다.
      expect(sharingSetup, isNot(contains('isStagingBuild')));
      expect(sharingSetup, contains('consentProof'));
    },
  );

  // The M1b half "campaign/challenge are production-allowed" referred to the
  // campaign/challenge products retired by D185 and physically removed with
  // their 56 files (d47c6341); their absence is asserted by
  // retired_product_graph_test 'retired 56 files are absent'. The live
  // requirement here is that staging-only code stays gated.
  test('staging-only modules stay gated (M1b)', () {
    // 비밀번호 로그인·합성 seed·저장소 namespace·AOT 자산은 staging 전용이다.
    final seed = File('lib/staging/seed_fixture.dart').readAsStringSync();
    expect(seed, contains('staging_flavor_required'));
    final stagingAuth = File(
      'lib/staging/staging_auth_service.dart',
    ).readAsStringSync();
    expect(stagingAuth, contains('staging_flavor_required'));
    final scope = File(
      'lib/services/app_storage_scope.dart',
    ).readAsStringSync();
    expect(scope, contains("appFlavor == 'staging'"));
    // Production code outside lib/staging never imports staging-only code
    // except the staging entry itself.
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll('\\', '/');
      if (path.startsWith('lib/staging/') || path == 'lib/staging_main.dart') {
        continue;
      }
      expect(
        RegExp(
          r"""(?:import|export)\s+['"](?:package:safetyreport/|(?:\.\./)*)staging/""",
        ).hasMatch(entity.readAsStringSync()),
        isFalse,
        reason: '$path must not import staging-only code',
      );
    }
  });

  test('panel has no flavor branch; numbers come from the status lane', () {
    final panel = File(
      'lib/widgets/community_upload_panel.dart',
    ).readAsStringSync();
    expect(panel, isNot(contains('isStagingBuild')));
    expect(panel, contains('lastCentralAckAt'));
  });
}
