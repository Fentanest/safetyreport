// 이슈 160: `.github/workflows/play-track.yml` is the manual track status/move helper.
// inspect must work without version_code, the web Console boundary must stay documented, and the
// helper's offline Python tests must run in CI.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// Reuse the parser pinned in the Flutter test tools' dependency graph.
// ignore: depend_on_referenced_packages
import 'package:yaml/yaml.dart';

Map<String, Object?> _inputs(YamlMap workflow) =>
    (workflow['on']['workflow_dispatch']['inputs'] as YamlMap)
        .cast<String, Object?>();

List<YamlMap> _steps(YamlMap workflow, String job) =>
    ((workflow['jobs'] as YamlMap)[job]['steps'] as YamlList).cast<YamlMap>();

YamlMap _step(YamlMap workflow, String job, String name) => _steps(workflow, job)
    .singleWhere((step) => step['name'] == name);

void main() {
  final workflow =
      loadYaml(File('.github/workflows/play-track.yml').readAsStringSync())
          as YamlMap;

  test('inputs: inspect needs no version_code and the unsafe production switch is explicit', () {
    final inputs = _inputs(workflow);
    final versionCode = inputs['version_code'] as YamlMap;
    expect(versionCode['required'], isFalse);
    expect(versionCode['default'], '');
    expect('${versionCode['description']}', contains('inspect/clear'));

    final mode = inputs['mode'] as YamlMap;
    expect(mode['type'], 'choice');
    expect((mode['options'] as YamlList).toList(), ['inspect', 'validate', 'commit', 'clear']);
    expect(mode['default'], 'inspect');
    expect(mode['required'], isTrue);

    final toTrack = inputs['to_track'] as YamlMap;
    expect(toTrack['type'], 'choice');
    expect((toTrack['options'] as YamlList).toList(), ['internal', 'alpha', 'production']);
    expect(toTrack['default'], 'alpha');

    final automatic = inputs['automatic_commit'] as YamlMap;
    expect(automatic['type'], 'boolean');
    expect(automatic['default'], isTrue);

    final confirm = inputs['confirm_production'] as YamlMap;
    expect(confirm['type'], 'boolean');
    expect(confirm['default'], isFalse);

    final clearInternal = inputs['clear_internal'] as YamlMap;
    expect(clearInternal['type'], 'boolean');
    expect(clearInternal['default'], isFalse);
  });

  test('the job stays main-only and uses the release workflow Play secret', () {
    final job = (workflow['jobs'] as YamlMap)['move'] as YamlMap;
    expect('${job['if']}', "github.ref == 'refs/heads/main'");
    expect(job['environment'], 'play');
    final run = '${_step(workflow, 'move', 'Inspect or move the release')['env']}';
    expect(run, contains('PLAY_SERVICE_ACCOUNT_JSON'));
    expect(
      '${_step(workflow, 'move', 'Inspect or move the release')}',
      contains('tool/play_track_helper.py'),
    );
    expect(
      '${_step(workflow, 'move', 'Inspect or move the release')}',
      contains(r'--summary-file "$GITHUB_STEP_SUMMARY"'),
    );
  });

  test('inspect and clear skip the What\'s-new generation', () {
    for (final name in [
      'Generate Play "what\'s new" (ko-KR) from release notes',
    ]) {
      expect(
        _step(workflow, 'move', name)['if'],
        "inputs.mode == 'validate' || inputs.mode == 'commit'",
      );
    }
    final node = _steps(workflow, 'move')
        .singleWhere((step) => '${step['uses']}'.startsWith('actions/setup-node@'));
    expect(node['if'], "inputs.mode == 'validate' || inputs.mode == 'commit'");
  });

  test('it uploads no artifacts (summary only, zero artifact quota)', () {
    final text = File('.github/workflows/play-track.yml').readAsStringSync();
    expect(text, isNot(contains('actions/upload-artifact')));
  });

  test('the API vs web Play Console boundary is documented', () {
    final boundary = File('tool/play_track_boundary.md').readAsStringSync();
    for (final phrase in [
      '웹 Play Console',
      '게시 관리',
      '변경사항 게시',
      '심사',
      'production',
    ]) {
      expect(boundary, contains(phrase), reason: phrase);
    }
  });

  test('the helper offline tests pass', () async {
    final result = await Process.run(
      'python3',
      ['-B', 'test/tool/test_play_track_helper.py', '-v'],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });
}
