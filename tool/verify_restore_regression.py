#!/usr/bin/env python3
"""Run the backup-restore widget regressions using cached Flutter dependencies."""

import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from check_flutter_test_result import judge

ROOT = Path(__file__).resolve().parents[1]
NORMAL_SUITE = Path('test/restore_regression/restore_after_backup_suite.dart')
RACE_TEMPLATE = Path('test/restore_regression/restore_race_suite.dart.in')
RACE_SUITE = Path('test/restore_regression/restore_race_suite_test.dart')
FIXTURE = Path('test/support/restore_widget_fixture.dart')
TEST_CONFIG = Path('test/flutter_test_config.dart')
PROBE = Path('lib/restore_race_probe.dart')
SDK_FLAGS = ('--suppress-analytics', '--no-version-check')
TEST_DEFINE = '--dart-define=KAKAO_NATIVE_APP_KEY=offline-widget-test'

# Copy current bytes of tracked, test-relevant inputs. Generated files, Git
# metadata, and ignored/untracked local config are outside this projection.
TRACKED_INPUTS = (
    'lib', 'assets', 'contracts', 'shared', 'packages', 'third_party',
    'test/support', '.metadata', 'analysis_options.yaml', 'dart_test.yaml',
    'pubspec.yaml', 'pubspec.lock',
)

PROBE_SOURCE = """// Generated in the disposable widget test copy.
import 'community/auth/shared_scope_assessment.dart';
import 'community/community_store.dart';

class RestoreRaceProbe {
  static Future<void> Function(String scope, bool required)? decision;
  static Future<void> Function()? exchange;
  static Future<void> Function()? afterRotation;
  static void Function()? acknowledgment;
  static void Function(Object error)? decisionError;
  static Future<void> Function(bool needsGuide)? decisionReady;
  static SharedScopeReader Function(CommunityStore)? accountScopeReader;
}
"""


def checkout_file(relative):
    source = ROOT / relative
    if source.resolve(strict=True) != source or not source.is_file():
        raise ValueError(f'not a regular checkout file: {relative}')
    return source


def copy_input(relative, destination):
    target = destination / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(checkout_file(relative), target)


def copy_project(destination):
    # Read the index only for filenames; use the checkout contents, including
    # local changes to tracked sources. Include patch-owned test inputs before
    # staging, so the command also works immediately after git apply.
    git = ('git', '--no-optional-locks', '-C', str(ROOT))
    top = subprocess.check_output((*git, 'rev-parse', '--show-toplevel'), text=True)
    if Path(top.rstrip('\n')).resolve() != ROOT:
        raise ValueError('run from a Git checkout containing this verification tool')
    raw = subprocess.check_output(
        (*git, 'ls-files', '-z', '--cached', '--', *TRACKED_INPUTS)
    )
    paths = {Path(os.fsdecode(name)) for name in raw.split(b'\0') if name}
    paths.update((FIXTURE, NORMAL_SUITE, TEST_CONFIG))
    for relative in sorted(paths):
        copy_input(relative, destination)


def replace_once(text, before, after, path, label):
    if text.count(before) != 1:
        raise ValueError(f'{path}: expected one source context for {label}')
    return text.replace(before, after, 1)


def insert_before(text, path, label, anchor, addition):
    return replace_once(text, anchor, addition + anchor, path, label)


def instrument_race_project(project):
    # Read and validate all contexts before changing anything. This root is
    # the separately copied race project, never the checkout or normal tests.
    def load(relative, import_prefix):
        data = (project / relative).read_text(encoding='utf-8')
        return f"import '{import_prefix}restore_race_probe.dart';\n" + data

    main = 'lib/main.dart'
    text = load(main, '')
    read = '      final required = await rebuild.required();\n'
    text = replace_once(
        text, read, read +
        '      final pause = RestoreRaceProbe.decision;\n'
        '      if (pause != null) await pause(scope, required);\n',
        main, 'completed rebuild decision',
    )
    text = insert_before(
        text, main, 'decision error',
        '      final kind = classifyDbFailure(e);\n'
        "      debugPrint('[rebuild-gate] prepare failed",
        '      RestoreRaceProbe.decisionError?.call(e);\n',
    )
    result = '    final rebuild = await _decide(decision);\n'
    text = replace_once(
        text, result, result +
        '    final ready = RestoreRaceProbe.decisionReady;\n'
        '    if (ready != null) await ready(rebuild != null);\n',
        main, 'decision before applying its result',
    )
    sources = {main: text}

    local = 'lib/services/local_db_service.dart'
    sources[local] = insert_before(
        load(local, '../'), local, 'backup publication',
        "      await _publishDatabaseExchange(\n        stagedPath,\n        'restore',",
        '      final pause = RestoreRaceProbe.exchange;\n'
        '      if (pause != null) await pause();\n',
    )
    exchange = 'lib/services/local_database_exchange.dart'
    sources[exchange] = insert_before(
        load(exchange, '../'), exchange, 'commit following dataset rotation',
        '      await commit();\n'
        '      if (await _hash(destination) != record[\'prepared_sha256\']) {',
        '      final pause = RestoreRaceProbe.afterRotation;\n'
        '      if (pause != null) await pause();\n',
    )
    rebuild = 'lib/community/rebuild/community_rebuild.dart'
    # 안내 확인은 개인 DB(rebuild_v2:ack 행)에 쓴다(이슈 152). 삽입 지점은 그 쓰기가 commit 된 바로 뒤의 한 줄이다.
    write = '    // 안내 확인이 개인 DB 에 commit 됐다.(복원 경합 시험이 이 줄 바로 뒤에 끼어든다 — tool/verify_restore_regression.py)\n'
    sources[rebuild] = replace_once(
        load(rebuild, '../../'), write,
        write + '    RestoreRaceProbe.acknowledgment?.call();\n',
        rebuild, 'actual acknowledgment write',
    )
    sharing = 'lib/community/auth/shared_scope_wiring.dart'
    sources[sharing] = insert_before(
        load(sharing, '../../'), sharing, 'synthetic sharing scope reader',
        '  final sharing = SharingScope.service;\n'
        "  if (sharing == null) throw const AuthFenceWait('sharing_status_unavailable');",
        '  final reader = RestoreRaceProbe.accountScopeReader;\n'
        '  if (reader != null) return reader(store);\n',
    )

    with (project / PROBE).open('x', encoding='utf-8') as probe:
        probe.write(PROBE_SOURCE)
    for path, content in sources.items():
        (project / path).write_text(content, encoding='utf-8')
    # The stored template is hidden from normal Flutter discovery and analysis.
    with (project / RACE_SUITE).open('xb') as suite:
        suite.write(checkout_file(RACE_TEMPLATE).read_bytes())


def run(command, project, *, capture=False):
    # A signal to this runner must stop its Flutter/compiler descendants before
    # TemporaryDirectory removes their source and databases.
    with subprocess.Popen(
        command, cwd=project, text=True, start_new_session=True,
        env={**os.environ, 'TMPDIR': str(project.parent / 'runtime')},
        stdout=subprocess.PIPE if capture else None,
    ) as child:
        try:
            output, _ = child.communicate()
        except BaseException:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()
            raise
        if child.returncode:
            raise subprocess.CalledProcessError(child.returncode, command)
        return output


def verify_group(flutter, project, test_path, label, count):
    print(f'== restore regression: {label} ({count} cases)', flush=True)
    run((*flutter, 'pub', 'get', '--offline', '--enforce-lockfile'), project)
    result = project / 'restore-test-results.json'
    run((
        *flutter, 'test', '--no-pub', '--reporter', 'expanded', '--concurrency=1',
        TEST_DEFINE, '--file-reporter', f'json:{result}', str(test_path),
    ), project)
    counts, problems = judge(result)
    if problems or counts != {'passed': count, 'skipped': 0}:
        for message in problems:
            print(f'restore regression: {message}', file=sys.stderr)
        raise ValueError(
            f'{label}: expected {count} passes and no skips, observed {counts}'
        )
    print(f'== restore regression: {label}: {count} passed, 0 skipped', flush=True)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--flutter', default=os.environ.get('FLUTTER_BIN') or 'flutter',
                        help='path to the cached, pinned Flutter executable')
    args = parser.parse_args()
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupted)
    try:
        executable = shutil.which(args.flutter)
        if executable is None:
            raise ValueError(f'Flutter executable not found: {args.flutter}')
        flutter = (str(Path(executable).resolve()), *SDK_FLAGS)
        pin = (ROOT / 'tool/flutter-version').read_text(encoding='utf-8').strip()
        temporary_root = Path(tempfile.gettempdir()).resolve()
        if temporary_root == ROOT or ROOT in temporary_root.parents:
            raise ValueError('set TMPDIR to a directory outside this checkout')
        with tempfile.TemporaryDirectory(
            prefix='sr-restore-regression-', dir=temporary_root,
        ) as name:
            scratch = Path(name)
            (scratch / 'runtime').mkdir()
            clean = scratch / 'clean'
            race = scratch / 'race'
            copy_project(clean)
            shutil.copytree(clean, race)
            instrument_race_project(race)
            actual = json.loads(run((*flutter, '--version', '--machine'), clean,
                                    capture=True)).get('frameworkVersion')
            if actual != pin:
                raise ValueError(f'Flutter mismatch: expected {pin}, received {actual}')
            verify_group(flutter, clean, NORMAL_SUITE, 'unmodified product', 5)
            verify_group(flutter, race, RACE_SUITE, 'instrumented copy', 9)
    except subprocess.CalledProcessError as failure:
        print(f'restore regression: command failed ({failure.returncode}): '
              f'{Path(failure.cmd[0]).name}', file=sys.stderr)
        return (128 - failure.returncode if failure.returncode < 0 else failure.returncode)
    except (OSError, ValueError) as failure:
        print(f'restore regression: {failure}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
