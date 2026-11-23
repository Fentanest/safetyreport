import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/perf_test_files.dart';

void main() {
  late Directory temp;
  late Directory tests;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('perf-suites-');
    tests = Directory('${temp.path}/test')..createSync();
  });
  tearDown(() => temp.deleteSync(recursive: true));

  File source(String name, String contents) => File('${tests.path}/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);

  test(
    'selects suites from tag declarations and requires that same set in the report',
    () async {
      final library = source('annotation_test.dart', '''
@test_api.Tags(
  <String>['perf'],
)
library;
''');
      final individual = source('group/individual_test.dart', '''
void main() {
  testWidgets('runtime check', (tester) async {},
    tags: const ['other', 'per' 'f'],
  );
  test('regular case in the same suite', () {});
}
''');
      final group = source('group_test.dart', '''
void main() => group('performance', () {}, tags: 'perf');
''');
      final regular = source('regular_test.dart', '''
// @Tags(['perf'])
const example = "test('name', () {}, tags: ['perf']);";
void main() => test('ordinary', () {}, tags: ['not-perf']);
''');
      source('manual_integration.dart', "@Tags(['perf']) library;");
      final declared = [library.path, individual.path, group.path];
      final selected = discoverPerfTests(tests);
      expect(selected, unorderedEquals(declared));

      final manifest = File('${temp.path}/expected-suites')
        ..writeAsStringSync('${selected.join('\x00')}\x00');
      final report = File('${temp.path}/result.json');
      Future<ProcessResult> check(List<String> loaded) {
        report.writeAsStringSync(
          [
            for (final path in loaded)
              jsonEncode({
                'type': 'suite',
                'suite': {'path': path},
              }),
            jsonEncode({'type': 'done', 'success': true}),
          ].join('\n'),
        );
        return Process.run('python3', [
          'tool/check_flutter_test_result.py',
          report.path,
          '--suite-list',
          manifest.path,
        ]);
      }

      final exact = await check(declared);
      expect(exact.exitCode, 0, reason: '${exact.stdout}${exact.stderr}');
      final wrong = await check([library.path, individual.path, regular.path]);
      expect(wrong.exitCode, isNot(0));
      expect(
        wrong.stderr,
        contains('selected suite never loaded: ${group.path}'),
      );
      expect(
        wrong.stderr,
        contains('unselected suite loaded: ${regular.path}'),
      );
    },
  );

  test('fails discovery for a computed tag it cannot classify', () {
    source('computed_test.dart', '''
const perfTags = ['perf'];
void main() => test('timed', () {}, tags: perfTags);
''');
    expect(
      () => discoverPerfTests(tests),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('computed_test.dart'),
        ),
      ),
    );
  });

  test('expects suite events only after suite-level tag exclusions', () {
    final perf = source('perf_test.dart', "@Tags(['perf']) library;");
    final external = source(
      'external_test.dart',
      "@Tags(['v3-external']) library;",
    );
    final mixed = source('mixed_test.dart', '''
void main() {
  test('timed', () {}, tags: 'perf');
  test('ordinary', () {});
}
''');
    final ordinary = source('ordinary_test.dart', '''
// @Tags(['perf'])
library;
@Tags(['perf'])
void helper() {}
''');
    final paths = [perf.path, external.path, mixed.path, ordinary.path];
    expect(expectedLoadedSuites(paths, {'perf'}), [
      external.path,
      mixed.path,
      ordinary.path,
    ]);
    expect(expectedLoadedSuites(paths, {'perf', 'v3-external'}), [
      mixed.path,
      ordinary.path,
    ]);
  });
}
