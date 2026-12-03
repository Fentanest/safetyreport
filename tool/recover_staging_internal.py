#!/usr/bin/env python3
"""Reuse a verified CI staging AAB; commit internal only under explicit review mode.

Credentials stay in the approved GitHub environment. --validate-only is offline.
--profile preview-internal (D291) commits a preview build (release code, staging community server) the same way;
without --profile the staging-internal behaviour is unchanged.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_b18_artifact import inspect as verify_b18_isolation
import staging_internal_policy as policy  # noqa: E402  (the single upload-branch/versionName definition)

PKG = 'com.fentanest.mysafetyreport'
REPO = 'Fentanest/safetyreport'

# Per internal profile: the build-profile.txt the artifact must carry, the internal release name suffix and the
# tester-facing note. staging-internal values are the ones this script always used.
PROFILES = {
    'staging-internal': {
        'build_profile': 'staging',
        'release_suffix': 'staging',
        'note': 'v3 스테이징 검증용입니다. 시험계정과 합성 자료만 사용하며 앱 증명·서명 업로드·수신 영수증 경로를 확인합니다.',
    },
    'preview-internal': {
        'build_profile': 'preview',
        'release_suffix': 'preview',
        'note': '내부 시험용입니다. 출시할 앱과 같고, 지도 공유만 시험 서버로 연결됩니다.',
    },
}


def artifact(root, code, aab_path=None, profile='staging-internal'):
    files = list(root.rglob('build-meta.json'))
    if len(files) != 1:
        raise ValueError('one verified build metadata file required')
    meta_path = files[0]
    meta = json.loads(meta_path.read_text())
    if meta['version'] != f'{policy.version_name(profile)}+{code}' or meta['signing'] != 'release':
        raise ValueError('artifact version/signing mismatch')
    expected_profile = PROFILES[profile]['build_profile']
    if (meta_path.parent / 'build-profile.txt').read_text().strip() != expected_profile:
        raise ValueError(f'only {expected_profile} artifacts may be recovered')
    # main의 mapping AAB 제외(3758c2a7) 이후 mapping artifact에 AAB가 없다.
    # AAB는 별도 -aab artifact로 받아 --aab로 넘긴다. 없으면 예전 배치(같은 dist 안) 그대로 둔다.
    aab = Path(aab_path) if aab_path is not None else meta_path.parent / 'aab/mysafetyreport.aab'
    expected = meta['outputs']['aab']['files']['mysafetyreport.aab']
    actual = hashlib.sha256(aab.read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError('artifact digest mismatch')
    if 'Android Debug' in meta['outputs']['aab']['signing_cert']:
        raise ValueError('debug signing forbidden')
    return meta, aab, actual


def source_verified(jobs):
    """True only when the source run built the AAB after a passed verification.

    A run verifies in exactly one of two ways: its own verify job, or validate-verify-reuse
    accepting a completed verify.yml run of the same commit (then its own verify job is skipped).
    Anything else, including both skipped or either failed, is not verified.
    """
    if jobs.get('build-aab') != 'success':
        return False
    own, reused = jobs.get('verify / verify'), jobs.get('validate-verify-reuse')
    if own == 'success':
        return reused in (None, 'skipped')
    return own in (None, 'skipped') and reused == 'success'


def mapping_path(root):
    files = list(root.rglob('aab/mapping.txt'))
    if len(files) != 1:
        raise ValueError('one verified mapping file required')
    return files[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory', required=True, type=Path)
    parser.add_argument('--profile', choices=sorted(PROFILES), default='staging-internal')
    parser.add_argument('--aab', required=False, default=None, type=Path,
                        help='Separate AAB file (mapping-excluded -aab artifact). Omit only for legacy same-dist layout.')
    parser.add_argument('--version-code', required=True, type=int)
    parser.add_argument('--source-run', required=True, type=int)
    parser.add_argument('--validate-only', action='store_true')
    parser.add_argument('--upload-mapping', action='store_true')
    parser.add_argument('--automatic-internal', action='store_true', help='Explicitly approved internal automatic mode; omit review query parameter')
    args = parser.parse_args()
    profile = PROFILES[args.profile]
    meta, aab, digest = artifact(args.directory, args.version_code, args.aab, args.profile)
    verify_b18_isolation(aab, expected=digest)
    print(json.dumps({'version_code': args.version_code, 'aab_sha256': digest, 'source_commit': meta['commit']}))
    if args.validate_only:
        return
    import requests
    from google.oauth2 import service_account
    from google.auth.transport.requests import Request
    github = {'Authorization': 'Bearer ' + os.environ['GH_TOKEN'], 'Accept': 'application/vnd.github+json'}
    r = requests.get(f'https://api.github.com/repos/{REPO}/actions/runs/{args.source_run}', headers=github, timeout=60)
    r.raise_for_status()
    source = r.json()
    if source['head_sha'] != meta['commit'] or source['head_branch'] not in policy.upload_branches(args.profile):
        raise ValueError('source run identity mismatch')
    r = requests.get(f'https://api.github.com/repos/{REPO}/actions/runs/{args.source_run}/jobs?per_page=100', headers=github, timeout=60)
    r.raise_for_status()
    jobs = {j['name']: j['conclusion'] for j in r.json()['jobs']}
    if not source_verified(jobs):
        raise ValueError('source build and verification must have succeeded')
    creds = service_account.Credentials.from_service_account_info(
        json.loads(os.environ['SA_JSON']), scopes=['https://www.googleapis.com/auth/androidpublisher'])
    creds.refresh(Request())
    headers = {'Authorization': 'Bearer ' + creds.token}
    base = f'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PKG}'

    def call(method, url, body=None):
        for attempt in range(4):
            response = requests.request(method, url, headers=headers, json=body, timeout=60)
            if method != 'GET' or response.status_code not in (429, 500, 502, 503, 504) or attempt == 3:
                response.raise_for_status()
                return response.json() if response.content else {}
            time.sleep(2 ** (attempt + 1))
        raise RuntimeError('request exhausted')

    edit = call('POST', base + '/edits')['id']
    committed = False
    try:
        endpoint = f'{base}/edits/{edit}'
        guarded_before = {track: call('GET', endpoint + '/tracks/' + track) for track in ('production', 'alpha')}
        bundles = call('GET', endpoint + '/bundles').get('bundles', [])
        existing = next((b for b in bundles if int(b['versionCode']) == args.version_code), None)
        if existing:
            if existing.get('sha256', '').lower() != digest:
                raise ValueError('existing Play bundle differs from verified artifact')
            print('Verified existing bundle reused; no new AAB upload.')
        else:
            upload = f'https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/{PKG}/edits/{edit}/bundles?uploadType=media'
            with aab.open('rb') as stream:
                response = requests.post(upload, headers={**headers, 'Content-Type': 'application/octet-stream'}, data=stream, timeout=600)
            response.raise_for_status()
            uploaded = response.json()
            if int(uploaded['versionCode']) != args.version_code or uploaded.get('sha256', '').lower() != digest:
                raise ValueError('uploaded bundle identity mismatch')
            print('Original signed CI artifact uploaded with its original versionCode.')
        if args.upload_mapping:
            mapping = mapping_path(args.directory)
            expected_mapping = meta['outputs']['aab']['files']['mapping.txt']
            if hashlib.sha256(mapping.read_bytes()).hexdigest() != expected_mapping:
                raise ValueError('mapping digest mismatch')
            # Official edits.deobfuscationfiles.upload media endpoint.
            upload_mapping = f'https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/{PKG}/edits/{edit}/apks/{args.version_code}/deobfuscationFiles/proguard?uploadType=media'
            with mapping.open('rb') as stream:
                response = requests.post(upload_mapping, headers={**headers, 'Content-Type': 'application/octet-stream'}, data=stream, timeout=120)
            response.raise_for_status()
        call('PUT', endpoint + '/tracks/internal', {'track': 'internal', 'releases': [{
            'name': f"{policy.version_name(args.profile)} ({args.version_code}) {profile['release_suffix']}", 'versionCodes': [str(args.version_code)], 'status': 'completed',
            'releaseNotes': [{'language': 'ko-KR', 'text': profile['note']}],
        }]})
        review_query = '' if args.automatic_internal else '?changesNotSentForReview=true'
        call('POST', endpoint + ':commit' + review_query)
        committed = True
        print('Internal edit committed; review parameter=' + ('omitted (approved automatic internal)' if args.automatic_internal else 'true') + '; Console button was not used.')
    finally:
        if not committed:
            requests.delete(f'{base}/edits/{edit}', headers=headers, timeout=60)

    inspect = call('POST', base + '/edits')['id']
    try:
        endpoint = f'{base}/edits/{inspect}'
        internal = call('GET', endpoint + '/tracks/internal')
        guarded_after = {track: call('GET', endpoint + '/tracks/' + track) for track in ('production', 'alpha')}
        unchanged = {track: guarded_after[track] == guarded_before[track] for track in guarded_before}
        summary = {'version_code': args.version_code, 'internal_releases': [
            {k: row.get(k) for k in ('name', 'versionCodes', 'status')} for row in internal.get('releases', [])
        ], 'production_unchanged': unchanged['production'], 'alpha_unchanged': unchanged['alpha'],
            'changes_not_sent_for_review': not args.automatic_internal,
            'commit_review_parameter': 'omitted' if args.automatic_internal else 'true',
            'tester_installability': 'not_proven_by_track_status', 'console_review_submitted': False}
        # Current Play API exposes lifecycle separately from the edit track status.
        summary['release_lifecycle'] = {}
        for track in ('internal', 'alpha', 'production'):
            lifecycle = requests.get(f'{base}/tracks/{track}/releases', headers=headers, timeout=60)
            record = {'http_status': lifecycle.status_code}
            if lifecycle.ok:
                record['releases'] = [{k: row.get(k) for k in ('releaseName', 'track', 'releaseLifecycleState', 'activeArtifacts')}
                                      for row in lifecycle.json().get('releases', [])]
            summary['release_lifecycle'][track] = record
        current = [row for row in summary['release_lifecycle']['internal'].get('releases', [])
                   if any(int(a.get('versionCode', -1)) == args.version_code for a in (row.get('activeArtifacts') or []))]
        states = [row.get('releaseLifecycleState') for row in current]
        if 'RELEASE_LIFECYCLE_STATE_PUBLISHED' in states:
            summary['tester_installability'] = 'api_published_on_internal'
        elif 'RELEASE_LIFECYCLE_STATE_NOT_SENT_FOR_REVIEW' in states:
            summary['tester_installability'] = 'console_review_submission_required'
        summary['version_lifecycle_states'] = states
        generated = requests.get(f'{base}/generatedApks/{args.version_code}', headers=headers, timeout=60)
        summary['generated_apks_http'] = generated.status_code
        if generated.ok:
            summary['play_certificate_sha256'] = sorted({g['certificateSha256Hash'] for g in generated.json().get('generatedApks', []) if g.get('certificateSha256Hash')})
        Path('internal-recovery-result.json').write_text(json.dumps(summary, ensure_ascii=False, indent=2) + '\n')
        print(json.dumps(summary, ensure_ascii=False))
        if not all(unchanged.values()):
            raise RuntimeError('Other track state changed; evidence saved, no rollback or further writes attempted')
    finally:
        call('DELETE', f'{base}/edits/{inspect}')


if __name__ == '__main__':
    main()
