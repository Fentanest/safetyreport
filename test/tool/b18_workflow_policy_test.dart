import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

List<String> _steps(String workflow, String job) {
  final source = File('.github/workflows/$workflow.yml').readAsStringSync();
  final jobs = source.split(RegExp(r'^  [\w-]+:[ \t]*$', multiLine: true));
  final headers = RegExp(
    r'^  ([\w-]+):[ \t]*$',
    multiLine: true,
  ).allMatches(source).map((m) => m[1]).toList();
  expect(headers, contains(job));
  final section = jobs[headers.indexOf(job) + 1];
  final first = RegExp(r'^([ ]*)- ', multiLine: true).firstMatch(section)!;
  return section
      .split(RegExp('^${first[1]}- ', multiLine: true))
      .skip(1)
      .toList();
}

void _unconditional(String step) {
  expect(
    step,
    isNot(contains(RegExp(r'^\s*(?:if|continue-on-error):', multiLine: true))),
  );
}

void main() {
  test('production, alpha and internal publish the checked download', () {
    for (final (workflow, job) in [
      ('production', 'play-production'),
      ('build-apk', 'play-upload'),
    ]) {
      final rows = _steps(workflow, job);
      final check = rows.indexWhere((step) => step.contains('id: paths'));
      expect(check, greaterThanOrEqualTo(0));
      _unconditional(rows[check]);
      expect(rows[check], contains('check_b18_artifact.py --release'));
      expect(rows[check], contains('--build-record artifacts/mapping'));
      expect(rows[check], contains('--github-output'));
      final upload = rows.indexWhere((step) => step.contains('uses: r0adkll/'));
      expect(upload, greaterThan(check));
      expect(
        rows[upload],
        contains(r'releaseFiles: ${{ steps.paths.outputs.aab }}'),
      );
      if (workflow == 'build-apk') {
        final internal = rows.where(
          (step) => step.contains('recover_staging_internal.py'),
        );
        expect(internal, hasLength(2));
        for (final row in internal) {
          expect(rows.indexOf(row), greaterThan(check));
          expect(row, contains(r'--aab "${{ steps.paths.outputs.aab }}"'));
        }
      }
    }
    final reuse = _steps('build-apk', 'recover-internal');
    expect(
      reuse.join('\n'),
      contains(r'--directory reuse-artifact --aab "$AAB_PATH"'),
    );
    final recover = File('tool/recover_staging_internal.py').readAsStringSync();
    expect(recover, contains('verify_b18_isolation(aab, expected=digest)'));
    expect(
      recover.indexOf('verify_b18_isolation(aab, expected=digest)'),
      lessThan(recover.indexOf('if args.validate_only')),
    );
  });

  test('normal release APK and AAB validation is shared by all profiles', () {
    for (final workflow in ['build-apk', 'production']) {
      final build = _steps(workflow, 'build-aab');
      final command = build.indexWhere(
        (step) => step.contains('bash ./build_android_release.sh'),
      );
      final upload = build.indexWhere(
        (step) => step.contains('name: Upload AAB artifact'),
      );
      expect(command, greaterThanOrEqualTo(0));
      expect(upload, greaterThan(command));
    }
    final script = File('build_android_release.sh').readAsStringSync();
    expect(
      script,
      contains(
        r'  cp "$APK_BUILT" "$APK_PATH"'
        '\n'
        r'  python3 tool/check_b18_artifact.py --release "$APK_PATH"',
      ),
    );
    expect(
      script,
      contains(
        r'cp "$AAB_BUILT" "$AAB_PATH"'
        '\n'
        r'python3 tool/check_b18_artifact.py --release "$AAB_PATH"',
      ),
    );
    final devScript = File('build_test_apk.sh').readAsStringSync();
    expect(
      devScript,
      contains(r'check_b18_artifact.py" --release "$APK_DEST"'),
    );
    final dev = _steps('build-dev-apk', 'build-dev-apk');
    final build = dev.indexWhere((step) => step.contains('id: build'));
    final upload = dev.indexWhere(
      (step) => step.contains('name: Upload dev APK artifact'),
    );
    expect(build, greaterThanOrEqualTo(0));
    expect(upload, greaterThan(build));
    expect(
      dev[build],
      contains(r'check_b18_artifact.py --release "dist-dev/${NAME}.apk"'),
    );
    expect(
      dev[build],
      contains(r'--sha256-file "dist-dev/${NAME}.apk.sha256"'),
    );
  });

  test(
    'verify runs source isolation and independent contamination contrasts',
    () {
      final guard = _steps('verify', 'verify').singleWhere(
        (step) => step.contains('name: Verify B18 build isolation'),
      );
      _unconditional(guard);
      expect(guard, contains('check_b18_artifact.py --source-only'));
      expect(guard, contains('test_check_b18_artifact.py'));
    },
  );
}
