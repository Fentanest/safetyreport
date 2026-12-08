// D255 release gate wiring: tool/release_gate_first_bind.py (CREATION-SCOPE §4, the first native bind goes through
// creation activation only) must run in CI and stop it on exit 1 — in production.yml's build-aab job after the
// checkout and before the AAB build, and in verify.yml (every PR and the release's verify job) before the build/test
// step. The step must be unconditional and must not tolerate failure.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// Reuse the parser pinned in the Flutter test tools' dependency graph.
// ignore: depend_on_referenced_packages
import 'package:yaml/yaml.dart';

const _gate = 'python3 tool/release_gate_first_bind.py';

List<String> _jobLines(String workflow, String job) {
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
  return lines.sublist(start + 1, end);
}

/// Parse the workflow file as YAML so `needs:` is read as a structure, not text.
/// Text scanning only saw the first line of a multi-line `needs:` list.
Map<String, YamlMap> _jobs(String workflow) {
  final jobs = (loadYaml(workflow) as YamlMap)['jobs'] as YamlMap;
  return <String, YamlMap>{
    for (final entry in jobs.entries) '${entry.key}': entry.value as YamlMap,
  };
}

YamlMap _job(String workflow, String name) {
  final job = _jobs(workflow)[name];
  expect(job, isNotNull, reason: 'job $name not found');
  return job!;
}

/// A job's dependencies in all three supported spellings:
/// `needs: a`, `needs: [a, b]` and a multi-line `needs:\n  - a\n  - b` list.
List<String> _needs(YamlMap job) {
  final needs = job['needs'];
  if (needs == null) return const <String>[];
  if (needs is YamlList) return <String>[for (final value in needs) '$value'];
  return <String>['$needs'];
}

String? _condition(YamlMap job) {
  final value = job['if'];
  if (value == null) return null;
  final text = value.toString().trim();
  final expression = text.startsWith(r'${{')
      ? text.substring(3)
      : text;
  final unwrapped = expression.endsWith('}}')
      ? expression.substring(0, expression.length - 2)
      : expression;
  // Folded/continued YAML scalars keep line breaks around more-indented lines;
  // the GitHub expression ignores that whitespace.
  return unwrapped.replaceAll(RegExp(r'\s+'), ' ').trim();
}

Map<String, List<String>> _dependencyGraph(String workflow) => <String, List<String>>{
  for (final entry in _jobs(workflow).entries) entry.key: _needs(entry.value),
};

/// Jobs that follow a conditionally skipped ancestor but lack an explicit status
/// function (always()/cancelled()/success()/failure()) in their own `if:`.
List<String> _statusFunctionViolations(String workflow) {
  final jobs = _jobs(workflow);
  final conditions = <String, String>{};
  for (final entry in jobs.entries) {
    final condition = _condition(entry.value);
    if (condition != null) conditions[entry.key] = condition;
  }
  Set<String> ancestors(String name) {
    final seen = <String>{};
    void walk(String n) {
      for (final parent in _needs(jobs[n]!)) {
        if (seen.add(parent)) walk(parent);
      }
    }

    walk(name);
    return seen;
  }

  final explicit = RegExp(r'always\(\)|cancelled\(\)|success\(\)|failure\(\)');
  return <String>[
    for (final name in jobs.keys)
      if (ancestors(name).any(conditions.containsKey) &&
          !explicit.hasMatch(conditions[name] ?? ''))
        name,
  ];
}

/// The step blocks of [job] in [workflow], in order: each block is the text from one `- ` step line to the next.
List<String> _steps(String workflow, String job) {
  final body = _jobLines(workflow, job);
  final stepsAt = body.indexWhere((l) => l.trimLeft() == 'steps:');
  expect(stepsAt, isNonNegative, reason: 'job $job has no steps');
  final stepIndent = RegExp(r'^(\s*)- ').firstMatch(body[stepsAt + 1])!.group(1)!;
  final steps = <String>[];
  for (final line in body.skip(stepsAt + 1)) {
    if (line.startsWith('$stepIndent- ')) {
      steps.add(line);
    } else if (steps.isNotEmpty) {
      steps[steps.length - 1] = '${steps.last}\n$line';
    }
  }
  return steps;
}

int _indexOf(List<String> steps, bool Function(String) test, String what) {
  final i = steps.indexWhere(test);
  expect(i, isNonNegative, reason: '$what step not found');
  return i;
}

void _expectGateBefore(String file, String job, bool Function(String) build, String buildName) {
  final steps = _steps(File(file).readAsStringSync(), job);
  final checkout = _indexOf(steps, (s) => s.contains('actions/checkout@'), 'checkout');
  final gate = _indexOf(steps, (s) => s.contains(_gate), 'release gate');
  final target = _indexOf(steps, build, buildName);
  expect(checkout < gate, isTrue, reason: '$file $job: the gate checks the checked-out code');
  expect(gate < target, isTrue, reason: '$file $job: the gate runs before $buildName');
  final step = steps[gate];
  expect(step, isNot(contains('continue-on-error')), reason: 'a failing gate must stop the job');
  expect(RegExp(r'^\s*if:', multiLine: true).hasMatch(step), isFalse, reason: 'the gate is unconditional');
}

void main() {
  test('production build-aab: the release gate runs after checkout and before the AAB build', () {
    _expectGateBefore(
      '.github/workflows/production.yml',
      'build-aab',
      (s) => s.contains('name: Build AAB with pinned Flutter CLI'),
      'Build AAB',
    );
  });

  test('verify: the release gate runs before the pinned-SDK verification', () {
    _expectGateBefore(
      '.github/workflows/verify.yml',
      'verify',
      (s) => s.contains('python3 tool/verify_shards.py run'),
      'verify_refactoring',
    );
  });

  test('verify preflight pins Python before both local lanes', () {
    final steps = _steps(
      File('.github/workflows/verify.yml').readAsStringSync(), 'verify',
    );
    final python = _indexOf(steps, (step) => step.contains('actions/setup-python@'), 'Python setup');
    final version = _indexOf(steps, (step) => step.contains('run: python3 --version'), 'Python version');
    final verify = _indexOf(steps, (step) => step.contains('python3 tool/verify_shards.py run'), 'the local lanes');
    expect(steps[python], contains("python-version: '3.14'"));
    expect(RegExp(r'^\s*if:', multiLine: true).hasMatch(steps[python]), isFalse);
    expect(python, lessThan(version));
    expect(version, lessThan(verify));
  });

  test('the gate passes on this tree (first bind only through creation activation)', () async {
    final result = await Process.run('python3', ['tool/release_gate_first_bind.py']);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  test('verify dispatch records the staging mode used by the SDK verification', () {
    final workflow = File('.github/workflows/verify.yml').readAsStringSync();
    final dispatch = workflow
        .split('  workflow_dispatch:')
        .last
        .split('  workflow_call:')
        .first;
    expect(dispatch, contains('staging_contracts:'));
    expect(dispatch, contains('type: boolean'));
    expect(dispatch, contains('default: false'));
    final step = _steps(
      workflow,
      'verify',
    ).singleWhere((step) => step.contains('python3 tool/verify_shards.py run'));
    expect(step, contains("inputs.staging_contracts && 'true' || 'false'"));
    expect(
      step,
      contains(
        r'''printf '== verify staging_contracts: %s\n' "$VERIFY_STAGING_CONTRACTS"''',
      ),
    );
    expect(step, contains('VERIFY_REUSE_PROOF='));
    expect(workflow, contains("github.event_name == 'workflow_dispatch'"));
    expect(workflow, contains('.github/workflows/verify.yml@'));
    final publish = _steps(
      workflow,
      'verify',
    ).singleWhere((step) => step.contains('Publish verify reuse proof'));
    expect(publish, contains('actions/upload-artifact@v7'));
    expect(
      publish,
      contains(
        r'verify-reuse-${{ github.run_id }}-${{ github.run_attempt }}-${{ github.sha }}',
      ),
    );
    expect(publish, contains('retention-days: 1'));
    expect(publish, contains('if-no-files-found: error'));
  });

  test(
    'build-apk gates version allocation and the AAB on verify or validated reuse',
    () {
      final workflow = File(
        '.github/workflows/build-apk.yml',
      ).readAsStringSync();
      String job(String name) => _jobLines(workflow, name).join('\n');
      expect(workflow, contains('      verified_run_id:'));
      expect(
        job('verify'),
        contains(
          "if: inputs.reuse_run_id == '' && inputs.verified_run_id == ''",
        ),
      );
      expect(job('verify'), contains("inputs.profile == 'staging-internal'"));
      final validation = job('validate-verify-reuse');
      expect(validation, contains("inputs.verified_run_id != ''"));
      expect(validation, contains('actions: read'));
      expect(validation, contains(r'ref: ${{ github.sha }}'));
      expect(validation, contains('fetch-depth: 0'));
      expect(
        validation,
        contains(r'VERIFIED_RUN_ID: ${{ inputs.verified_run_id }}'),
      );
      expect(validation, contains(r'REUSE_RUN_ID: ${{ inputs.reuse_run_id }}'));
      expect(validation, contains('python3 tool/verify_run_reuse.py'));
      expect(validation, isNot(contains('continue-on-error')));
      const approved =
          "needs.verify.result == 'success' || needs.validate-verify-reuse.result == 'success'";
      final version = job('next-version-code');
      expect(version, contains('needs: [verify, validate-verify-reuse]'));
      expect(version, contains("!cancelled() && !inputs.verify_reuse_only"));
      expect(version, contains("inputs.reuse_run_id == ''"));
      expect(version, contains(approved));
      final build = job('build-aab');
      expect(
        build,
        contains('needs: [verify, validate-verify-reuse, next-version-code]'),
      );
      expect(
        build,
        contains(
          "!cancelled() && !inputs.verify_reuse_only && needs.next-version-code.result == 'success'",
        ),
      );
      expect(build, contains(approved));
      expect(
        job('recover-internal'),
        contains(
          "(inputs.profile == 'staging-internal' || inputs.profile == 'preview-internal') && inputs.reuse_run_id != '' && inputs.verified_run_id == ''",
        ),
      );
    },
  );

  test('validation-only dispatch leaves all Play jobs skipped', () {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    String job(String name) => _jobLines(workflow, name).join('\n');

    expect(workflow, contains('      verify_reuse_only:'));
    expect(
      workflow,
      contains(
        "inputs.verify_reuse_only && format('verify-reuse-check-{0}', github.run_id) || 'mobile-play-version-code'",
      ),
    );
    expect(
      job('validate-verify-reuse'),
      contains("(inputs.verified_run_id != '' || inputs.verify_reuse_only)"),
    );
    for (final name in [
      'verify',
      'next-version-code',
      'build-aab',
      'play-upload',
      'recover-internal',
    ]) {
      expect(job(name), contains('!inputs.verify_reuse_only'), reason: name);
    }
  });

  test('alpha keeps its default track and opts into a named internal release', () {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    final optIn = RegExp(
      r'^      alpha_to_internal:\n        description: .*\n        type: boolean\n        default: false$',
      multiLine: true,
    );
    expect(optIn.hasMatch(workflow), isTrue, reason: 'internal upload requires explicit opt-in');
    final upload = _steps(workflow, 'play-upload').singleWhere(
      (step) => step.contains('Upload to selected test track'),
    );
    expect(upload, contains("if: inputs.profile == 'alpha'"));
    expect(
      upload,
      contains(r"track: ${{ inputs.alpha_to_internal && 'internal' || 'alpha' }}"),
    );
    expect(
      upload,
      contains("inputs.alpha_to_internal && ' prod-server' || ''"),
    );
    expect(upload, contains('whatsNewDirectory: whatsnew'));
    // build-aab does not pick a track; its only alpha_to_internal reference is the allow-list gate.
    final build = _jobLines(workflow, 'build-aab').join('\n');
    expect(build, isNot(contains('track:')));
    expect(RegExp('alpha_to_internal').allMatches(build), hasLength(1));
    expect(build, contains("if: inputs.profile == 'alpha' && inputs.alpha_to_internal"));
  });

  test('alpha-to-internal rejects preview and staging before build or artifact recovery', () {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    String? condition(String job) => _condition(_job(workflow, job));
    const invalid = "inputs.alpha_to_internal && inputs.profile != 'alpha'";

    expect(condition('reject-invalid-profile'), startsWith('($invalid) ||'));
    final reject = _steps(workflow, 'reject-invalid-profile').single;
    expect(reject, contains('exit 1'));
    expect(reject, isNot(contains('continue-on-error')));
    expect(reject, isNot(contains('if:')));
    expect(
      condition('verify'),
      "inputs.reuse_run_id == '' && inputs.verified_run_id == '' && !inputs.verify_reuse_only && !($invalid) && !inputs.unverified_test_build",
    );
    expect(
      condition('validate-verify-reuse'),
      "(inputs.verified_run_id != '' || inputs.verify_reuse_only) && !($invalid) && !inputs.unverified_test_build",
    );
    expect(
      condition('recover-internal'),
      "(inputs.profile == 'staging-internal' || inputs.profile == 'preview-internal') && inputs.reuse_run_id != '' && inputs.verified_run_id == '' && !inputs.verify_reuse_only && !inputs.alpha_to_internal && !inputs.unverified_test_build",
    );
  });

  test('unverified test builds are confined to alpha with both checks skipped', () async {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    expect(
      RegExp(
        r'^      unverified_test_build:\n        description: .*\n        type: boolean\n        default: false$',
        multiLine: true,
      ).hasMatch(workflow),
      true,
    );
    final reject = _steps(workflow, 'reject-invalid-profile').single;
    expect(reject, contains('unverified_test_build requires profile=alpha'));
    expect(reject, contains('exit 1'));
    final upload = _steps(workflow, 'play-upload').singleWhere(
      (step) => step.contains('Upload to selected test track'),
    );
    final name = RegExp(
      r'        releaseName: >-\n((?: {10}[^\n]+\n)+)',
    ).firstMatch(upload)!.group(1)!.trim()
        .replaceFirst(r'${{', '')
        .replaceFirst('}}', '');
    final conditions = {
      for (final job in [
        'reject-invalid-profile', 'verify', 'validate-verify-reuse',
        'next-version-code', 'build-aab', 'play-upload', 'cleanup-artifacts',
        'recover-internal',
      ]) job: _condition(_job(workflow, job))!,
      'releaseName': name,
    };
    // These conditions use the JavaScript-compatible subset of Actions
    // expressions. Supply the explicit status function and mocked job results.
    final matrix = await Process.run('node', [
      '-e',
      r'''
const assert = require('node:assert/strict');
const expressions = JSON.parse(process.argv[1]);
const defaults = {
  profile: 'alpha', alpha_to_internal: false, unverified_test_build: false,
  reuse_run_id: '', verified_run_id: '', verify_reuse_only: false,
};
const format = (value, ...args) => value.replace(/\{(\d+)\}/g, (_, i) => args[i]);
function value(name, inputs, verify, reuse, aab, cancelled = false) {
  const needs = {
    verify: {result: verify},
    'validate-verify-reuse': {result: reuse},
    'next-version-code': {result: 'success'},
    'build-aab': {result: aab, outputs: {build_name: '2.7.6', version_code: 230}},
    'play-upload': {result: aab},
  };
  const expression = expressions[name].replace(/needs\.([a-z-]+)\./g, "needs['$1'].");
  return new Function('inputs', 'needs', 'cancelled', 'format', 'return (' + expression + ')')(
    {...defaults, ...inputs}, needs, () => cancelled, format);
}
for (const job of ['next-version-code', 'build-aab']) {
  assert.equal(value(job, {}, 'success', 'skipped'), true);
  assert.equal(value(job, {verified_run_id: '123'}, 'skipped', 'success'), true);
  assert.equal(value(job, {}, 'skipped', 'skipped'), false);
  assert.equal(value(job, {}, 'failure', 'skipped'), false);
  assert.equal(value(job, {}, 'skipped', 'failure'), false);
}
for (const alpha_to_internal of [false, true]) {
  const optIn = {unverified_test_build: true, alpha_to_internal};
  for (const job of ['reject-invalid-profile', 'verify', 'validate-verify-reuse', 'recover-internal'])
    assert.equal(value(job, optIn, 'skipped', 'skipped'), false);
  for (const job of ['next-version-code', 'build-aab', 'play-upload', 'cleanup-artifacts']) {
    assert.equal(value(job, optIn, 'skipped', 'skipped', 'success'), true);
    assert.equal(value(job, optIn, 'skipped', 'skipped', 'success', true), false);
  }
  assert.equal(value('releaseName', optIn), '2.7.6 (230)' + (alpha_to_internal ? ' prod-server' : '') + ' unverified');
}
assert.equal(value('releaseName', {}), '');
assert.equal(value('releaseName', {alpha_to_internal: true}), '2.7.6 (230) prod-server');
for (const badInput of [
  {profile: 'preview-internal'}, {profile: 'staging-internal'},
  {reuse_run_id: '123'}, {verified_run_id: '123'}, {verify_reuse_only: true},
]) {
  const inputs = {...badInput, unverified_test_build: true};
  assert.equal(value('reject-invalid-profile', inputs, 'skipped', 'skipped'), true);
  for (const job of ['verify', 'validate-verify-reuse', 'next-version-code', 'build-aab', 'recover-internal'])
    assert.equal(value(job, inputs, 'skipped', 'skipped'), false);
}
''',
      jsonEncode(conditions),
    ]);
    expect(matrix.exitCode, 0, reason: '${matrix.stderr}');

    final production = File('.github/workflows/production.yml').readAsStringSync();
    expect(production, isNot(contains('unverified_test_build')));
    expect(
      _condition(_job(production, 'build-aab')),
      contains("(needs.verify.result == 'success' || needs.validate-verify-reuse.result == 'success')"),
    );
  });

  for (final (job, dependency, condition) in [
    (
      'play-upload',
      'build-aab',
      r"!cancelled() && !inputs.verify_reuse_only && needs.build-aab.result == 'success'",
    ),
    (
      'cleanup-artifacts',
      'play-upload',
      r"!cancelled() && needs.play-upload.result == 'success'",
    ),
  ]) {
    test('$job requires a successful direct dependency and no cancellation', () {
      final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
      final jobYaml = _job(workflow, job);

      expect(_needs(jobYaml), [dependency]);
      expect(_condition(jobYaml), condition);
    });
  }

  test(
    'verify run reuse checks the GitHub response and all 13 results offline',
    () async {
      final result = await Process.run('python3', [
        '-B',
        'test/tool/test_verify_run_reuse.py',
        '-v',
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    },
  );

  test('production only starts Play jobs after the selected verification succeeds', () {
    final workflow = File('.github/workflows/production.yml').readAsStringSync();
    List<String> job(String name) => _jobLines(workflow, name);
    const main = "github.ref == 'refs/heads/main'";
    const ready = "needs.prepare.result == 'success'";
    const approved =
        "(needs.verify.result == 'success' || needs.validate-verify-reuse.result == 'success')";
    const build = "needs.build-aab.result == 'success'";
    const uploaded = "needs.play-production.result == 'success'";

    expect(workflow, contains("      verified_run_id:"));
    expect(job('verify'), contains('    needs: prepare'));
    expect(job('verify'), contains('    uses: ./.github/workflows/verify.yml'));
    expect(job('verify'), contains('      staging_contracts: false'));
    expect(
      _condition(_job(workflow, 'verify')),
      "!cancelled() && $main && $ready && inputs.verified_run_id == ''",
    );
    final validator = job('validate-verify-reuse');
    expect(validator, contains('    needs: prepare'));
    expect(validator, contains('      actions: read'));
    expect(validator, contains('          BUILD_PROFILE: production'));
    expect(validator, contains(r'          ref: ${{ github.sha }}'));
    expect(validator, contains('          fetch-depth: 0'));
    expect(validator, contains(r'          VERIFIED_RUN_ID: ${{ inputs.verified_run_id }}'));
    expect(validator.join('\n'), contains('run: python3 tool/verify_run_reuse.py'));
    expect(validator.join('\n'), isNot(contains('continue-on-error')));
    expect(
      _condition(_job(workflow, 'validate-verify-reuse')),
      "!cancelled() && $main && $ready && inputs.verified_run_id != ''",
    );

    expect(job('next-version-code'), contains('    needs: [verify, validate-verify-reuse]'));
    expect(_condition(_job(workflow, 'next-version-code')), '!cancelled() && $main && $approved');
    expect(job('check-integrity-allowlist'), contains('    needs: next-version-code'));
    expect(
      _condition(_job(workflow, 'check-integrity-allowlist')),
      "!cancelled() && $main && needs.next-version-code.result == 'success'",
    );
    expect(
      job('build-aab'),
      contains('    needs: [verify, validate-verify-reuse, next-version-code, check-integrity-allowlist]'),
    );
    expect(
      _condition(_job(workflow, 'build-aab')),
      "!cancelled() && $main && needs.next-version-code.result == 'success' && needs.check-integrity-allowlist.result == 'success' && $approved",
    );
    expect(job('play-production'), contains('    needs: build-aab'));
    expect(_condition(_job(workflow, 'play-production')), '!cancelled() && $main && $build');
    expect(job('finalize'), contains('    needs: [prepare, build-aab, play-production]'));
    expect(_condition(_job(workflow, 'finalize')), '!cancelled() && $main && $ready && $build && $uploaded');
    expect(job('cleanup-artifacts'), contains('    needs: play-production'));
    expect(_condition(_job(workflow, 'cleanup-artifacts')), '!cancelled() && $main && $uploaded');
  });

  test('production sends for review by default and forwards an explicit hold', () {
    final workflow = loadYaml(
      File('.github/workflows/production.yml').readAsStringSync(),
    ) as YamlMap;
    final input = workflow['on']['workflow_dispatch']['inputs']['send_for_review'];
    expect(input, isA<YamlMap>());
    expect(input['type'], 'boolean');
    expect(input['default'], isTrue);

    final steps =
        (workflow['jobs']['play-production']['steps'] as YamlList)
            .cast<YamlMap>();
    final upload = steps.singleWhere(
      (step) => '${step['uses']}'.startsWith('r0adkll/upload-google-play@'),
    );
    expect(
      upload['with']['changesNotSentForReview'],
      r'${{ !inputs.send_for_review }}',
      reason: 'false must send true to the Play action and the default sends false',
    );
  });

  // Root rule behind the 2.7.6 skipped uploads: a job `if:` without a status function gets an implicit
  // success(), which is false when a transitive ancestor was skipped. Both release workflows can skip verify.
  for (final file in ['build-apk.yml', 'production.yml']) {
    test('$file uses an explicit status function below conditionally skipped jobs', () {
      final workflow = File('.github/workflows/$file').readAsStringSync();
      expect(_statusFunctionViolations(workflow), isEmpty);
    });
  }

  test('single, inline and multi-line needs read the same dependency graph', () {
    const single = '''
jobs:
  base:
    runs-on: ubuntu-latest
  mid:
    runs-on: ubuntu-latest
    needs: base
''';
    const inline = '''
jobs:
  base:
    runs-on: ubuntu-latest
  mid:
    runs-on: ubuntu-latest
    needs: [base]
''';
    const multiline = '''
jobs:
  base:
    runs-on: ubuntu-latest
  mid:
    runs-on: ubuntu-latest
    needs:
      - base
''';
    const expected = <String, List<String>>{
      'base': <String>[],
      'mid': <String>['base'],
    };
    expect(_dependencyGraph(single), expected);
    expect(_dependencyGraph(inline), expected);
    expect(_dependencyGraph(multiline), expected);

    const twoDeps = '''
jobs:
  base:
    runs-on: ubuntu-latest
  mid:
    runs-on: ubuntu-latest
    needs: base
  leaf:
    runs-on: ubuntu-latest
    needs:
      - base
      - mid
''';
    expect(_dependencyGraph(twoDeps)['leaf'], ['base', 'mid']);
  });

  test('multi-line needs chains a conditional ancestor into the status-function rule', () {
    const workflow = r'''
jobs:
  base:
    runs-on: ubuntu-latest
    if: github.ref == 'refs/heads/main'
  mid:
    runs-on: ubuntu-latest
    needs: base
    if: ${{ !cancelled() && needs.base.result == 'success' }}
  leaf:
    runs-on: ubuntu-latest
    needs:
      - base
      - mid
    if: needs.mid.result == 'success'
''';
    // leaf depends on `base` directly and on `mid` transitively; both are conditional,
    // and its `if:` has no status function, so skipping base would silently skip leaf.
    expect(_statusFunctionViolations(workflow), ['leaf']);

    final fixed = workflow.replaceFirst(
      "if: needs.mid.result == 'success'",
      r"if: ${{ always() && needs.mid.result == 'success' }}",
    );
    expect(fixed, isNot(workflow));
    expect(_statusFunctionViolations(fixed), isEmpty);
  });
}
