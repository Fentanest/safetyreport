// The host-backed Dart tests need the real Kotlin control hosts. CI must build them from the checkout and name them
// before running those tests: verify (tool/verify_refactoring.sh, both hosts) and the build-apk staging step
// (`flutter test --flavor staging test/staging`, the v2 host). Without this, CI failed 213 verify tests and 5 staging
// tests with actual_native_host_required (runs 43810696187, 43816548036).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void _before(String text, String first, String then, String where) {
  final a = text.indexOf(first);
  final b = text.indexOf(then);
  expect(a, isNonNegative, reason: '$where: "$first" missing');
  expect(b, isNonNegative, reason: '$where: "$then" missing');
  expect(a < b, isTrue, reason: '$where: "$first" must come before "$then"');
}

void main() {
  test('verify builds both hosts and names them before the Dart tests', () {
    final verify = File('tool/verify_refactoring.sh').readAsStringSync();
    const tests = r'flutter_test_checked "$verify_root/flutter-test.json" --no-pub "${test_args[@]}"';
    _before(verify, 'bash tool/build_native_control_hosts.sh all', tests, 'verify_refactoring.sh');
    _before(verify, 'export SR_CONTROL_V2_HOST=', tests, 'verify_refactoring.sh');
    _before(verify, 'export SR_CONTROL_RECOVERY_HOST=', tests, 'verify_refactoring.sh');
    // The recovery host build needs the Gradle wrapper and local.properties, prepared before it.
    _before(verify, 'for relative in gradlew gradle/wrapper/gradle-wrapper.jar', 'bash tool/build_native_control_hosts.sh all', 'verify_refactoring.sh');
    _before(verify, 'flutter.sdk=', 'bash tool/build_native_control_hosts.sh all', 'verify_refactoring.sh');
  });

  test('the build-apk staging step builds the v2 host and names it before the staging tests', () {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    const tests = r'"$FLUTTER_BIN" test --flavor staging test/staging';
    _before(workflow, 'bash tool/build_native_control_hosts.sh v2', tests, 'build-apk.yml');
    _before(workflow, 'export SR_CONTROL_V2_HOST=', tests, 'build-apk.yml');
  });

  test('the shared host build script builds from this checkout with an explicit JDK', () {
    final script = File('tool/build_native_control_hosts.sh').readAsStringSync();
    expect(script, contains('test/native/android_campaign_host/build_v2.py'));
    expect(script, contains('test/native/android_campaign_host/build_recovery_host.py'));
    expect(script, contains('set -euo pipefail'));
  });

  test('host processes resolve Robolectric like the Gradle unit tests (no hand-filled /tmp directory)', () {
    // A directory filled by hand on one PC (/tmp/gatedb-review-robolectric) does not exist on the CI runner: a
    // child JVM pointed at it exits at once with "Unable to locate dependency" (CI run 43861574961).
    final offenders = <String>[];
    for (final root in [
      'test/native/android_campaign_host',
      'packages/community_attestation/android/src/test',
      'packages/app_file_storage/android/src/test',
    ]) {
      for (final f in Directory(root).listSync(recursive: true).whereType<File>()) {
        if (!(f.path.endsWith('.py') || f.path.endsWith('.kt') || f.path.endsWith('.sh'))) continue;
        final text = f.readAsStringSync();
        if (text.contains('gatedb-review-robolectric') || text.contains('robolectric.offline=true')) {
          offenders.add(f.path);
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test('verify runs the checks that used to run only by hand, after the hosts are built', () {
    final verify = File('tool/verify_refactoring.sh').readAsStringSync();
    const hosts = 'bash tool/build_native_control_hosts.sh all';
    for (final check in [
      'python3 tool/prefs_key_inventory.py --check',
      'for host_test in test/native/android_campaign_host/test_*.py; do',
      'ENGINE_ORPHAN_LAUNCHER="\$SR_CONTROL_RECOVERY_HOST"',
      'bash android/gradlew -p android :app_file_storage:testDebugUnitTest',
    ]) {
      expect(verify, contains(check));
    }
    _before(verify, hosts, 'for host_test in test/native/android_campaign_host/test_*.py; do', 'verify_refactoring.sh');
    _before(verify, hosts, 'ENGINE_ORPHAN_LAUNCHER=', 'verify_refactoring.sh');
    // Every end-to-end Dart integration that `flutter test` does not pick up by name is listed explicitly.
    final integrations = Directory('test/native/android_campaign_host')
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .where((n) => n.startsWith('dart_') && n.endsWith('_integration.dart'))
        .toList();
    expect(integrations, isNotEmpty);
    for (final name in integrations) {
      expect(verify, contains('test/native/android_campaign_host/$name'), reason: '$name is not run by verify');
    }
  });
}
