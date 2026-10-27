#!/usr/bin/env python3
"""Copy only public build configuration, never fixture passwords or user JWTs."""
import argparse
import base64
import json
import os
from pathlib import Path

parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--config',required=True,type=Path)
parser.add_argument('--out',required=True,type=Path)
args=parser.parse_args()
config=json.loads(args.config.read_text())
if config.get('base_url')!='https://v3-staging.worklazy.net':
    raise SystemExit('staging HTTPS origin required')
key=config.get('anon_key','')
if not key.startswith('sb_publishable_'):
    try:
        part=key.split('.')[1]
        role=json.loads(base64.urlsafe_b64decode(part+'='*(-len(part)%4)))['role']
    except Exception:
        raise SystemExit('valid public client key required') from None
    if role!='anon':
        raise SystemExit('privileged or user credentials are forbidden in build configuration')
project=int(config.get('cloud_project_number',0))
if project<=0:raise SystemExit('public cloud project number required')
value={'COMMUNITY_SUPABASE_URL':config['base_url'],'COMMUNITY_SUPABASE_PUBLISHABLE_KEY':key,'PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER':str(project)}
fd=os.open(args.out,os.O_CREAT|os.O_TRUNC|os.O_WRONLY,0o600)
os.fchmod(fd,0o600)
with os.fdopen(fd,'w') as output:json.dump(value,output)
print('Public staging build settings written; credential fields were not copied.')
