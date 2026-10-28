import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'production import graph excludes staging login and synthetic seed',
    () async {
      final result = await Process.run('python3', [
        'tool/check_staging_artifacts.py',
        '--source-only',
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    },
  );
  test(
    'unflavored release scripts retain original output paths and no staging target',
    () {
      final script = File('build_android_release.sh').readAsStringSync();
      expect(script, contains('outputs/flutter-apk/app-release.apk'));
      expect(script, contains('outputs/bundle/release/app-release.aab'));
      expect(
        script,
        contains(
          'ANDROID_BUILD_PROFILE="\${ANDROID_BUILD_PROFILE:-production}"',
        ),
      );
      expect(script, contains('PROFILE_ARGS=()'));
      expect(
        script,
        contains(r'check_staging_artifacts.py --production "$AAB_BUILT"'),
      );
      expect(
        script,
        contains(r'check_staging_artifacts.py --production "$APK_BUILT"'),
      );
      final gradle = File('android/app/build.gradle.kts').readAsStringSync();
      expect(gradle, contains('staging requires an explicit --flavor staging'));
      expect(
        gradle,
        contains('staging release must retain the Play package name'),
      );
    },
  );
}
