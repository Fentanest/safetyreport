#!/usr/bin/env python3
"""Assert staging-only code is absent in a production AOT APK/AAB."""
import argparse
from pathlib import Path
import re
import zipfile

ROOT=Path(__file__).resolve().parents[1]
MARKERS=[b'STAGING_SYNTHETIC_REPORTS_ONLY_V1',b'v3-staging.worklazy.net']
REMOVED_MARKERS=[b'STAGING_PASSWORD_LOGIN_ONLY_V1']
STAGING_CLASSES=[b'Lcom/fentanest/mysafetyreport/StagingApplication;',b'Lcom/fentanest/mysafetyreport/StagingStorageContext;']

def imports(entry):
    pending=[entry];seen=set()
    while pending:
        path=pending.pop().resolve()
        if path in seen:continue
        if not path.is_relative_to(ROOT):raise ValueError('source import escaped repository')
        seen.add(path)
        text=path.read_text()
        for statement in re.findall(r'\b(?:import|export|part)\s+([^;]+);',text):
            for uri in re.findall(r'''['"]([^'"]+\.dart)['"]''',statement):
                if uri.startswith('package:safetyreport/'):
                    target=ROOT/'lib'/uri.removeprefix('package:safetyreport/')
                elif ':' not in uri:target=path.parent/uri
                else:continue
                if target.is_file():pending.append(target)
    return seen

def check(path,staging):
    with zipfile.ZipFile(path) as archive:
        code=[archive.read(n) for n in archive.namelist() if n.endswith('/libapp.so')]
        if not code:raise ValueError('AOT release artifact required; a debug kernel is not enough')
        dex=[archive.read(n) for n in archive.namelist() if n.endswith('.dex')]
        for marker in MARKERS:
            found=any(marker in data for data in code)
            if found!=staging:raise ValueError(f'{path.name}: staging marker presence mismatch ({marker.decode()})')
        if any(marker in data for marker in REMOVED_MARKERS for data in code):raise ValueError('removed staging password login in artifact')
        for marker in STAGING_CLASSES:
            # R8 may rename staging classes, so absence in production is the strict invariant.
            if not staging and any(marker in data for data in dex):raise ValueError('staging native class in production')
    print(path.name+(': staging AOT markers present' if staging else ': staging UI/code/origin absent'))

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--production',type=Path)
    parser.add_argument('--staging',type=Path)
    parser.add_argument('--source-only',action='store_true')
    args=parser.parse_args()
    reachable=imports(ROOT/'lib/main.dart')
    if any('/lib/staging/' in str(p) or p.name=='staging_main.dart' for p in reachable):raise SystemExit('production imports staging-only code')
    print('Production import graph excludes staging-only login/fixtures.')
    if args.production:check(args.production,False)
    if args.staging:check(args.staging,True)
    if not args.source_only and not args.production and not args.staging:parser.error('provide artifacts or --source-only')
