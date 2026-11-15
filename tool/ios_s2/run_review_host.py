"""One bounded Flutter host stage; caller owns the shared heavy lock."""
from pathlib import Path
import os,sys,subprocess
ROOT=Path(__file__).resolve().parents[2]
assert Path('/tmp/ios-heavy.lock/owner').read_text().strip(), 'acquire a stage lock and record its owner first'
# session-flow (v1 iOS harness) was retired by D261; see docs/testing/retired-v3-campaign-test-map.md.
assert len(sys.argv)==2 and sys.argv[1] in ['regression','android-mocks','analyze']
out=ROOT/'.agent-runs/ios-s2-review';out.mkdir(parents=True,exist_ok=True)
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
core=out/'libsr_host_fixture.dylib'
subprocess.run(['clang','-dynamiclib','-fPIC','-pthread',str(ROOT/'packages/app_file_storage/native/sr_storage.c'),'-o',str(core)],check=True)
if sys.argv[1] == 'analyze':
    command = ['analyze', '--no-pub']
else:
    name = 'review-regression-files.txt' if sys.argv[1] == 'regression' else 'review-android-mock-files.txt'
    files = Path(__file__).with_name(name).read_text().splitlines()
    assert all((ROOT/f).exists() for f in files)
    command = ['test', '--no-pub', '--concurrency=2', *files]
env=dict(os.environ,IOS_S1_DARWIN_HOST='1',IOS_S1_HOST_CORE=str(core))
code=subprocess.run([str(Path.home()/'.local/bin/flutter'), *command],cwd=ROOT,env=env).returncode
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
sys.exit(code)
