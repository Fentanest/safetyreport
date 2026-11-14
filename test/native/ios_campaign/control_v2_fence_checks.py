"""Run original S1 Swift assertions and actual OFD process exclusion."""
from pathlib import Path
import os
import subprocess
import sys

exe, evidence = map(Path, sys.argv[1:])
env = dict(os.environ, TMPDIR=str(evidence) + '/')
subprocess.run([str(exe)], check=True, env=env)
folder = evidence / 'session-fence-process'
folder.mkdir()
owner = subprocess.Popen([str(exe), 'hold', str(folder)], stdout=subprocess.PIPE,
                         text=True, env=env)
try:
    assert owner.stdout.readline().strip() == 'ACQUIRED'
    probe = subprocess.run([str(exe), 'probe', str(folder)], capture_output=True,
                           text=True, timeout=5, env=env)
    assert probe.returncode == 2 and probe.stdout.strip() == 'BUSY'
    print('PASS S1 independent process excluded', flush=True)
    owner.kill()
    owner.wait(timeout=5)
    probe = subprocess.run([str(exe), 'probe', str(folder)], capture_output=True,
                           text=True, timeout=5, env=env)
    assert probe.returncode == 0 and probe.stdout.strip() == 'ACQUIRED'
    print('PASS S1 actual process death releases OFD', flush=True)
finally:
    if owner.poll() is None:
        owner.kill()
        owner.wait(timeout=5)
