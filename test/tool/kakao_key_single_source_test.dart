// The direct Kakao native app key has ONE source: `--dart-define=KAKAO_NATIVE_APP_KEY`.
// The app compiles it with String.fromEnvironment and Gradle reads the same value from Flutter's
// `dart-defines` for the manifest scheme. A build that gave Gradle an environment variable but not the
// dart-define used to succeed with a key-less app (2026-11-15 S20 preview). Verified by real builds
// on 2026-11-15: env only → Gradle stops packaging; dart-define only → manifest and app both carry it.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Gradle takes the key from dart-defines only and stops packaging when empty', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    expect(gradle, isNot(contains('System.getenv("KAKAO_NATIVE_APP_KEY")')));
    expect(gradle, contains('project.findProperty("dart-defines")'));
    expect(gradle, contains('dartDefines["KAKAO_NATIVE_APP_KEY"]'));
    // Packaging is judged from this app's scheduled tasks, not from command-line text (a test filter
    // such as …NativeInstallationInspectTest once stopped a unit-test run).
    expect(gradle, contains('gradle.taskGraph.whenReady {'));
    expect(gradle, contains('task.project == appProject'));
    expect(gradle, contains('if (packaging && kakaoNativeAppKey.isEmpty())'));
    expect(gradle, isNot(contains('packagingRequested')));
    expect(
      gradle,
      contains('manifestPlaceholders["KAKAO_NATIVE_APP_KEY"] = kakaoNativeAppKey'),
    );
  });

  test('the app reads the same dart-define', () {
    final owner = File(
      'lib/services/local_owner/direct_kakao_owner.dart',
    ).readAsStringSync();
    expect(owner, contains("String.fromEnvironment(\n    'KAKAO_NATIVE_APP_KEY',"));
  });

  test('every app build command passes the key as a dart-define', () {
    final sources = [
      File('build_android_release.sh'),
      File('build_test_apk.sh'),
      File('tool/build_staging_android.sh'),
      File('tool/run_official_binding_rc.py'),
      File('tool/m1f_channel_join.py'),
      ...Directory('.github/workflows')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.yml')),
    ];
    final build = RegExp(r"""build['", ]+(apk|appbundle)""");
    final found = <String>[];
    for (final file in sources) {
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.trimLeft().startsWith('#') || !build.hasMatch(line)) continue;
        // The command may continue on following lines (shell `\` or an args array).
        final command = lines.skip(i).take(6).join('\n');
        final passes = command.contains('KAKAO_NATIVE_APP_KEY=') ||
            command.contains('PROFILE_ARGS') ||
            command.contains('KAKAO_DART_DEFINE_ARGS') ||
            command.contains('TASK_ARGS');
        if (!passes) found.add('${file.path}:${i + 1}');
      }
    }
    expect(found, isEmpty, reason: 'build commands without the Kakao dart-define');
    // The argument arrays used above carry the define.
    expect(
      File('build_android_release.sh').readAsStringSync(),
      contains('"--dart-define=KAKAO_NATIVE_APP_KEY=\$KAKAO_NATIVE_APP_KEY"'),
    );
    expect(
      File('build_test_apk.sh').readAsStringSync(),
      contains('KAKAO_DART_DEFINE_ARGS=("--dart-define=KAKAO_NATIVE_APP_KEY=\$KAKAO_NATIVE_APP_KEY")'),
    );
    expect(
      File('tool/build_staging_android.sh').readAsStringSync(),
      contains('"--dart-define=KAKAO_NATIVE_APP_KEY=\$KAKAO_NATIVE_APP_KEY")'),
    );
  });
}
