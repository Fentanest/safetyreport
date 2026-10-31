import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_storage_scope.dart';

// A1-1: v3 runtime은 isStagingBuild일 때만 돈다. 이 gate를 걷어내는 것은
// A1-2 범위이므로, 무-flavor(정식) 빌드 경로는 그대로여야 한다.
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

  test('V3AppRuntime is referenced only from staging-guarded code', () {
    final hits = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final text = entity.readAsStringSync();
      if (text.contains('V3AppRuntime')) hits.add(entity.path);
    }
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
    expect(uploader, contains('if (isStagingBuild)'));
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
