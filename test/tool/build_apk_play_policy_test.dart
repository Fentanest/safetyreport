// 이슈 71/86: `.github/workflows/build-apk.yml` 의 internal 자동 커밋 기본값과 alpha 후보 버전 이름.
// - automatic_internal_commit 기본 true = commit query 생략(정상 Console 자동 검토 모드).
// - version_name 은 alpha 후보 빌드에만 쓸 수 있고, alpha_to_internal 도 같은 build_name 을 쓴다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// Reuse the parser pinned in the Flutter test tools' dependency graph.
// ignore: depend_on_referenced_packages
import 'package:yaml/yaml.dart';

List<YamlMap> _steps(YamlMap workflow, String job) =>
    ((workflow['jobs'] as YamlMap)[job]['steps'] as YamlList).cast<YamlMap>();

YamlMap _step(YamlMap workflow, String job, String name) => _steps(workflow, job)
    .singleWhere((step) => step['name'] == name);

void main() {
  final text = File('.github/workflows/build-apk.yml').readAsStringSync();
  final workflow = loadYaml(text) as YamlMap;
  final inputs =
      (workflow['on']['workflow_dispatch']['inputs'] as YamlMap).cast<String, Object?>();

  test('automatic_internal_commit defaults to the normal (no review query) mode', () {
    final input = inputs['automatic_internal_commit'] as YamlMap;
    expect(input['type'], 'boolean');
    expect(input['default'], isTrue);
    expect('${input['description']}', contains('기본 true'));
    expect('${input['description']}', contains('검토 query 생략'));
  });

  test('version_name is an optional alpha candidate name, refused for internal profiles', () {
    final input = inputs['version_name'] as YamlMap;
    expect(input['type'], 'string');
    expect(input['required'], isFalse);
    expect(input['default'], '');
    expect('${input['description']}', contains('alpha'));
    expect('${input['description']}', contains('staging-internal/preview-internal'));

    final compute = _step(
      workflow,
      'build-aab',
      'Compute version (build name from VERSION, versionCode = Play max + 1)',
    );
    final run = '${compute['run']}';
    expect('${compute['env']}', contains(r'CANDIDATE_VERSION_NAME: ${{ inputs.version_name }}'));
    expect(run, contains('tool/resolve_build_version_name.py --profile alpha'));
    expect(run, contains(r'--candidate-version-name "$CANDIDATE_VERSION_NAME"'));
    expect(run, contains('version_name 은 alpha 후보 빌드에만 지정할 수 있습니다'));
    // The exact staging strings other tests pin must survive.
    expect(run, contains('BUILD_NAME=\$(python3 tool/staging_internal_policy.py --version-name)'));
    expect(run, contains('--profile preview-internal --version-name'));
  });

  test('the automatic/manual internal commit switch reaches the upload and recovery steps', () {
    for (final (job, name) in [
      ('play-upload', 'Commit verified staging AAB to internal with guarded tracks'),
      ('play-upload', 'Commit verified preview AAB to internal with guarded tracks'),
      ('recover-internal', 'Commit original signed AAB to internal without review submission'),
    ]) {
      final step = _step(workflow, job, name);
      expect('${step['env']}', contains(r'AUTOMATIC_INTERNAL_COMMIT: ${{ inputs.automatic_internal_commit }}'));
      final run = '${step['run']}';
      expect(run, contains('REVIEW_ARGS+=(--automatic-internal)'));
      expect(run, contains('tool/recover_staging_internal.py'));
    }
  });

  test('the alpha release name uses the resolved build name only when requested', () {
    final upload = _step(workflow, 'play-upload', 'Upload to selected test track');
    final expression = '${upload['with']['releaseName']}';
    expect(expression, contains(r"needs.build-aab.outputs.build_name"));
    expect(expression, contains(r"(inputs.version_name || '') != ''"));
  });

  test('the Whats-new fallback can carry the alpha candidate name', () {
    final step = _step(workflow, 'play-upload', 'Generate Play "what\'s new" (ko-KR)');
    expect('${step['env']}', contains(r'ANDROID_VERSION_NAME: ${{ needs.build-aab.outputs.build_name }}'));
    final run = '${step['run']}';
    expect(run, contains('node scripts/generate_whatsnew.mjs'));
    expect(run, contains('테스트 빌드'));
  });

  test('build-aab keeps a single alpha_to_internal reference (release gate test contract)', () {
    final lines = text.split('\n');
    final start = lines.indexWhere((line) => line == '  build-aab:');
    expect(start, isNonNegative);
    var end = lines.length;
    for (var i = start + 1; i < lines.length; i++) {
      if (RegExp(r'^  [A-Za-z0-9_-]+:\s*$').hasMatch(lines[i])) {
        end = i;
        break;
      }
    }
    final body = lines.sublist(start, end).join('\n');
    expect(RegExp('alpha_to_internal').allMatches(body), hasLength(1));
  });

  test('the resolver offline tests pass', () async {
    final result = await Process.run(
      'python3',
      ['-B', 'test/tool/test_resolve_build_version_name.py', '-v'],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });
}
