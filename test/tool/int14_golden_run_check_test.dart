// tool/check_int14_golden_run.py reads the INT14 golden run's JSON reporter output. flutter test exits 0 on
// markTestSkipped, so without this check a reduced soak or a missing v2 host would read as "all passed" in verify.
// These cases pin that skipped INT14 cases are reported as NOT_RUN, are not counted as pass, and that a skip outside
// the known list, a failure, or an unfinished run fails the check.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _expectedNotRun = [12, 24, 28, 41, 43, 44];

String _events({
  List<int> passed = const [15, 16],
  List<int> skipped = _expectedNotRun,
  List<int> failed = const [],
  bool finished = true,
  String Function(int case_)? skipReason,
}) {
  final out = <Map<String, Object?>>[];
  var id = 0;
  out.add({'type': 'testStart', 'test': {'id': ++id, 'name': 'loading x'}});
  out.add({'type': 'testDone', 'testID': id, 'result': 'success', 'skipped': false, 'hidden': true});
  for (final c in passed) {
    out.add({'type': 'testStart', 'test': {'id': ++id, 'name': 'case$c pass'}});
    out.add({'type': 'testDone', 'testID': id, 'result': 'success', 'skipped': false, 'hidden': false});
  }
  for (final c in skipped) {
    out.add({'type': 'testStart', 'test': {'id': ++id, 'name': 'case$c skipped'}});
    out.add({
      'type': 'print',
      'testID': id,
      'messageType': 'skip',
      'message': 'Skip: ${skipReason?.call(c) ?? 'NOT_IMPLEMENTED: x'}',
    });
    out.add({'type': 'testDone', 'testID': id, 'result': 'success', 'skipped': true, 'hidden': false});
  }
  for (final c in failed) {
    out.add({'type': 'testStart', 'test': {'id': ++id, 'name': 'case$c fail'}});
    out.add({'type': 'testDone', 'testID': id, 'result': 'failure', 'skipped': false, 'hidden': false});
  }
  if (finished) out.add({'type': 'done', 'success': failed.isEmpty});
  return out.map(jsonEncode).join('\n');
}

ProcessResult _check(String events) {
  final dir = Directory.systemTemp.createTempSync('int14-check-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final file = File('${dir.path}/int14.json')..writeAsStringSync(events);
  return Process.runSync('python3', ['tool/check_int14_golden_run.py', file.path]);
}

void main() {
  test('the known NOT_RUN cases pass the check but are printed as NOT_RUN, not counted as pass', () {
    final r = _check(_events());
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(r.stdout, contains('PASS 2, NOT_RUN 6'));
    for (final c in _expectedNotRun) {
      expect(r.stdout, contains('NOT_RUN case$c skipped'));
    }
  });

  test('a missing v2 host (every host case skipped) fails', () {
    final r = _check(_events(
      passed: const [17],
      skipped: const [12, 15, 16, 24, 28, 41, 43, 44],
      skipReason: (_) => 'NOT_RUN: SR_CONTROL_V2_HOST가 실제 Kotlin v2 launcher를 가리켜야 함',
    ));
    expect(r.exitCode, 1);
    expect(r.stderr, contains('unexpected skip (not a pass): case15'));
  });

  test('the reduced case12 counted as a pass (not skipped) fails', () {
    final r = _check(_events(passed: const [12, 15], skipped: const [24, 28, 41, 43, 44]));
    expect(r.exitCode, 1);
    expect(r.stderr, contains('case12 was expected NOT_RUN'));
  });

  test('a failed case or an unfinished run fails', () {
    expect(_check(_events(failed: const [21])).exitCode, 1);
    expect(_check(_events(finished: false)).exitCode, 1);
  });

  test('verify runs the INT14 golden runner reduced and checks its JSON result', () {
    final verify = File('tool/verify_refactoring.sh').readAsStringSync();
    const runner = 'test/native/android_campaign_host/dart_optlink_control_integration.dart';
    final run = verify.indexOf('--dart-define=INT14_SOAK_CYCLES=200');
    final file = verify.indexOf(runner, run);
    final check = verify.indexOf(r'python3 tool/check_int14_golden_run.py "$verify_root/int14.json"');
    expect(run, isNonNegative);
    expect(verify.indexOf(r'--file-reporter "json:$verify_root/int14.json"', run), greaterThan(run));
    expect(file, greaterThan(run));
    expect(check, greaterThan(file));
    expect(verify.indexOf('export SR_CONTROL_V2_HOST='), lessThan(run));
  });
}
