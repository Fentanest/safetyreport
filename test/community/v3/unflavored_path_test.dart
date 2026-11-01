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
    final scope = File('lib/services/app_storage_scope.dart').readAsStringSync();
    expect(scope, contains("appFlavor == 'staging'"));
  });

  test('v3 routing goes through the capability decision, not the flavor flag',
      () {
    final hits = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final text = entity.readAsStringSync();
      if (text.contains('V3AppRuntime')) hits.add(entity.path);
    }
    // 참조는 v3 lane·업로더·온보딩 staging 분기로 한정된다(신규 진입점 없음).
    expect(
      hits.map((p) => p.replaceAll('\\', '/')).toSet(),
      {
        'lib/community/upload/community_uploader.dart',
        'lib/community/v3/app_runtime.dart',
        'lib/screens/community_onboarding_screen.dart',
      },
    );
    final uploader =
        File('lib/community/upload/community_uploader.dart').readAsStringSync();
    expect(uploader, contains('resolveV3Activation'));
    expect(uploader, contains('V3Activation.v3'));
    // 업로드 lane과 nextDueAt의 분기는 활성화 판정을 통한다(직접 flavor 분기 없음).
    expect(uploader, contains('await _resolveV3Activation(ctx)'));
    expect(uploader, contains('if (await _isV3ActiveLocal(ctx))'));
    final onboarding =
        File('lib/screens/community_onboarding_screen.dart').readAsStringSync();
    expect(onboarding, contains('isStagingBuild'));
  });

  test('panel has no flavor branch; numbers come from the status lane', () {
    final panel =
        File('lib/widgets/community_upload_panel.dart').readAsStringSync();
    expect(panel, isNot(contains('isStagingBuild')));
    expect(panel, contains('lastCentralAckAt'));
  });
}
