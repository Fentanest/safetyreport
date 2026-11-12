"""Mac host contract: production Swift + sole S1 C source, no fake lock."""
from pathlib import Path
import os
import signal
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[3]
out = repo / '.agent-runs/ios-s2b'
out.mkdir(parents=True, exist_ok=True)
subprocess.run(['clang', '-c', str(repo / 'packages/app_file_storage/native/sr_storage.c'), '-o', str(out / 'storage.o')], check=True)
subprocess.run(['swiftc', str(repo / 'packages/community_attestation/ios/Classes/SessionOperationFence.swift'), str(Path(__file__).with_name('main.swift')), str(out / 'storage.o'), '-o', str(out / 'fence-host')], check=True)
exe = str(out / 'fence-host')
subprocess.run([exe], check=True)
with tempfile.TemporaryDirectory(prefix='s2-process-fence-') as root:
    owner = subprocess.Popen([exe, 'hold', root], stdout=subprocess.PIPE, text=True)
    try:
        assert owner.stdout.readline().strip() == 'ACQUIRED'
        probe = subprocess.run([exe, 'probe', root], capture_output=True, text=True, timeout=5)
        assert probe.returncode == 2 and probe.stdout.strip() == 'BUSY', probe
        print('PASS independent process excluded')
        # This is the actual latch boundary, with no interposer or unrelated kill.
        owner.kill()
        owner.wait(timeout=5)
        subprocess.run(['/usr/local/bin/gh', '--version'], check=True, capture_output=True, timeout=5)
        probe = subprocess.run([exe, 'probe', root], capture_output=True, text=True, timeout=5)
        assert probe.returncode == 0 and probe.stdout.strip() == 'ACQUIRED', probe
        print('PASS process death releases OFD')
    finally:
        if owner.poll() is None:
            owner.kill()
            owner.wait(timeout=5)
