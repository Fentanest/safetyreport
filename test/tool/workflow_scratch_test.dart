import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// Reuse the parser already pinned in the Flutter test tools' dependency graph.
// ignore: depend_on_referenced_packages
import 'package:yaml/yaml.dart';

void main() {
  test('every self-hosted mobile job brackets work with scratch cleanup', () {
    const runnerLabels = {
      'verify.yml/verify': '234-verify',
      'build-apk.yml/build-aab': '234',
      'build-dev-apk.yml/build-dev-apk': '234',
      'production.yml/build-aab': '234',
      'production.yml/check-integrity-allowlist': '234',
    };
    final checked = <String>{};
    for (final file in Directory(
      '.github/workflows',
    ).listSync().whereType<File>()) {
      if (!RegExp(r'\.ya?ml$').hasMatch(file.path)) continue;
      final workflow = loadYaml(file.readAsStringSync()) as YamlMap;
      final jobs = workflow['jobs'] as YamlMap;
      for (final entry in jobs.entries) {
        final job = entry.value as YamlMap;
        final runsOn = '${job['runs-on']}';
        if (!RegExp(r'self-hosted|\b23[45]\b').hasMatch(runsOn)) continue;
        final where = '${file.uri.pathSegments.last}/${entry.key}';
        checked.add(where);
        expect(
          job['runs-on'],
          ['self-hosted', 'Linux', 'X64', runnerLabels[where]],
          reason: where,
        );
        final steps = (job['steps'] as YamlList).cast<YamlMap>();
        final checkout = steps.indexWhere(
          (step) => '${step['uses']}'.startsWith('actions/checkout@'),
        );
        expect(checkout, isNonNegative, reason: where);
        final prepare = steps[checkout + 1];
        expect(prepare['id'], 'mobile-scratch', reason: where);
        expect(prepare['if'], isNull, reason: where);
        expect(
          prepare['run'],
          'python3 tool/ci_runner/workflow_scratch.py prepare',
          reason: where,
        );
        final finish = steps.last;
        expect(finish['if'], r'${{ always() }}', reason: where);
        expect(finish['continue-on-error'], isTrue, reason: where);
        expect(
          finish['env']['SCRATCH_DIRECTORY'],
          r'${{ steps.mobile-scratch.outputs.directory }}',
          reason: where,
        );
        expect(
          finish['run'],
          r'exec python3 tool/ci_runner/workflow_scratch.py finish "$SCRATCH_DIRECTORY"',
          reason: where,
        );
      }
    }

    expect(checked, unorderedEquals(runnerLabels.keys));
  });
}
