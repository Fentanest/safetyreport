#!/usr/bin/env python3
"""Export a debug canary token privately. Prints paths/hash only, never token bytes."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--serial', required=True)
parser.add_argument('--adb', default='/home/better0101/Android/Sdk/platform-tools/adb')
args = parser.parse_args()
package = 'com.fentanest.mysafetyreport.v3spike'
base = [args.adb, '-s', args.serial]
def read(name):
    return subprocess.check_output(base + ['exec-out', 'run-as', package, 'cat', 'files/' + name], stderr=subprocess.DEVNULL)
request_hash = read('attestation_spike.hash').decode('ascii').strip()
if not re.fullmatch('[0-9a-f]{64}', request_hash):
    raise SystemExit('invalid request digest')
token = read('attestation_spike.token')
if not 1 <= len(token) <= 65536:
    raise SystemExit('invalid token size')
fd, filename = tempfile.mkstemp(prefix='sr-integrity-', suffix='.token', dir='/tmp')
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, 'wb') as output:
        output.write(token)
        output.flush()
        os.fsync(output.fileno())
    subprocess.run(base + ['shell', 'run-as', package, 'rm', 'files/attestation_spike.token'], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except Exception:
    Path(filename).unlink(missing_ok=True)
    raise SystemExit('private export failed') from None
print('token_file=' + filename)
print('package_name=' + package)
print('expected_request_hash=' + request_hash)
print('Decode once, then delete the host token file. Device token was removed.')
