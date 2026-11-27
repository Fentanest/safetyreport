"""Run case 61's witness assertions against isolated production-source mutations."""
import argparse
import ast
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[3]
ANDROID = 'packages/{module}/android/src/main/kotlin/com/fentanest/{module}'
TEST = 'test/native/android_campaign_host/dart_sharing_restart_golden_test.dart'
ATTESTATION = ANDROID.format(module='community_attestation')
STORAGE = ANDROID.format(module='app_file_storage')
NATIVE = {
    'probe_io_failure_as_row_unreadable': (
        ATTESTATION, 'RestartControlPortImpl', [
            ('->unreadable("probe_io_failed")', '->verdict(RestartVerdict.CONTROL_ROW_UNREADABLE)'),
        ], 'probe_io_failed',
    ),
    'remove_requested_open_refusal': (
        ATTESTATION, 'CampaignControl', [
            ('if(ControlFamilyVerdict.openRefused(context.applicationContext))throw ControlError("StorageWait")', ''),
            ('if(ControlFamilyVerdict.openRefused(app))throw ControlError("StorageWait")', ''),
        ], 'control_row_invalid',
    ),
    'remove_complete_user_restart_genesis_branch': (
        ATTESTATION, 'ControlFamilyVerdict', [
            ('return !pinStored && TransferQuarantine.completeUserRestart(app)', 'return false'),
        ], 'Expected: true',
    ),
    'creation_record_left_at_root': (
        STORAGE, 'TransferQuarantine', [
            ('lineage + PIN + creationScopeNames(communityKey) + sharedFiles', 'lineage + PIN + sharedFiles'),
        ], 'lineageLeftAtRootCount',
    ),
    'control_lineage_after_shared_family': (
        STORAGE, 'TransferQuarantine', [
            ('for (unit in units) {\n            val source', '''
        val moveOrder = if (route == ROUTE_USER_RESTART) {
            units.sortedBy { if (restartRank(it) == 3) 0 else 1 }
        } else units
        for (unit in moveOrder) {
            val source'''.lstrip()),
        ], 'the first move archives control lineage before shared data',
    ),
}
DART = {
    'rejudge_before_claim': (
        'lib/services/transfer_intake_runner.dart', [
            ('    try {\n      await _restartNative.claim();',
             '    final earlyEligibility = await _restartNative.eligibility();\n'
             '    try {\n      await _restartNative.claim();'),
            ('native: await _restartNative.eligibility(),', 'native: earlyEligibility,'),
        ], 'RestartStepApplied',
    ),
    'user_restart_counted_as_transferred_in': (
        'lib/services/transfer_intake.dart', [
            ('decisive.contains(TransferRead.present) ||\n'
             '          e.userRestart == TransferQuarantineState.complete',
             'decisive.contains(TransferRead.present)'),
        ], 'transferredInAfterRestartCount',
    ),
    'unreadable_or_malformed_source_fact_as_absent': (
        'lib/services/sharing_restart_judge.dart', [
            ('case RestartFactValue(state: TransferRead.unreadable):\n      return const _SourceUnknown();\n'
             '    case RestartFactValue(state: TransferRead.absent):',
             'case RestartFactValue(state: TransferRead.unreadable):\n'
             '    case RestartFactValue(state: TransferRead.absent):'),
        ], 'source_fact_malformed',
    ),
}


def patch(text, replacements):
    for before, after in replacements:
        if text.count(before) != 1:
            raise ValueError(f'mutation anchor missing or ambiguous: {before}')
        text = text.replace(before, after, 1)
    return text


def native_host(name, work, java, baseline, compiler):
    folder, stem, replacements, _ = NATIVE[name]
    source = work / f'{stem}.kt'
    source.write_text(patch((ROOT / folder / source.name).read_text(), replacements))
    main_jar = baseline.parent / 'control-v2-host.jar'
    dependencies = (baseline.parent / 'runtime-classpath.txt').read_text().strip()
    with zipfile.ZipFile(main_jar) as archive:
        module = folder.split('/')[1]
        module_name, = [
            Path(item).stem for item in archive.namelist()
            if item.endswith(f'_{module}_debug.kotlin_module')
        ]
    mutant = work / 'mutant.jar'
    subprocess.run([
        java, '-XX:ActiveProcessorCount=2', '-Xmx512m', '-cp', compiler,
        'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib',
        '-no-reflect', '-jvm-target', '17', '-module-name', module_name,
        f'-Xfriend-paths={main_jar}', '-classpath', f'{main_jar}{os.pathsep}{dependencies}',
        '-d', str(mutant), str(source),
    ], check=True)
    # The launcher uses the real Robolectric host and unchanged source manifest.
    # The mutant class takes precedence only in this separately launched JVM.
    launcher = baseline.read_text()
    ast.parse(launcher)
    original = str(main_jar)
    if launcher.count(original) != 1:
        raise ValueError('unexpected recovery host launcher')
    path = work / 'campaign-recovery-host'
    path.write_text(launcher.replace(original, f'{mutant}{os.pathsep}{original}', 1))
    path.chmod(0o755)
    return path


def copy_project(work, flutter):
    project = work / 'project'
    files = subprocess.check_output(
        ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'],
        cwd=ROOT,
    ).split(b'\0')
    for relative in {os.fsdecode(file) for file in files if file}:
        source = ROOT / relative
        if source.is_file():
            destination = project / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
    subprocess.run([flutter, 'pub', 'get', '--offline'], cwd=project, check=True)
    return project


def execute(flutter, project, name, env):
    result = subprocess.run([
        flutter, 'test', '--no-pub', '--reporter', 'expanded',
        TEST, '--plain-name', f'case61 mutation witness {name}',
    ], cwd=project, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, timeout=420)
    return result.returncode, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--flutter', default='flutter')
    parser.add_argument('variants', nargs='*', metavar='VARIANT')
    args = parser.parse_args()
    flutter = shutil.which(args.flutter)
    if flutter is None:
        raise ValueError('Flutter executable unavailable')
    baseline = Path(os.environ['SR_CONTROL_RECOVERY_HOST']).resolve()
    v2 = Path(os.environ['SR_CONTROL_V2_HOST']).resolve()
    java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')
    if any(name in NATIVE for name in (args.variants or NATIVE)):
        kotlin_version = '2.4.0'
        kotlin_cache = (Path(os.environ.get('GRADLE_USER_HOME', Path.home() / '.gradle'))
                        / 'caches/modules-2/files-2.1/org.jetbrains.kotlin')
        jars = []
        for dependency in ('kotlin-compiler-embeddable', 'kotlin-daemon-embeddable',
                           'kotlin-stdlib', 'kotlin-script-runtime'):
            jars.append(next((kotlin_cache / dependency / kotlin_version)
                             .glob(f'*/{dependency}-{kotlin_version}.jar')))
        jars.extend(v2.parent / name for name in (
            'reflect.jar', 'annotations.jar', 'coroutines.jar', 'trove.jar'))
        compiler = os.pathsep.join(map(str, jars))
    else:
        compiler = None
    variants = args.variants or list(NATIVE | DART)
    unknown = set(variants) - (NATIVE | DART).keys()
    if unknown:
        parser.error(f'unknown mutations: {sorted(unknown)}')
    log = ROOT / '.agent-runs' / 'sharing-restart-mutations'
    log.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, SR_CONTROL_RECOVERY_HOST=str(baseline), SR_CONTROL_V2_HOST=str(v2))
    with tempfile.TemporaryDirectory(prefix='work-', dir=log) as tmp:
        work = Path(tmp)
        for name in variants:
            code, output = execute(flutter, ROOT, name, env)
            (log / f'{name}.baseline.log').write_text(output)
            if code != 0 or '+1: All tests passed!' not in output:
                raise RuntimeError(f'{name}: baseline did not pass')
            variant = work / name
            variant.mkdir()
            project = ROOT
            changed_env = env
            if name in NATIVE:
                host = native_host(name, variant, java, baseline, compiler)
                changed_env = dict(env, SR_CONTROL_RECOVERY_HOST=str(host))
                expected = NATIVE[name][-1]
            else:
                project = copy_project(variant, flutter)
                relative, replacements, expected = DART[name]
                source = project / relative
                source.write_text(patch(source.read_text(), replacements))
            code, output = execute(flutter, project, name, changed_env)
            (log / f'{name}.mutated.log').write_text(output)
            if not (code == 1 and '[E]' in output and expected in output and
                    'Expected:' in output and 'Actual:' in output):
                raise RuntimeError(f'{name}: mutation did not fail its intended assertion')
            print(f'{name}: killed', flush=True)


if __name__ == '__main__':
    main()
