// D255 release gate wiring: tool/release_gate_first_bind.py (CREATION-SCOPE §4, the first native bind goes through
// creation activation only) must run in CI and stop it on exit 1 — in production.yml's build-aab job after the
// checkout and before the AAB build, and in verify.yml (every PR and the release's verify job) before the build/test
// step. The step must be unconditional and must not tolerate failure.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _gate = 'python3 tool/release_gate_first_bind.py';

/// The step blocks of [job] in [workflow], in order: each block is the text from one `- ` step line to the next.
List<String> _steps(String workflow, String job) {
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
      (s) => s.contains('bash tool/verify_refactoring.sh'),
      'verify_refactoring',
    );
  });

  test('the gate passes on this tree (first bind only through creation activation)', () async {
    final result = await Process.run('python3', ['tool/release_gate_first_bind.py']);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });
}
