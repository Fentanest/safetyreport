// 이슈 155 release gate wiring: the Play upload versionCode must be present in the
// PLAY_INTEGRITY_VERSION_CODES list actually loaded on 206. The operator passes the list
// through a workflow_dispatch input; CI checks it before build/upload and fails on an empty
// or mismatched list. production.yml (production track) and build-apk.yml (alpha_to_internal,
// production server -> internal track) must keep the gate. The gate script itself is covered
// by tool/test_check_integrity_allowlist.py.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _script = 'tool/check_integrity_allowlist.py';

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
  return lines.sublist(start, end);
}

/// Step blocks of [job]: each block starts at `- ` and runs to the next step line.
List<String> _steps(String workflow, String job) {
  final body = _jobLines(workflow, job);
  final stepsAt = body.indexWhere((l) => l.trimLeft() == 'steps:');
  expect(stepsAt, isNonNegative, reason: 'job $job has no steps');
  final indent = RegExp(r'^(\s*)- ').firstMatch(body[stepsAt + 1])!.group(1)!;
  final steps = <String>[];
  for (final line in body.skip(stepsAt + 1)) {
    if (line.startsWith('$indent- ')) {
      steps.add(line);
    } else if (steps.isNotEmpty) {
      steps[steps.length - 1] = '${steps.last}\n$line';
    }
  }
  return steps;
}

String _inputBlock(String workflow, String input) {
  final lines = workflow.split('\n');
  final start = lines.indexWhere((l) => l.trim() == '$input:');
  expect(start, isNonNegative, reason: 'input $input not found');
  final indent = RegExp(r'^(\s*)').firstMatch(lines[start])!.group(1)!;
  final block = <String>[lines[start]];
  for (final line in lines.skip(start + 1)) {
    if (line.trim().isEmpty) continue;
    final current = RegExp(r'^(\s*)').firstMatch(line)!.group(1)!;
    if (current.length <= indent.length) break;
    block.add(line);
  }
  return block.join('\n');
}

void main() {
  test('production.yml requires the loaded list and gates build-aab on it', () {
    final workflow = File(
      '.github/workflows/production.yml',
    ).readAsStringSync();
    final input = _inputBlock(workflow, 'integrity_loaded_version_codes');
    expect(input, contains('required: true'));
    expect(input, contains('printenv PLAY_INTEGRITY_VERSION_CODES'));

    final gateJob = _jobLines(workflow, 'check-integrity-allowlist');
    expect(gateJob.join('\n'), contains('needs: next-version-code'));
    final gateSteps = _steps(workflow, 'check-integrity-allowlist');
    final gate = gateSteps.where((s) => s.contains(_script)).toList();
    expect(
      gate,
      hasLength(1),
      reason: 'the allow-list gate step must exist once',
    );
    expect(gate.single, contains('--version-code'));
    expect(gate.single, contains('--allowlist'));

    final build = _jobLines(workflow, 'build-aab').join('\n');
    expect(build, contains('check-integrity-allowlist'));
    expect(
      build,
      contains('needs.check-integrity-allowlist.result == \'success\''),
    );
  });

  test('build-apk.yml gates only the production-server internal promotion', () {
    final workflow = File('.github/workflows/build-apk.yml').readAsStringSync();
    expect(
      _inputBlock(workflow, 'integrity_loaded_version_codes'),
      contains('required: false'),
    );

    final steps = _steps(workflow, 'build-aab');
    final gate = steps.where((s) => s.contains(_script)).toList();
    expect(
      gate,
      hasLength(1),
      reason: 'the allow-list gate step must exist once',
    );
    expect(
      gate.single,
      contains("if: inputs.profile == 'alpha' && inputs.alpha_to_internal"),
    );
    expect(gate.single, contains('--version-code'));
    expect(gate.single, contains('--allowlist'));

    final gateIndex = steps.indexWhere((s) => s.contains(_script));
    final buildIndex = steps.indexWhere(
      (s) => s.contains('name: Build AAB with pinned Flutter CLI'),
    );
    expect(
      gateIndex,
      lessThan(buildIndex),
      reason: 'the gate runs before the AAB build',
    );
  });

  test('verify.yml runs the gate script tests', () {
    final workflow = File('.github/workflows/verify.yml').readAsStringSync();
    expect(
      workflow,
      contains('python3 -B tool/test_check_integrity_allowlist.py -v'),
    );
  });
}
