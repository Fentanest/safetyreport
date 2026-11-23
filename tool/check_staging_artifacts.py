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

# D291 preview: release code with only the community server set to staging. The staging-only parts (synthetic seed,
# StagingApplication/StagingStorageContext storage isolation, the staging login service) must be absent exactly as in
# production; the staging origin must be present and the production community origin absent.
STAGING_ORIGIN=b'v3-staging.worklazy.net'
PREVIEW_ABSENT_AOT=[b'STAGING_SYNTHETIC_REPORTS_ONLY_V1',b'STAGING_B9_LEGACY_REJECT_V1']+REMOVED_MARKERS
STAGING_MANIFEST=['StagingApplication','sr.storage.namespace']

def check_preview(path,forbid_origin):
    host=forbid_origin.split('://',1)[-1].split('/',1)[0].encode()
    if not host or host==STAGING_ORIGIN:raise ValueError('a production origin other than staging is required')
    with zipfile.ZipFile(path) as archive:
        names=archive.namelist()
        code=[archive.read(n) for n in names if n.endswith('/libapp.so')]
        if not code:raise ValueError('AOT release artifact required; a debug kernel is not enough')
        dex=[archive.read(n) for n in names if n.endswith('.dex')]
        manifests=[archive.read(n) for n in names if n.endswith('AndroidManifest.xml')]
        if not manifests:raise ValueError(f'{path.name}: no AndroidManifest.xml in artifact')
        if not all(STAGING_ORIGIN in data for data in code):raise ValueError(f'{path.name}: staging community origin missing from AOT')
        for marker in PREVIEW_ABSENT_AOT:
            if any(marker in data for data in code):raise ValueError(f'{path.name}: staging-only code in preview ({marker.decode()})')
        for marker in STAGING_CLASSES:
            if any(marker in data for data in dex):raise ValueError(f'{path.name}: staging native class in preview')
        for text in STAGING_MANIFEST:
            for encoded in (text.encode(),text.encode('utf-16-le')):
                if any(encoded in data for data in manifests):raise ValueError(f'{path.name}: staging manifest entry in preview ({text})')
        for name in names:
            if host in archive.read(name):raise ValueError(f'{path.name}: production community origin in preview ({name})')
    print(path.name+': staging-only code absent, staging server present, production community server absent')

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--production',type=Path)
    parser.add_argument('--staging',type=Path)
    parser.add_argument('--preview',type=Path)
    parser.add_argument('--forbid-origin',help='production community origin that a --preview artifact must not contain')
    parser.add_argument('--source-only',action='store_true')
    args=parser.parse_args()
    reachable=imports(ROOT/'lib/main.dart')
    if any('/lib/staging/' in str(p) or p.name=='staging_main.dart' for p in reachable):raise SystemExit('production imports staging-only code')
    print('Production import graph excludes staging-only login/fixtures.')
    if args.production:check(args.production,False)
    if args.staging:check(args.staging,True)
    if args.preview:
        if not args.forbid_origin:parser.error('--preview requires --forbid-origin')
        check_preview(args.preview,args.forbid_origin)
    if not args.source_only and not args.production and not args.staging and not args.preview:parser.error('provide artifacts or --source-only')
