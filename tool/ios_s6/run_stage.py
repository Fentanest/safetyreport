"""S6 bounded stages. Evidence lives outside /tmp; one shared lock per stage."""
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
OUT_NAME = 'IOS_S6_OUT'
assert os.environ.get(OUT_NAME), f'{OUT_NAME} is not set'
OUT = Path(os.environ[OUT_NAME])
assert OUT.is_absolute(), f'{OUT_NAME} must be an absolute path, got {OUT}'
LOCK = Path('/tmp/ios-heavy.lock')
REQUESTED = sys.argv[1]
EXTRA = REQUESTED.startswith('extra-')
STAGE = REQUESTED.removeprefix('extra-')
assert STAGE in ['host', 'iphone', 'ipad', 'analyze']
OUT.mkdir(parents=True, exist_ok=True)
ENV = dict(os.environ, PATH=str(Path.home() / '.local/bin') + ':' + os.environ['PATH'])
RUNTIME_NAME = 'IOS_S6_RUNTIME'
assert RUNTIME_NAME in os.environ, f'{RUNTIME_NAME} is not set'
RUNTIME = os.environ[RUNTIME_NAME]
RUNTIMES = json.loads(subprocess.check_output(
    ['xcrun', 'simctl', 'list', 'runtimes', '--json'], text=True, env=ENV))['runtimes']
assert any(r['identifier'] == RUNTIME and r.get('isAvailable') for r in RUNTIMES), \
    f'{RUNTIME} is not an available simulator runtime'
RUNTIME_VERSION = next(r['version'] for r in RUNTIMES if r['identifier'] == RUNTIME)


def canary():
    gh = shutil.which('gh')
    assert gh is not None, 'gh not found on PATH'
    subprocess.run([gh, '--version'], check=True, timeout=5,
                   stdout=subprocess.DEVNULL)
    with (OUT / 'canary.log').open('a') as log:
        log.write(f'{time.ctime()} {STAGE} PASS\n')


def read(*args):
    return subprocess.check_output(args, text=True, cwd=ROOT, env=ENV).strip()


def command(args, name, env=ENV):
    if EXTRA:
        name = 'extra-' + name
    canary()
    with (OUT / name).open('w') as log:
        subprocess.run(args, cwd=ROOT, env=env, stdout=log,
                       stderr=subprocess.STDOUT, check=True)
    canary()


def host():
    assert not read('git', 'status', '--porcelain'), 'clean checkout required'
    (OUT / 'host-head.txt').write_text(read('git', 'rev-parse', 'HEAD') + '\n')
    command(['flutter', 'pub', 'get'], 'pub-get.log')
    command(['flutter', 'analyze'], 'analyze.log')
    files = ['test/widgets/' + name + '.dart' for name in [
        'file_manager_screen_test', 'ios_s6_copy_test', 'permission_grant_all_test',
        'notification_sources_card_test', 'notification_sources_ios_render_test',
        'settings_platform_test', 'work_log_screen_test', 'play_version_row_test',
        'setup_pending_db_import_test', 'settings_layout_test']]
    files += ['test/community/pause_update_test.dart',
              'test/services/support_device_info_test.dart',
              'test/services/support_links_test.dart']
    env = dict(ENV, TEST_KOREAN_FONT=str(ROOT / '.agent-runs/ios-s6/fonts/NotoSansCJK-Regular.ttc'))
    command(['flutter', 'test', '--no-pub', '--concurrency=2', *files], 'final-host.log', env)
    command(['flutter', 'test', '--no-pub', '--concurrency=2',
             '--dart-define=SR_OFFICIAL_IOS_TEST=true',
             'test/native/ios_campaign/transport_owners.dart'], 'transport-owners.log')


def simulator():
    ruby = gem_home = None
    if STAGE == 'ipad':
        assert os.environ.get('IOS_S6_RUBY'), 'IOS_S6_RUBY is not set'
        assert os.environ.get('IOS_S6_GEM_HOME'), 'IOS_S6_GEM_HOME is not set'
        ruby = Path(os.environ['IOS_S6_RUBY'])
        gem_home = Path(os.environ['IOS_S6_GEM_HOME'])
        assert ruby.is_absolute(), f'IOS_S6_RUBY must be an absolute path, got {ruby}'
        assert gem_home.is_absolute(), f'IOS_S6_GEM_HOME must be an absolute path, got {gem_home}'
        assert ruby.is_file(), f'{ruby} does not exist'
        assert gem_home.is_dir(), f'{gem_home} does not exist'
    devices = json.loads(read('xcrun', 'simctl', 'list', 'devices', '--json'))['devices']
    device_name = 'IOS-S6-' + STAGE
    clashes = [(runtime_id, d['udid']) for runtime_id, group in devices.items()
               if runtime_id != RUNTIME for d in group if d['name'] == device_name]
    assert not clashes, f'{device_name} already exists under another runtime: ' + \
        ', '.join(f'{udid} ({runtime_id})' for runtime_id, udid in clashes)
    owned = [d for d in devices.get(RUNTIME, []) if d['name'] == device_name]
    if owned:
        sim = owned[0]['udid']
    else:
        types = json.loads(read('xcrun', 'simctl', 'list', 'devicetypes', '--json'))['devicetypes']
        model = 'iPhone 17' if STAGE == 'iphone' else 'iPad Pro 11-inch (M5)'
        kind = next(d for d in types if d['name'] == model)['identifier']
        sim = read('xcrun', 'simctl', 'create', 'IOS-S6-' + STAGE, kind, RUNTIME)
    (OUT / (STAGE + '-udid.txt')).write_text(sim + '\n')
    process = None
    try:
        command(['xcrun', 'simctl', 'boot', sim], STAGE + '-boot.log')
        command(['xcrun', 'simctl', 'bootstatus', sim, '-b'], STAGE + '-bootstatus.log')
        command(['flutter', 'build', 'ios', '--simulator', '--debug', '--no-pub',
                 '--config-only', '--target=integration_test/ios_s6_screen_host.dart',
                 *(['--dart-define=SR_S6_EXTRA=true'] if EXTRA else [])],
                STAGE + '-configure.log')
        result = subprocess.run(['xcrun', 'simctl', 'get_app_container', sim,
                                 'com.fentanest.mysafetyreport', 'data'], text=True, capture_output=True)
        if result.returncode == 0:
            support = Path(result.stdout.strip()) / 'Library/Application Support'
            for marker in support.glob('s6-*'):
                marker.unlink()
        args = ['xcodebuild', '-disableAutomaticPackageResolution', '-skipPackageUpdates',
                '-workspace', 'ios/Runner.xcworkspace', '-scheme', 'Runner',
                '-configuration', 'Debug', '-sdk', 'iphonesimulator',
                '-destination', f'platform=iOS Simulator,id={sim}', '-jobs', '2',
                '-parallel-testing-enabled', 'NO',
                '-only-testing:RunnerTests/RunnerTests/testSupportDeviceInfoContainsOnlyOSAndSimulatedHardware',
                'CODE_SIGNING_ALLOWED=NO', 'FLUTTER_TARGET=integration_test/ios_s6_screen_host.dart',
                'COMPILER_INDEX_STORE_ENABLE=NO']
        command([*args, 'build-for-testing'], STAGE + '-build.log')
        settings = json.loads(read(*args, '-showBuildSettings', '-json'))
        runner = next(item['buildSettings'] for item in settings if item['target'] == 'Runner')
        app = str(Path(runner['TARGET_BUILD_DIR']) / runner['FULL_PRODUCT_NAME'])
        rotation_args = None
        if STAGE == 'ipad':
            ruby_env = dict(ENV, GEM_HOME=str(gem_home))
            command([str(ruby),
                     str(ROOT / 'tool/ios_s6/prepare_rotation.rb'), str(OUT / 'rotation')],
                    'rotation-prepare.log', ruby_env)
            rotation_args = ['xcodebuild', '-project', str(OUT / 'rotation/Rotation.xcodeproj'),
                             '-scheme', 'Rotation', '-sdk', 'iphonesimulator',
                             '-destination', f'platform=iOS Simulator,id={sim}', '-jobs', '2',
                             '-parallel-testing-enabled', 'NO', 'CODE_SIGNING_ALLOWED=NO']
            command([*rotation_args, 'build-for-testing'], 'rotation-build.log')
        command(['xcrun', 'simctl', 'install', sim, app], STAGE + '-install.log')
        command(['xcrun', 'simctl', 'launch', '--terminate-running-process', sim,
                 'com.fentanest.mysafetyreport'], STAGE + '-launch.log')
        captured = set()
        orientation = None
        frames = []
        deadline = time.monotonic() + 300
        next_canary = 0
        while time.monotonic() < deadline:
            if time.monotonic() > next_canary:
                canary()
                next_canary = time.monotonic() + 30
            support = Path(read('xcrun', 'simctl', 'get_app_container', sim,
                                'com.fentanest.mysafetyreport', 'data')) / 'Library/Application Support'
            ready = support / 's6-ready.json'
            if ready.exists():
                proof = json.loads(ready.read_text())
                screen = proof['screen']
                if screen not in captured:
                    assert proof['errors'] == [], proof
                    landscape = 'landscape' in screen
                    if rotation_args and orientation != landscape:
                        method = 'testLandscape' if landscape else 'testPortrait'
                        command([*rotation_args, '-only-testing:Rotation/Rotation/' + method,
                                 'test-without-building'], 'rotation-' + screen + '.log')
                        # Resumes the same running app after the UI test controller exits.
                        command(['xcrun', 'simctl', 'launch', sim,
                                 'com.fentanest.mysafetyreport'], screen + '-resume.log')
                        orientation = landscape
                    layout_deadline = time.monotonic() + 10
                    while time.monotonic() < layout_deadline:
                        proof = json.loads(ready.read_text())
                        if (proof['width'] > proof['height']) == landscape:
                            break
                        time.sleep(.2)
                    assert (proof['width'] > proof['height']) == landscape, proof
                    frames.append(proof)
                    command(['xcrun', 'simctl', 'io', sim, 'screenshot',
                             str(OUT / f'{STAGE}-{screen}.png')], f'{STAGE}-{screen}-capture.log')
                    (support / f's6-{screen}-captured').write_text('captured\n')
                    captured.add(screen)
            complete = support / 's6-complete.json'
            if complete.exists():
                break
            time.sleep(.5)
        proof = json.loads(complete.read_text())
        proof['frames'] = frames
        (OUT / f'{REQUESTED}-proof.json').write_text(json.dumps(proof, ensure_ascii=False, indent=2) + '\n')
        assert proof['errors'] == [], proof
        assert len(captured) == (3 if EXTRA else 6), captured
        assert proof['platform'] == 'iOS', proof
        assert proof['model'] == read('xcrun', 'simctl', 'getenv', sim, 'SIMULATOR_MODEL_IDENTIFIER'), proof
        assert proof['os'] == f'iOS {RUNTIME_VERSION}', proof
        (OUT / f'{REQUESTED}-proof.json').write_text(json.dumps(proof, ensure_ascii=False, indent=2) + '\n')
        command(['xcrun', 'simctl', 'terminate', sim, 'com.fentanest.mysafetyreport'], STAGE + '-terminate.log')
        command([*args, 'test-without-building'], STAGE + '-xctest.log')
        print(STAGE, 'PASS', sorted(captured), proof, flush=True)
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            process.wait(timeout=30)
        command(['xcrun', 'simctl', 'shutdown', sim], STAGE + '-shutdown.log')


while True:
    try:
        LOCK.mkdir()
        break
    except FileExistsError:
        time.sleep(30)
(LOCK / 'owner').write_text(f'sol-ios-s6 {STAGE} pid={os.getpid()} {time.ctime()}\n')
try:
    canary()
    if STAGE == 'analyze':
        assert not read('git', 'status', '--porcelain'), 'clean checkout required'
        (OUT / 'analyze-head.txt').write_text(read('git', 'rev-parse', 'HEAD') + '\n')
        command(['flutter', 'pub', 'get'], 'pub-get-final.log')
        command(['flutter', 'analyze'], 'analyze-final.log')
    elif STAGE == 'host':
        host()
    else:
        simulator()
finally:
    (LOCK / 'owner').unlink()
    LOCK.rmdir()
