#!/usr/bin/env python3
"""Inject only a local harness config into the separate debug sandbox; no values printed."""
import argparse
import json
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--serial', required=True)
parser.add_argument('--public-config', required=True, type=Path)
parser.add_argument('--jwt-file', required=True, type=Path)
parser.add_argument('--adb', default='/home/better0101/Android/Sdk/platform-tools/adb')
args = parser.parse_args()
if args.jwt_file.stat().st_mode & 0o077:
    raise SystemExit('JWT file must have mode 0600')
config = json.loads(args.public_config.read_text())
for key in ('nonce_url', 'session_url', 'diagnostics_url', 'account_id', 'policy_version', 'policy_sha256', 'install_id'):
    if key not in config:
        raise SystemExit('Public harness config is incomplete')
config['jwt'] = args.jwt_file.read_text().strip()
base = [args.adb, '-s', args.serial]
subprocess.run(base + ['reverse', 'tcp:54329', 'tcp:54329'], check=True, stdout=subprocess.DEVNULL)
command = "'umask 077; mkdir -p files; cat > files/attestation_spike.config.json'"
subprocess.run(base + ['shell', 'run-as', 'com.fentanest.mysafetyreport.v3spike', 'sh', '-c', command],
               input=json.dumps(config).encode(), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print('Local harness configuration installed privately; adb reverse 54329 ready.')
