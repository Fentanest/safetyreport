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
if [[ $mode == stall-* ]]; then
  # A suite with one started test, then a quiet tester process (a renamed sleep) for FAKE_STALL seconds.
  echo '{"type":"suite","suite":{"id":7,"path":"test/fake/stuck_test.dart"}}' >> "$json"
  echo '{"type":"testStart","test":{"id":2,"name":"stuck case","suiteID":7}}' >> "$json"
  "$(dirname "$0")/flutter_tester" "${FAKE_STALL:-5}" &
  wait $!
  if [[ $mode == stall-then-fail ]]; then exit 3; fi
  echo '{"type":"testDone","testID":2,"result":"success","skipped":false,"hidden":false}' >> "$json"
fi
if [[ $mode == write-continuously ]]; then
  # A step that keeps writing: the JSON file grows for much longer than the stall limit, at an interval far
  # shorter than the limit, then the run finishes normally. It is not stalled however loaded the machine is.
  for ((i=0; i<${FAKE_WRITE_COUNT:-32}; i++)); do
    echo "{\"type\":\"testStart\",\"test\":{\"id\":$((100+i)),\"name\":\"write $i\"}}" >> "$json"
    echo "{\"type\":\"testDone\",\"testID\":$((100+i)),\"result\":\"success\",\"skipped\":false,\"hidden\":false}" >> "$json"
    sleep "${FAKE_WRITE_INTERVAL:-0.25}"
  done
fi
if [[ $mode == sigterm-exit-0 ]]; then
  trap 'echo "Failing tests: t (did not complete)"; exit 0' TERM
  kill -TERM $$
  sleep 1
  exit 0
fi
if [[ $mode == done-false* ]]; then
  # Every test passes but the run's final `done` says the run failed (issue 168's verdict).
  echo '{"type":"testDone","testID":1,"result":"success","skipped":false,"hidden":false}' >> "$json"
  echo '{"type":"done","success":false}' >> "$json"
  [[ $mode == done-false-exit-7 ]] && exit 7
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
  final childEnv = {'VERIFY_REUSE_PROOF': '', ...env};
  if (!termSelf) {
    return Process.run('bash', [script.path], environment: childEnv);
  }
  final process = await Process.start('bash', [script.path], environment: childEnv);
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

// One run prints one step table. A watcher copy that kept verify's traps printed a second, false one when it
// was stopped (the step result was unchanged, but the log then showed a FAIL row and exit 143).
int _tables(Object? out) => '== verify step results'.allMatches(out as String).length;

String _row(String out, String step) =>
    out.split('\n').firstWhere((l) => l.startsWith('$step '), orElse: () => '');

void main() {
  setUp(() {
    _tmp = Directory.systemTemp.createTempSync('verify-ledger-');
    final flutter = File('${_tmp.path}/flutter')..writeAsStringSync(_fakeFlutter);
    Process.runSync('chmod', ['+x', flutter.path]);
    // A quiet process named flutter_tester (a script's process name is its file name; /bin/sleep can be a
    // coreutils multi-call binary that refuses to run under another name).
    final tester = File('${_tmp.path}/flutter_tester')..writeAsStringSync('#!/bin/bash\nsleep "\$1"\n');
    Process.runSync('chmod', ['+x', tester.path]);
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

  test('a step whose command is piped through tee keeps its own failure (pipefail)', () async {
    final r = await _run(
      'teed() { (exit 4) | tee "${_tmp.path}/teed.log"; }\n'
      'run_step first true\n'
      'run_step middle teed\n'
      'run_step last true',
    );
    expect(r.exitCode, 4, reason: '${r.stdout}${r.stderr}');
    expect(_row(r.stdout as String, 'middle'), allOf(contains('FAIL'), contains('4')));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
  });

  test('the table shows how long each step that ran took; NOT_RUN has no time', () async {
    final r = await _run(
      'run_step first sleep 1\n'
      'run_step middle false\n'
      'run_step last true',
    );
    expect(r.exitCode, 1);
    expect(_row(r.stdout as String, 'first'), matches(RegExp(r'^first\s+PASS\s+[12]s\s+0')));
    expect(_row(r.stdout as String, 'middle'), matches(RegExp(r'^middle\s+FAIL\s+\d+s\s+1')));
    expect(_row(r.stdout as String, 'last'), matches(RegExp(r'^last\s+NOT_RUN\s+-')));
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

  // Issue 168: a tester died with SIGBUS (-7) after every reported test passed, and nothing
  // was kept to tell a truncated mmap from an I/O or memory problem. On failure the step now
  // saves the JSON and host facts, and this must never change the step's own exit code.
  test('a failed flutter test saves evidence and keeps its own exit code', () async {
    final evidence = Directory('${_tmp.path}/evidence');
    final r = await _run(
      'run_step first true\n'
      'run_step middle flutter_test_checked "${_tmp.path}/r.json" --no-pub\n'
      'run_step last true',
      env: {
        'FAKE_FLUTTER_MODE': 'done-false-exit-7',
        'VERIFY_EVIDENCE_DIR': evidence.path,
      },
    );
    expect(r.exitCode, 7, reason: '${r.stdout}${r.stderr}');
    expect(_row(r.stdout as String, 'middle'), contains('FAIL'));
    expect(r.stderr, contains('final "done" event reports success=false'));
    expect(r.stdout, contains('test failure evidence: '));
    final folders = evidence
        .listSync(recursive: true)
        .whereType<Directory>()
        .where((d) => File('${d.path}/README.txt').existsSync())
        .toList();
    expect(folders, isNotEmpty, reason: 'no evidence folder under ${evidence.path}');
    final folder = folders.first;
    for (final name in [
      'README.txt',
      'r.json',
      'dmesg.txt',
      'df-h.txt',
      'df-i.txt',
      'meminfo.txt',
      'dev-shm.txt',
      'ps.txt',
      'ulimit.txt',
    ]) {
      expect(File('${folder.path}/$name').existsSync(), isTrue, reason: name);
    }
    final readme = File('${folder.path}/README.txt').readAsStringSync();
    expect(readme, contains('exit code: 7'));
    expect(readme, contains('flutter test --no-pub'));
  });

  test('evidence collection that cannot write does not replace the test failure', () async {
    final blocker = File('${_tmp.path}/not-a-directory')..writeAsStringSync('x');
    final r = await _run(
      'run_step first true\n'
      'run_step middle flutter_test_checked "${_tmp.path}/r.json" --no-pub\n'
      'run_step last true',
      env: {
        'FAKE_FLUTTER_MODE': 'done-false',
        'VERIFY_EVIDENCE_DIR': '${blocker.path}/evidence',
      },
    );
    expect(r.exitCode, 1, reason: '${r.stdout}${r.stderr}');
    expect(_row(r.stdout as String, 'middle'), contains('FAIL'));
    expect(r.stderr, contains('test failure evidence: could not collect'));
  });

  test('parallel steps join before the serial step and write one proof in declaration order', () async {
    final proof = File('${_tmp.path}/proof.tsv');
    final r = await _run(r'''
wait_for_peer() {
  for ((tick=0; tick<100; tick++)); do
    if [[ -e "$LANE_TEST_DIR/peer" ]]; then return 0; fi
    sleep .02
  done
  return 1
}
left() { run_step first wait_for_peer; }
right() { run_step middle touch "$LANE_TEST_DIR/peer"; }
run_parallel_lanes "$LANE_TEST_DIR/lanes" left right
run_step last true
''', env: {
      'LANE_TEST_DIR': _tmp.path,
      'VERIFY_REUSE_PROOF': proof.path,
      'GITHUB_REPOSITORY': 'owner/repo',
      'GITHUB_RUN_ID': '17',
      'GITHUB_RUN_ATTEMPT': '2',
      'GITHUB_SHA': 'fixture-sha',
      'VERIFY_STAGING_CONTRACTS': 'false',
    });
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1);
    expect(proof.readAsLinesSync(), [
      'verify-reuse-v1\towner/repo\t17\t2\tfixture-sha\tfalse',
      'first\tPASS\t0',
      'middle\tPASS\t0',
      'last\tPASS\t0',
    ]);
  });

  test('a killed lane fails the active step and leaves unstarted steps NOT_RUN', () async {
    final proof = File('${_tmp.path}/proof.tsv');
    final r = await _run(r'''
verify_steps_declare first middle last queued
die_when_peer_starts() {
  for ((tick=0; tick<100; tick++)); do
    if [[ -e "$LANE_TEST_DIR/peer" ]]; then
      kill -KILL "$lane_pid"
      sleep .5
      touch "$LANE_TEST_DIR/escaped"
      exit 3
    fi
    sleep .02
  done
  return 2
}
active_peer() {
  touch "$LANE_TEST_DIR/peer"
  for ((tick=0; tick<100; tick++)); do
    if [[ -e "$LANE_TEST_DIR/lanes/stop" ]]; then return 0; fi
    sleep .02
  done
  return 2
}
left() {
  local lane_pid=$BASHPID
  run_step first die_when_peer_starts
  run_step middle true
}
right() {
  run_step last active_peer
  run_step queued true
}
run_parallel_lanes "$LANE_TEST_DIR/lanes" left right
''', env: {'LANE_TEST_DIR': _tmp.path, 'VERIFY_REUSE_PROOF': proof.path});
    expect(r.exitCode, 137, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1);
    expect(_row(r.stdout as String, 'first'), allOf(contains('FAIL'), contains('137')));
    expect(_row(r.stdout as String, 'middle'), contains('NOT_RUN'));
    expect(_row(r.stdout as String, 'last'), contains('PASS'));
    expect(_row(r.stdout as String, 'queued'), contains('NOT_RUN'));
    expect(File('${_tmp.path}/escaped').existsSync(), isFalse);
    expect(proof.existsSync(), isFalse);
  });

  test('TERM to the owner cancels both active lanes and prints one failing table', () async {
    final r = await _run(r'''
left() { run_step first sleep 3; }
right() { run_step middle sleep 3; }
run_parallel_lanes "$LANE_TEST_DIR/lanes" left right
run_step last true
''', env: {'LANE_TEST_DIR': _tmp.path}, termSelf: true);
    expect(r.exitCode, 143, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1);
    expect(_row(r.stdout as String, 'first'), allOf(contains('FAIL'), contains('143')));
    expect(_row(r.stdout as String, 'middle'), allOf(contains('FAIL'), contains('143')));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
  });

  // Stall watcher (TEST-LOAD-5). Short limits for the test; verify uses 300 s / 5 s.
  Map<String, String> stallEnv(String mode, {int stall = 5}) => {
        'FAKE_FLUTTER_MODE': mode,
        'FAKE_STALL': '$stall',
        'VERIFY_STALL_SECONDS': '2',
        'VERIFY_STALL_POLL': '1',
        'VERIFY_STALL_DIR': '${_tmp.path}/stalls',
      };
  const watchedSteps = 'run_step first true\n'
      'run_step_watched middle "\${_tmpPath}/r.json" flutter_test_checked "\${_tmpPath}/r.json" --no-pub\n'
      'echo "jobs_after=\$(jobs -p | wc -l) watch_pid=[\${verify_watch_pid}]"\n'
      'run_step last true';
  String steps() => watchedSteps.replaceAll(r'${_tmpPath}', _tmp.path);
  List<Directory> dumps() {
    final root = Directory('${_tmp.path}/stalls');
    return root.existsSync() ? root.listSync().whereType<Directory>().toList() : [];
  }

  test('a stalled flutter step is recorded (open test, tester ps/fd/threads) and its PASS stays PASS', () async {
    final r = await _run(steps(), env: stallEnv('stall-then-pass'));
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1, reason: 'one step table per run');
    expect(_row(r.stdout as String, 'middle'), allOf(contains('PASS'), contains('STALL_DUMPED(')));
    expect(_row(r.stdout as String, 'middle'), isNot(contains(':incomplete')),
        reason: 'a dump that finished all of its collection is not marked incomplete');
    expect(r.stdout, contains('== verify: PASS (all 3 steps ran and passed)'));
    expect(r.stdout, contains('jobs_after=0 watch_pid=[]'), reason: 'the watcher is gone after the step');
    final d = dumps();
    expect(d, isNotEmpty);
    final first = d.first.path;
    expect(File('$first/complete.txt').existsSync(), isTrue);
    expect(File('$first/incomplete.txt').existsSync(), isFalse);
    expect(File('$first/open-tests.txt').readAsStringSync(), contains('test/fake/stuck_test.dart: stuck case'));
    for (final f in ['load.txt', 'at.txt', 'last.txt', 'watched-file.txt']) {
      expect(File('$first/$f').existsSync(), isTrue, reason: f);
    }
    final names = Directory(first).listSync().map((e) => e.uri.pathSegments.last).toList();
    expect(names.where((n) => n.startsWith('ps-')), isNotEmpty, reason: '$names');
    expect(names.where((n) => n.startsWith('fd-')), isNotEmpty, reason: '$names');
    final threads = names.firstWhere((n) => n.startsWith('threads-'));
    expect(File('$first/$threads').readAsStringSync(), contains('flutter_tester'));
  });

  test('a stalled step that fails keeps its exit code and FAIL; later steps stay NOT_RUN', () async {
    final r = await _run(steps(), env: stallEnv('stall-then-fail'));
    expect(r.exitCode, 3, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1, reason: 'one step table per run');
    expect(_row(r.stdout as String, 'middle'), allOf(contains('FAIL'), contains('3'), contains('STALL_DUMPED(')));
    expect(_row(r.stdout as String, 'last'), contains('NOT_RUN'));
  });

  test('a long stall is recorded at most 3 times', () async {
    final r = await _run(steps(), env: stallEnv('stall-then-pass', stall: 11));
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1, reason: 'one step table per run');
    expect(dumps(), hasLength(3));
  });

  test('a dump cut off when its step ends still shows its folder in the table', () async {
    final r = await _run(r'''
export VERIFY_STALL_DIR="${_tmpPath}/stalls"
mkdir -p "$VERIFY_STALL_DIR"
fifo="${_tmpPath}/pipe"
mkfifo "$fifo"
# The writer opens the fifo and never writes, so the dump's `tail -n 40` blocks reading it: the dump is still
# running when the step ends and cannot finish on its own.
sleep 300 > "$fifo" &
writer_pid=$!
wait_for_dump() {
  local i
  for ((i=0; i<400; i++)); do
    if compgen -G "$VERIFY_STALL_DIR/middle-*/at.txt" > /dev/null; then return 0; fi
    sleep 0.05
  done
  return 1
}
# The dump's `tail` while it is alive. pgrep -f on the unique fifo path is read-only; [t] keeps this command
# from matching itself. The writer's redirection is not in its command line, so only the tail can match.
stray_tails() {
  if pgrep -f -- "[t]ail -n 40 $fifo" > /dev/null; then echo 1; else echo 0; fi
}
run_step first true
run_step_watched middle "$fifo" wait_for_dump
echo "stray_fifo_users=$(stray_tails)"
kill "$writer_pid" 2>/dev/null || true
wait "$writer_pid" 2>/dev/null || true
run_step last true
'''.replaceAll(r'${_tmpPath}', _tmp.path), env: {
      'VERIFY_STALL_SECONDS': '1',
      'VERIFY_STALL_POLL': '1',
    });
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1, reason: 'one step table per run');
    expect(_row(r.stdout as String, 'middle'), contains('PASS'), reason: 'the dump never changes PASS/FAIL');
    // verify_stall_stop stopped the watcher and the collectors it had started: the blocked tail is gone before
    // the test closes the writer. Without that cleanup it is orphaned here.
    expect(r.stdout, contains('stray_fifo_users=0'), reason: '${r.stdout}');
    final d = dumps();
    expect(d, hasLength(1), reason: 'the watcher had started exactly one dump');
    final dir = d.single.path;
    // The folder was created before the stop; it must be in the step row even though the dump was cut off
    // before its collection finished (CI 47516946602 left this folder unlisted), and it must say it is partial.
    expect(_row(r.stdout as String, 'middle'), contains('STALL_DUMPED($dir:incomplete)'),
        reason: 'a cut-off dump must stay in the step row and be marked incomplete');
    expect(File('$dir/incomplete.txt').existsSync(), isTrue, reason: 'the folder says why it is partial');
    expect(File('$dir/complete.txt').existsSync(), isFalse);
    expect(_row(r.stdout as String, 'last'), contains('PASS'));
  });

  test('a step that keeps writing is not recorded', () async {
    // Writes every 0.25 s for 8 s (32 pairs) against a 3 s limit and 1 s poll: every poll sees growth, so the
    // step is never stalled. The 3 s limit also leaves 3 s of slack for the JSON judge that runs after the last
    // write, so a loaded runner cannot turn the final gap into a dump. The expectations stay strict.
    final r = await _run(steps(), env: {
      ...stallEnv('write-continuously'),
      'VERIFY_STALL_SECONDS': '3',
      'VERIFY_STALL_POLL': '1',
      'FAKE_WRITE_INTERVAL': '0.25',
      'FAKE_WRITE_COUNT': '32',
    });
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(_tables(r.stdout), 1, reason: 'one step table per run');
    expect(_row(r.stdout as String, 'middle'), contains('PASS'));
    expect(r.stdout, isNot(contains('STALL_DUMPED')));
    expect(dumps(), isEmpty);
  });

  test('open-test listing skips id-less events and says how many it skipped', () {
    final json = File('${_tmp.path}/open.json')
      ..writeAsStringSync([
        '{"type":"suite","suite":{"id":1,"path":"a_test.dart"}}',
        '{"type":"testStart","test":{}}',
        '{"type":"testStart","test":{"id":5,"name":"open one","suiteID":1}}',
        '{"type":"testStart","test":{"id":6,"name":"finished","suiteID":1}}',
        '{"type":"testDone","testID":6,"result":"success"}',
        '{"type":"testDone"}',
        '{"type":"testSta',
      ].join('\n'));
    final r = Process.runSync('python3', ['tool/verify_open_tests.py', json.path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final lines = (r.stdout as String).trim().split('\n');
    expect(lines.first, 'a_test.dart: open one');
    expect(lines, isNot(contains(contains('finished'))));
    expect(lines.last, '(skipped 1 unreadable line(s) and 2 event(s) without the id they need)');
  });

  test('without the ledger the same SIGTERM run reads as a pass (why the ledger exists)', () async {
    final script = File('${_tmp.path}/plain.sh')
      ..writeAsStringSync('set -euo pipefail\n"${_tmp.path}/flutter" test --no-pub --file-reporter json:${_tmp.path}/p.json\necho next-step-ran\n');
    final r = await Process.run('bash', [script.path], environment: {'FAKE_FLUTTER_MODE': 'sigterm-exit-0'});
    expect(r.exitCode, 0);
    expect(r.stdout, contains('next-step-ran'));
  });

  test('the default entry point runs the original serial schedule', () async {
    final root = Directory('${_tmp.path}/verify-default');
    File fixture(String path, String text) => File('${root.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    fixture('tool/verify_refactoring.sh',
        File('tool/verify_refactoring.sh').readAsStringSync());
    fixture('tool/flutter-version', '0.0.0\n');
    fixture('tool/verify_java_runtime.py', '');
    fixture('tool/verify_preflight.py', '');
    fixture('android/local.properties', 'sdk.dir=/fixture\n');
    fixture('android/gradlew', '');
    fixture('android/gradle/wrapper/gradle-wrapper.jar', '');
    final flutter = fixture('sdk/bin/flutter', '''#!/bin/bash
echo '{"frameworkVersion":"0.0.0"}'
''');
    await Process.run('chmod', ['+x', flutter.path]);
    fixture('tool/verify_steps.sh', r'''
verify_steps_declare() { :; }
verify_steps_finish() { return "$1"; }
run_step() {
  printf 'step %s\n' "$1"
  if [[ "$1" == native-hosts ]]; then
    shift
    printf 'host-arg %s\n' "$@"
  fi
}
run_step_watched() {
  run_step "$1"
  if [[ "$1" == flutter-test ]]; then
    shift 2
    "$@"
  fi
}
flutter_test_checked() {
  shift
  printf 'flutter-arg %s\n' "$@"
}
run_parallel_lanes() { echo 'unexpected parallel execution' >&2; exit 87; }
''');
    const expected = [
      'pub-get', 'analyze', 'native-hosts', 'flutter-test',
      'flutter-test-perf', 'prefs-inventory', 'host-scripts',
      'dart-host-integrations', 'int14-golden', 'gradle-app',
      'gradle-file-storage', 'gradle-attestation', 'kakao-key-gate',
    ];
    for (final staging in [false, true]) {
      final result = await Process.run(
        'bash', ['tool/verify_refactoring.sh'],
        workingDirectory: root.path,
        environment: {
          'FLUTTER_BIN': flutter.absolute.path,
          'JAVA_HOME': '/fixture-jdk',
          'VERIFY_LANE': '',
          'VERIFY_REUSE_PROOF': '',
          'VERIFY_STAGING_CONTRACTS': '$staging',
        },
      );
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      Iterable<String> lines(String prefix) => (result.stdout as String)
          .split('\n')
          .where((line) => line.startsWith(prefix))
          .map((line) => line.substring(prefix.length));
      expect(lines('step '), expected);
      expect(lines('host-arg '), ['bash', 'tool/build_native_control_hosts.sh', 'all']);
      expect(lines('flutter-arg '), staging
          ? ['--no-pub', '--concurrency=4', '--exclude-tags=perf || known_defect_d315']
          : ['--no-pub', '--exclude-tags=perf || known_defect_d315 || v3-external']);
    }
  });

  test('local lanes preserve the stage plan and use identical Flutter filters', () async {
    final root = Directory('${_tmp.path}/verify-distributed');
    File fixture(String path, String text) => File('${root.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    final source = Directory.current.path;
    fixture('tool/verify_refactoring.sh', File('tool/verify_refactoring.sh').readAsStringSync());
    fixture('tool/flutter-version', '0.0.0\n');
    fixture('tool/verify_java_runtime.py', '');
    fixture('tool/verify_preflight.py', '');
    fixture('tool/verify_shards.py', '''
import os, pathlib, sys
if sys.argv[1] == 'receipt':
    print((pathlib.Path(sys.argv[3]) / 'lane-steps.tsv').read_text(), end='')
else:
    os.execv(sys.executable, [sys.executable, '$source/tool/verify_shards.py', *sys.argv[1:]])
''');
    fixture('android/local.properties', 'sdk.dir=/fixture\n');
    fixture('android/gradlew', '');
    fixture('android/gradle/wrapper/gradle-wrapper.jar', '');
    for (final name in ['sdk/bin/flutter', 'sdk/bin/cache/dart-sdk/bin/dart', 'bin/git']) {
      final command = fixture(name, switch (name) {
        'bin/git' => '#!/bin/bash\necho fixture-sha\n',
        'sdk/bin/flutter' => '#!/bin/bash\necho \'{"frameworkVersion":"0.0.0"}\'\n',
        _ => '#!/bin/bash\ncat "\$3"\n',
      });
      await Process.run('chmod', ['+x', command.path]);
    }
    fixture('test/a_test.dart', '');
    fixture('test/b_test.dart', '');
    fixture('tool/verify_steps.sh', File('tool/verify_steps.sh').readAsStringSync() + r'''
eval "$(declare -f run_step | sed '1s/^run_step /real_run_step /')"
run_step() { real_run_step "$1" fixture_step "$@"; }
fixture_step() {
  local stage=$1 group="" cleanup
  shift
  printf '%s\n' "$stage" >> "$FIXTURE_EVENTS"
  if [[ "$stage" == "$FIXTURE_FAIL" ]]; then return 9; fi
  case "$stage" in
    gradle-*|kakao-key-gate) group=gradle ;;
    flutter-*|dart-host-integrations|int14-golden) group=flutter ;;
  esac
  if [[ -n "$group" ]]; then
    mkdir "$FIXTURE_EVENTS.$group" || return 10
    printf -v cleanup 'rmdir %q' "$FIXTURE_EVENTS.$group"
    trap "$cleanup" EXIT
    sleep .1
  fi
  if [[ "$stage" == flutter-test ]]; then "$@"; fi
}
flutter_test_checked() {
  local filter="" index="" total=""
  while (( $# )); do
    case "$1" in
      --exclude-tags=*) filter=${1#--exclude-tags=} ;;
      --total-shards) total=$2; shift ;;
      --shard-index) index=$2; shift ;;
    esac
    shift
  done
  printf '%s\t%s\t%s\n' "$filter" "$total" "$index" >> "$FIXTURE_FILTERS"
  if [[ -n "$index" ]]; then
    printf '@shard-%s\n' "$index" >> "$FIXTURE_EVENTS"
    if [[ "$FIXTURE_FAIL" == flutter-host-shard ]]; then return 9; fi
  fi
}
''');

    const shared = ['pub-get', 'native-hosts', 'flutter-test', 'int14-golden', 'gradle-attestation'];
    const assigned = {
      'core': [...shared, 'analyze', 'prefs-inventory', 'host-scripts',
        'dart-host-integrations', 'gradle-app', 'gradle-file-storage', 'kakao-key-gate'],
      'extended': [...shared, 'flutter-test-perf'],
    };
    expect(assigned.values.expand((steps) => steps).toSet(), hasLength(13));
    for (final staging in [false, true]) {
      for (final lane in assigned.keys) {
        for (final failure in ['', 'pub-get', 'flutter-host-shard']) {
          final id = '$staging-$lane-$failure';
          final receipt = File('${root.path}/receipt-$id');
          final events = File('${root.path}/events-$id');
          final filters = File('${root.path}/filters-$id');
          final result = await Process.run(
            'bash', ['tool/verify_refactoring.sh'], workingDirectory: root.path,
            environment: {
              'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
              'FLUTTER_BIN': '${root.path}/sdk/bin/flutter',
              'JAVA_HOME': '/fixture-jdk',
              'GITHUB_SHA': 'fixture-sha',
              'VERIFY_LANE': lane,
              'VERIFY_LANE_RESULT': receipt.path,
              'VERIFY_REUSE_PROOF': '',
              'VERIFY_STAGING_CONTRACTS': '$staging',
              'VERIFY_STALL_POLL': '0.1',
              'FIXTURE_EVENTS': events.path,
              'FIXTURE_FILTERS': filters.path,
              'FIXTURE_FAIL': failure,
            },
          );
          final reason = '${result.stdout}${result.stderr}';
          final rows = {for (final line in receipt.readAsLinesSync())
            line.split('\t')[0]: line.split('\t')[1]};
          expect(rows.keys, unorderedEquals(assigned[lane]!), reason: reason);
          final observed = events.readAsLinesSync();
          final stages = observed.where((event) => !event.startsWith('@'));
          if (failure == 'pub-get') {
            expect(result.exitCode, 9, reason: reason);
            expect(stages, [failure], reason: reason);
            expect(rows[failure], 'FAIL', reason: reason);
            expect(rows.entries.where((row) => row.key != failure).map((row) => row.value),
                everyElement('NOT_RUN'), reason: reason);
            continue;
          }
          if (failure == 'flutter-host-shard') {
            expect(result.exitCode, 9, reason: reason);
            expect(rows['flutter-test'], 'FAIL', reason: reason);
            for (final stage in [
              'gradle-attestation', 'int14-golden',
              lane == 'core' ? 'gradle-app' : 'flutter-test-perf',
            ]) {
              expect(rows[stage], 'NOT_RUN', reason: reason);
              expect(stages, isNot(contains(stage)), reason: reason);
            }
            continue;
          }
          expect(result.exitCode, 0, reason: reason);
          expect(stages, unorderedEquals(assigned[lane]!), reason: reason);
          expect(rows.values, everyElement('PASS'), reason: reason);
          final filter = 'perf || known_defect_d315${staging ? '' : ' || v3-external'}';
          final indices = lane == 'core' ? [0, 3] : [1, 2];
          expect(filters.readAsLinesSync(), [
            for (final index in indices) '$filter\t4\t$index',
            '$filter\t\t',
          ], reason: reason);
          final gradle = lane == 'core' ? 'gradle-app' : 'gradle-attestation';
          final prerequisite = lane == 'core' ? '@shard-0' : '@shard-2';
          expect(observed.indexOf(gradle), greaterThan(observed.indexOf(prerequisite)), reason: reason);
        }
      }
    }
  });

  test('verify routes each declared step through the ledger and judges every Flutter run by JSON', () {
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
    final run = RegExp(r'^[ \t]*run_step(?:_watched)? (\S+)', multiLine: true).allMatches(verify).map((m) => m.group(1)).toList();
    expect(run, unorderedEquals(declared));
    // The four flutter steps run under the stall watcher, watching their own JSON reporter file.
    for (final w in [
      r'run_step_watched flutter-test "$verify_root/flutter-test.json" step_flutter_test',
      r'run_step_watched flutter-test-perf "$verify_root/flutter-test-perf.json" step_flutter_perf',
      r'run_step_watched dart-host-integrations "$verify_root/dart-host-integrations.json" step_dart_host_integrations',
      r'run_step_watched int14-golden "$verify_root/int14.json" step_int14_golden',
    ]) {
      expect(verify, contains(w));
    }
    expect(verify, contains(r'flutter_test_checked "$verify_root/flutter-test-perf.json" --suite-list "$suites"'));
    expect(verify, contains(r'--no-pub --concurrency=1 --tags=perf "${paths[@]}"'));
    expect(verify, contains(r'flutter_test_checked "$verify_root/dart-host-integrations.json"'));
    // D272: the control/attestation module's own Kotlin tests run in verify, after the hosts its golden case 38
    // needs are built, watched through their plain console log.
    final attestation = verify.indexOf(r'bash android/gradlew -p android -I "$PWD/tool/gradle_test_progress.init.gradle" \'
        '\n    :community_attestation:testDebugUnitTest --console=plain "\${filters[@]}" 2>&1');
    expect(attestation, isNonNegative);
    // The watched log must follow test progress: the init script logs every test start/end and each golden case.
    final init = File('tool/gradle_test_progress.init.gradle').readAsStringSync();
    expect(init, contains('events TestLogEvent.STARTED, TestLogEvent.PASSED, TestLogEvent.SKIPPED, TestLogEvent.FAILED'));
    expect(init, contains("event.message.startsWith('native case ')"));
    expect(init, contains("event.message.startsWith('progress: ')"));
    expect(verify.indexOf('run_step native-hosts '), lessThan(attestation));
    expect(verify.substring(attestation), contains(r'tee -a "$verify_root/gradle-attestation.log"'));
    expect(verify, contains(r'run_step_watched gradle-attestation "$verify_root/gradle-attestation.log" step_gradle_attestation'));
    // A bare flutter test call is allowed only where its JSON result is checked right after it (INT14).
    final bare = RegExp(r'^\s*"\$flutter_cli" test ', multiLine: true).allMatches(verify).toList();
    expect(bare, hasLength(1));
    final afterInt14 = verify.substring(bare.single.start);
    expect(afterInt14.indexOf('python3 tool/check_int14_golden_run.py'), lessThan(afterInt14.indexOf('run_step_watched int14-golden')));
    expect(afterInt14, contains('|| int14_exit=\$?'));
  });
}
