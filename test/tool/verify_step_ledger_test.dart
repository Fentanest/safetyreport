// tool/verify_steps.sh is the step ledger of tool/verify_refactoring.sh. Reproduced 2026-11-17: the flutter tool
// exits 0 when it gets SIGTERM while a test is still running ("Failing tests: ... (did not complete)", no final
// `done` in the JSON reporter file), so `set -e` let verify continue and its last exit code hid the failure.
// These cases run the real ledger in bash with fake steps: a fake `flutter` that, like the real one, exits 0 after
// SIGTERM; a step killed by a signal; verify itself getting SIGTERM. Each must end verify non-zero, record FAIL for
// that step, and print the later steps as NOT_RUN. Without the ledger (plain `"$flutter_cli" test` under set -e) the
// first case exits 0 — the last case below shows that.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late Directory _tmp;

// Fake flutter: writes the JSON reporter file it is given, then either finishes normally or behaves like the real
// tool on SIGTERM (partial JSON without `done`, exit 0).
const _fakeFlutter = r'''#!/usr/bin/env bash
json=""
for a in "$@"; do case $a in json:*) json=${a#json:};; esac; done
mode=${FAKE_FLUTTER_MODE:-pass}
[[ -n "$json" ]] && echo '{"type":"testStart","test":{"id":1,"name":"t"}}' > "$json"
if [[ $mode == sigterm-exit-0 ]]; then
  trap 'echo "Failing tests: t (did not complete)"; exit 0' TERM
  kill -TERM $$
  sleep 1
  exit 0
fi
[[ -n "$json" ]] && {
  echo '{"type":"testDone","testID":1,"result":"success","skipped":false,"hidden":false}' >> "$json"
  echo '{"type":"done","success":true}' >> "$json"
}
exit 0
''';

String _harness(String steps) => '''#!/usr/bin/env bash
set -euo pipefail
cd "${Directory.current.path}"
source tool/verify_steps.sh
flutter_cli="${_tmp.path}/flutter"
verify_steps_declare first middle last
cleanup() {
  local code=\$? final=0
  verify_steps_finish "\$code" || final=\$?
  exit "\$final"
}
trap cleanup EXIT
trap 'verify_steps_on_signal TERM 143' TERM
$steps
''';

Future<ProcessResult> _run(String steps, {Map<String, String> env = const {}, bool termSelf = false}) async {
  final script = File('${_tmp.path}/harness.sh')..writeAsStringSync(_harness(steps));
  if (!termSelf) {
    return Process.run('bash', [script.path], environment: env);
  }
  final process = await Process.start('bash', [script.path], environment: env);
  final out = StringBuffer();
  final err = StringBuffer();
  final o = process.stdout.transform(const SystemEncoding().decoder).listen(out.write);
  final e = process.stderr.transform(const SystemEncoding().decoder).listen(err.write);
  await Future<void>.delayed(const Duration(milliseconds: 800));
  process.kill(ProcessSignal.sigterm);
  final code = await process.exitCode;
  await o.cancel();
  await e.cancel();
  return ProcessResult(process.pid, code, out.toString(), err.toString());
}

String _row(String out, String step) =>
    out.split('\n').firstWhere((l) => l.startsWith('$step '), orElse: () => '');

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('verify-ledger-');
    final flutter = File('${_tmp.path}/flutter')..writeAsStringSync(_fakeFlutter);
    Process.runSync('chmod', ['+x', flutter.path]);
  });
  tearDown(() => _tmp.deleteSync(recursive: true));

  test('a flutter run cut off by SIGTERM that exits 0 fails verify; later steps are NOT_RUN', () async {
    final r = await _run(
      'run_step first true\n'
      'run_step middle flutter_test_checked "${_tmp.path}/r.json" --no-pub\n'
      'run_step last true',
      env: {'FAKE_FLUTTER_MODE': 'sigterm-exit-0'},
    );
    expect(r.exitCode, isNot(0), reason: '${r.stdout}${r.stderr}');
    expect(_row(r.stdout as String, 'first'), contains('PASS'));
    expect(_row(r.stdout as String, 'middle'), contains('FAIL'));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
    expect(r.stdout, contains('== verify: FAIL'));
    expect(r.stderr, contains('no final "done" event'));
  });

  test('a step killed by a signal fails verify with the signal in the table', () async {
    final r = await _run(
      'run_step first true\n'
      r"run_step middle bash -c 'kill -TERM $$'"
      '\nrun_step last true',
    );
    expect(r.exitCode, 143);
    expect(_row(r.stdout as String, 'middle'), allOf(contains('FAIL'), contains('143 (signal 15 TERM)')));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
  });

  test('a failing command inside a multi-command step stops that step (set -e stays on inside run_step)', () async {
    final r = await _run(
      'two() { false; echo "after false"; }\n'
      'run_step first two\n'
      'run_step middle true\n'
      'run_step last true',
    );
    expect(r.exitCode, 1);
    expect(r.stdout, isNot(contains('after false')));
    expect(_row(r.stdout as String, 'first'), contains('FAIL'));
    expect(_row(r.stdout as String, 'middle'), contains('NOT_RUN'));
  });

  test('SIGTERM to verify itself marks the running step FAIL and exits non-zero', () async {
    final r = await _run(
      'run_step first true\n'
      'run_step middle sleep 3\n'
      'run_step last true',
      termSelf: true,
    );
    expect(r.exitCode, 143, reason: '${r.stdout}${r.stderr}');
    expect(_row(r.stdout as String, 'middle'), allOf(contains('FAIL'), contains('verify received TERM')));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
  });

  test('all steps passing with a finished JSON result is the only PASS', () async {
    final r = await _run(
      'run_step first true\n'
      'run_step middle flutter_test_checked "${_tmp.path}/r.json" --no-pub\n'
      'run_step last true',
    );
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(r.stdout, contains('== verify: PASS (all 3 steps ran and passed)'));
  });

  test('without the ledger the same SIGTERM run reads as a pass (why the ledger exists)', () async {
    final script = File('${_tmp.path}/plain.sh')
      ..writeAsStringSync('set -euo pipefail\n"${_tmp.path}/flutter" test --no-pub --file-reporter json:${_tmp.path}/p.json\necho next-step-ran\n');
    final r = await Process.run('bash', [script.path], environment: {'FAKE_FLUTTER_MODE': 'sigterm-exit-0'});
    expect(r.exitCode, 0);
    expect(r.stdout, contains('next-step-ran'));
  });

  test('verify runs every declared step through the ledger, in order, and judges every flutter test by JSON', () {
    final verify = File('tool/verify_refactoring.sh').readAsStringSync();
    expect(verify, contains('source tool/verify_steps.sh'));
    expect(verify, contains("trap 'verify_steps_on_signal TERM 143' TERM"));
    expect(verify, contains('verify_steps_finish "\$code" || final=\$?'));
    // The declaration may continue over lines ending in a backslash.
    final declLines = <String>[];
    for (final line in verify.split('\n').skipWhile((l) => !l.startsWith('verify_steps_declare '))) {
      declLines.add(line);
      if (!line.trimRight().endsWith(r'\')) break;
    }
    final declared = declLines
        .join(' ')
        .replaceFirst('verify_steps_declare ', '')
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty && s != r'\')
        .toList();
    final run = RegExp(r'^run_step (\S+)', multiLine: true).allMatches(verify).map((m) => m.group(1)).toList();
    expect(run, declared);
    // A bare flutter test call is allowed only where its JSON result is checked right after it (INT14).
    final bare = RegExp(r'^\s*"\$flutter_cli" test ', multiLine: true).allMatches(verify).toList();
    expect(bare, hasLength(1));
    final afterInt14 = verify.substring(bare.single.start);
    expect(afterInt14.indexOf('python3 tool/check_int14_golden_run.py'), lessThan(afterInt14.indexOf('run_step int14-golden')));
    expect(afterInt14, contains('|| int14_exit=\$?'));
  });
}
