// D14 staging-internal guard: a staging build goes to the Play internal track only from a branch listed in
// tool/staging_internal_policy.json (the one definition; build-apk.yml and tool/recover_staging_internal.py read it).
// Outside those branches the upload job stops FIRST with that sentence, so no internal upload happens and no later
// step fails on a missing result file (run 43833004697 hid the cause behind "file missing"). The alpha path and
// production.yml are not part of this guard.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

List<String> _jobSteps(String workflow, String job) {
  final lines = workflow.split('\n');
  final start = lines.indexWhere((l) => l == '  $job:');
  expect(start, isNonNegative, reason: 'job $job not found');
  var end = lines.length;
  for (var i = start + 1; i < lines.length; i++) {
    if (RegExp(r'^  [A-Za-z0-9_-]+:\s*$').hasMatch(lines[i])) {
      end = i;
      break;
    }
  }
  final body = lines.sublist(start + 1, end);
  final stepsAt = body.indexWhere((l) => l.trimLeft() == 'steps:');
  final indent = RegExp(r'^(\s*)- ').firstMatch(body[stepsAt + 1])!.group(1)!;
  final steps = <String>[];
  for (final line in body.skip(stepsAt + 1)) {
    if (line.startsWith('$indent- ')) {
      steps.add(line);
    } else if (steps.isNotEmpty) {
      steps[steps.length - 1] = '${steps.last}\n$line';
    }
  }
  return [body.take(stepsAt).join('\n'), ...steps];
}

int _index(List<String> steps, String needle) {
  final i = steps.indexWhere((s) => s.contains(needle));
  expect(i, isNonNegative, reason: '"$needle" not found');
  return i;
}

void main() {
  final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
  const policyCheck = r'python3 tool/staging_internal_policy.py --check-ref "$GITHUB_REF"';

  test('the policy is the one definition: listed branches and versionName, no branch literal in the workflow', () {
    final policy = jsonDecode(File('tool/staging_internal_policy.json').readAsStringSync()) as Map;
    expect(policy['uploadBranches'], ['hotfix/2.7.x-ledger-dart']);
    // Never behind production 2.7.5; the server notice min_version is compared with it (client_notice.dart:84).
    expect(policy['versionName'], '2.7.6');
    expect(workflow, isNot(contains("github.ref == 'refs/heads/")), reason: 'branch guards read the policy');
    expect(workflow, isNot(contains('feat/2.7.0')));
    expect(workflow, isNot(contains('BUILD_NAME=2.7.0')));
    expect(workflow, contains('BUILD_NAME=\$(python3 tool/staging_internal_policy.py --version-name)'));
    final local = File('tool/build_staging_android.sh').readAsStringSync();
    expect(local, contains('tool/staging_internal_policy.py" --version-name'));
    expect(local, isNot(contains('--build-name 2.7.0')));
    final script = File('tool/recover_staging_internal.py').readAsStringSync();
    expect(script, contains('policy.upload_branches()'));
    expect(script, contains('policy.version_name()'));
    expect(script, isNot(contains("'feat/2.7.0'")));
  });

  test('play-upload: the branch check runs first, and every internal step depends on it', () {
    final steps = _jobSteps(workflow, 'play-upload');
    final check = _index(steps, policyCheck);
    expect(_index(steps, 'actions/checkout@'), lessThan(check));
    expect(steps[check], contains('id: staging_policy'));
    expect(steps[check], isNot(contains('continue-on-error')));
    final commit = _index(steps, 'name: Commit verified staging AAB to internal');
    expect(check, lessThan(commit));
    for (final name in [
      'name: Commit verified staging AAB to internal',
      'name: Preserve internal track and lifecycle comparison',
      'name: Summarize internal recovery result',
    ]) {
      expect(steps[_index(steps, name)], contains("steps.staging_policy.outcome == 'success'"), reason: name);
    }
    // The alpha path is unchanged.
    final alpha = steps[_index(steps, 'name: Upload to selected test track')];
    expect(alpha, contains("if: inputs.profile != 'staging-internal'"));
    expect(alpha, contains('track: alpha'));
  });

  test('recover-internal: the same branch check before any artifact download or commit', () {
    final steps = _jobSteps(workflow, 'recover-internal');
    final check = _index(steps, policyCheck);
    expect(check, lessThan(_index(steps, 'actions/download-artifact@')));
    expect(check, lessThan(_index(steps, 'name: Commit original signed AAB to internal')));
    expect(steps.where((s) => s.contains('steps.staging_policy.outputs.version_name')).length, 2);
  });

  test('outside the listed branches the check fails with the plain sentence (exit 1)', () async {
    for (final (ref, code) in [
      ('refs/heads/hotfix/2.7.x-ledger-dart', 0),
      ('refs/heads/main', 1),
      ('refs/heads/feat/2.7.0', 1),
    ]) {
      final r = await Process.run('python3', ['tool/staging_internal_policy.py', '--check-ref', ref]);
      expect(r.exitCode, code, reason: ref);
      if (code == 1) expect(r.stdout as String, contains('허용된 브랜치(hotfix/2.7.x-ledger-dart)에서만'));
    }
  });
}
