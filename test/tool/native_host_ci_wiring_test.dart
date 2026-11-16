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
    const tests = r'"$flutter_cli" test --no-pub "${test_args[@]}"';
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

  test('the recovery host resolves Robolectric like the Gradle unit tests (no hand-filled /tmp directory)', () {
    final build = File('test/native/android_campaign_host/build_recovery_host.py').readAsStringSync();
    expect(build, isNot(contains('gatedb-review-robolectric')));
    expect(build, isNot(contains('robolectric.offline=true')));
  });
}
