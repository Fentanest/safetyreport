"""Offline artifact guards; no Play credentials or requests."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import sys

import staging_internal_policy as policy
from recover_staging_internal import artifact, mapping_path, source_verified
import recover_staging_internal as recovery
from recover_staging_internal import (
    HttpStageError,
    extract_safe_http_error,
    raise_for_http_error,
)


class ArtifactGuards(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'aab').mkdir()
        self.aab = self.root / 'aab/mysafetyreport.aab'
        self.aab.write_bytes(b'synthetic CI artifact')
        (self.root / 'build-profile.txt').write_text('staging\n')
        self.meta = {'version': policy.version_name() + '+192', 'signing': 'release',
                     'outputs': {'aab': {'signing_cert': 'synthetic public certificate',
                                        'files': {'mysafetyreport.aab': hashlib.sha256(self.aab.read_bytes()).hexdigest()}}}}
        self.save()

    def save(self):
        (self.root / 'build-meta.json').write_text(json.dumps(self.meta))

    def test_exact_artifact(self):
        _, path, digest = artifact(self.root, 192)
        self.assertEqual(path, self.aab)
        self.assertEqual(digest, hashlib.sha256(self.aab.read_bytes()).hexdigest())

    def test_changed_bytes_rejected(self):
        self.aab.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            artifact(self.root, 192)

    def test_production_profile_rejected(self):
        (self.root / 'build-profile.txt').write_text('production')
        with self.assertRaisesRegex(ValueError, 'staging'):
            artifact(self.root, 192)

    def test_version_and_debug_signing_rejected(self):
        with self.assertRaisesRegex(ValueError, 'version'):
            artifact(self.root, 193)
        self.meta['outputs']['aab']['signing_cert'] = 'CN=Android Debug'
        self.save()
        with self.assertRaisesRegex(ValueError, 'debug signing'):
            artifact(self.root, 192)

    def test_mapping_without_aab_with_separate_aab_path(self):
        # main 3758c2a7 이후 mapping artifact에는 AAB가 없다. 별도 -aab 경로로 성공해야 한다.
        mapping_root = self.root / 'mapping-only'
        (mapping_root / 'aab').mkdir(parents=True)
        (mapping_root / 'build-profile.txt').write_text('staging\n')
        (mapping_root / 'build-meta.json').write_text(json.dumps(self.meta))
        (mapping_root / 'aab/mapping.txt').write_bytes(b'synthetic mapping')
        separate = self.root / 'separate.aab'
        separate.write_bytes(self.aab.read_bytes())
        _, path, digest = artifact(mapping_root, 192, separate)
        self.assertEqual(path, separate)
        self.assertEqual(digest, hashlib.sha256(separate.read_bytes()).hexdigest())
        self.assertEqual(mapping_path(mapping_root), mapping_root / 'aab/mapping.txt')

    def test_separate_aab_digest_mismatch_rejected(self):
        mapping_root = self.root / 'mapping-only-bad'
        (mapping_root / 'aab').mkdir(parents=True)
        (mapping_root / 'build-profile.txt').write_text('staging\n')
        (mapping_root / 'build-meta.json').write_text(json.dumps(self.meta))
        bad = self.root / 'bad.aab'
        bad.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'digest'):
            artifact(mapping_root, 192, bad)



class PreviewArtifactGuards(unittest.TestCase):
    """D291 preview-internal: only a build-profile.txt 'preview' artifact of the preview versionName is accepted,
    and the staging-internal default still refuses it (the two profiles never accept each other's artifact)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'aab').mkdir()
        self.aab = self.root / 'aab/mysafetyreport.aab'
        self.aab.write_bytes(b'synthetic preview artifact')
        (self.root / 'build-profile.txt').write_text('preview\n')
        self.meta = {'version': policy.version_name('preview-internal') + '+220', 'signing': 'release',
                     'outputs': {'aab': {'signing_cert': 'synthetic public certificate',
                                        'files': {'mysafetyreport.aab': hashlib.sha256(self.aab.read_bytes()).hexdigest()}}}}
        self.save()

    def save(self):
        (self.root / 'build-meta.json').write_text(json.dumps(self.meta))

    def test_preview_artifact_accepted_only_under_preview_profile(self):
        _, path, _ = artifact(self.root, 220, profile='preview-internal')
        self.assertEqual(path, self.aab)
        with self.assertRaisesRegex(ValueError, 'artifact version/signing mismatch'):
            artifact(self.root, 220)
        self.meta['version'] = policy.version_name() + '+220'
        self.save()
        # A matching version still cannot substitute for the selected profile.
        with self.assertRaisesRegex(ValueError, 'only staging artifacts'):
            artifact(self.root, 220)

    def test_preview_rejects_the_previous_version_name(self):
        self.meta['version'] = '2.7.6+220'
        self.save()
        with self.assertRaisesRegex(ValueError, 'artifact version/signing mismatch'):
            artifact(self.root, 220, profile='preview-internal')

    def test_staging_and_production_artifacts_rejected_under_preview_profile(self):
        for other in ('staging', 'production'):
            (self.root / 'build-profile.txt').write_text(other + '\n')
            with self.assertRaisesRegex(ValueError, 'only preview artifacts'):
                artifact(self.root, 220, profile='preview-internal')


class UploadPolicy(unittest.TestCase):
    """tool/staging_internal_policy.json is the one definition the workflow and this script read."""

    def test_only_listed_branches_upload(self):
        self.assertEqual(policy.upload_branches(), ['hotfix/2.7.x-ledger-dart'])
        self.assertTrue(policy.ref_allowed('refs/heads/hotfix/2.7.x-ledger-dart'))
        for ref in ('refs/heads/main', 'refs/heads/feat/2.7.0', 'refs/heads/dev', 'refs/tags/v2.7.6',
                    'refs/heads/hotfix/2.7.x-ledger-dart-copy'):
            self.assertFalse(policy.ref_allowed(ref), ref)
        self.assertEqual(policy.main(['--check-ref', 'refs/heads/main']), 1)
        self.assertEqual(policy.main(['--check-ref', 'refs/heads/hotfix/2.7.x-ledger-dart']), 0)

    def test_preview_policy_is_its_own_file_with_the_same_guard(self):
        self.assertEqual(policy.upload_branches('preview-internal'), ['hotfix/2.7.7-kakao-link'])
        self.assertEqual(policy.version_name('preview-internal'), '2.7.7')
        self.assertEqual(policy.POLICIES['preview-internal'].name, 'preview_internal_policy.json')
        for ref in ('refs/heads/hotfix/2.7.x-ledger-dart', 'refs/heads/main', 'refs/heads/dev',
                    'refs/tags/v2.7.7', 'refs/heads/hotfix/2.7.7-kakao-link-copy'):
            self.assertFalse(policy.ref_allowed(ref, 'preview-internal'), ref)
        self.assertEqual(policy.main(['--profile', 'preview-internal', '--check-ref', 'refs/heads/main']), 1)
        self.assertEqual(policy.main(['--profile', 'preview-internal', '--check-ref',
                                      'refs/heads/hotfix/2.7.7-kakao-link']), 0)

class SourceRunVerification(unittest.TestCase):
    def test_own_verify_or_validated_reuse_only(self):
        ok = 'success'
        self.assertTrue(source_verified({'build-aab': ok, 'verify / verify': ok, 'validate-verify-reuse': 'skipped'}))
        self.assertTrue(source_verified({'build-aab': ok, 'verify / verify': ok}))
        self.assertTrue(source_verified({'build-aab': ok, 'verify': 'skipped', 'verify / verify': 'skipped',
                                         'validate-verify-reuse': ok}))
        self.assertTrue(source_verified({'build-aab': ok, 'verify': 'skipped', 'validate-verify-reuse': ok}))
        for jobs in [
            {'build-aab': ok, 'verify / verify': 'skipped', 'validate-verify-reuse': 'skipped'},
            {'build-aab': ok},
            {'build-aab': ok, 'verify / verify': 'failure', 'validate-verify-reuse': ok},
            {'build-aab': ok, 'verify / verify': ok, 'validate-verify-reuse': 'failure'},
            {'build-aab': ok, 'verify / verify': 'cancelled', 'validate-verify-reuse': 'skipped'},
            {'build-aab': ok, 'verify / verify': 'skipped', 'validate-verify-reuse': 'failure'},
            {'build-aab': 'failure', 'verify / verify': ok},
            {'build-aab': 'skipped', 'validate-verify-reuse': ok},
        ]:
            self.assertFalse(source_verified(jobs), jobs)


SECRET = 'SECRET_TOKEN_XYZ'


class FakeResponse:
    def __init__(self, status=200, payload=None, text=None, headers=None):
        self.status_code = status
        self._payload = payload
        self.text = text if text is not None else (json.dumps(payload) if payload is not None else '')
        self.content = self.text.encode('utf-8')
        self.headers = headers or {}

    def json(self):
        if self._payload is None:
            raise ValueError('not json')
        return self._payload


class FakeRequests:
    """Record calls and answer them from route predicates (method, url) -> FakeResponse."""

    def __init__(self, route):
        self.route = route
        self.calls = []

    def _call(self, method, url, headers=None, body=None, data=None):
        self.calls.append({'method': method, 'url': url, 'headers': headers or {}, 'body': body, 'data': data})
        return self.route(method, url)

    def request(self, method, url, headers=None, json=None, timeout=None):
        return self._call(method, url, headers, json)

    def get(self, url, headers=None, timeout=None, **kwargs):
        return self._call('GET', url, headers)

    def post(self, url, headers=None, json=None, data=None, timeout=None):
        return self._call('POST', url, headers, json, data)

    def put(self, url, headers=None, json=None, timeout=None):
        return self._call('PUT', url, headers, json)

    def delete(self, url, headers=None, timeout=None):
        return self._call('DELETE', url, headers)


def _play_api_400():
    return FakeResponse(status=400, headers={'Authorization': 'Bearer ' + SECRET}, payload={
        'error': {
            'code': 400,
            'status': 'INVALID_ARGUMENT',
            'message': 'Changes are sent for review automatically.',
            'errors': [{'reason': 'invalid', 'domain': 'androidpublisher'}],
        },
    })


class SafeHttpErrors(unittest.TestCase):
    def test_play_400_fields_are_extracted_and_logged(self):
        response = _play_api_400()
        record = extract_safe_http_error('play_edit_commit', 'POST', response)
        self.assertEqual(record['stage'], 'play_edit_commit')
        self.assertEqual(record['method'], 'POST')
        self.assertEqual(record['http_status'], 400)
        self.assertEqual(record['error_code'], 400)
        self.assertEqual(record['error_status'], 'INVALID_ARGUMENT')
        self.assertEqual(record['error_message'], 'Changes are sent for review automatically.')
        self.assertEqual(record['error_reasons'], [{'reason': 'invalid', 'domain': 'androidpublisher'}])
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(HttpStageError) as raised:
                raise_for_http_error('play_edit_commit', 'POST', response)
        self.assertIn('"http_status": 400', stderr.getvalue())
        self.assertIn('INVALID_ARGUMENT', stderr.getvalue())
        self.assertNotIn(SECRET, stderr.getvalue() + str(raised.exception))

    def test_non_json_error_body_is_summarized_only(self):
        response = FakeResponse(status=400, text='<html>token ' + SECRET + '</html>',
                                headers={'Authorization': 'Bearer ' + SECRET})
        record = extract_safe_http_error('github_source_run', 'GET', response)
        self.assertEqual(record['error_message'], 'non_json_error_response')
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(HttpStageError):
                raise_for_http_error('github_source_run', 'GET', response)
        self.assertIn('non_json_error_response', stderr.getvalue())
        self.assertNotIn(SECRET, stderr.getvalue())

    def test_message_is_capped_and_control_characters_are_flattened(self):
        response = FakeResponse(status=400, payload={'error': {'message': ('bad\x00\n' + 'x' * 400)}})
        record = extract_safe_http_error('play_track_update', 'PUT', response)
        self.assertLessEqual(len(record['error_message']), 300)
        self.assertNotIn('\x00', record['error_message'])
        self.assertNotIn('\n', record['error_message'])

    def test_success_response_passes_through(self):
        response = FakeResponse(status=200, payload={'ok': True})
        self.assertIs(raise_for_http_error('play_edit_create', 'POST', response), response)


class AutomaticInternalCommit(unittest.TestCase):
    """--automatic-internal keeps the commit query away; without it the explicit review hold stays."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'aab').mkdir()
        self.aab = self.root / 'aab/mysafetyreport.aab'
        self.aab.write_bytes(b'synthetic CI artifact')
        self.digest = hashlib.sha256(self.aab.read_bytes()).hexdigest()
        (self.root / 'build-profile.txt').write_text('staging\n')
        meta = {
            'commit': 'abc123', 'version': policy.version_name() + '+192', 'signing': 'release',
            'outputs': {'aab': {'signing_cert': 'synthetic public certificate',
                                'files': {'mysafetyreport.aab': self.digest,
                                          'mapping.txt': hashlib.sha256(b'map').hexdigest()}}},
        }
        (self.root / 'build-meta.json').write_text(json.dumps(meta))
        (self.root / 'aab/mapping.txt').write_bytes(b'map')

    def _run(self, *extra):
        base = 'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/' + recovery.PKG
        state = {'edit': 0}
        guarded = {
            'production': [{'name': 'prod', 'versionCodes': ['300'], 'status': 'completed'}],
            'alpha': [{'name': 'alpha', 'versionCodes': ['299'], 'status': 'completed'}],
        }

        def route(method, url):
            if method == 'GET' and 'api.github.com/repos/' in url and url.endswith('/jobs?per_page=100'):
                return FakeResponse(payload={'jobs': [{'name': 'build-aab', 'conclusion': 'success'},
                                                     {'name': 'verify / verify', 'conclusion': 'success'}]})
            if method == 'GET' and 'api.github.com/repos/' in url:
                return FakeResponse(payload={'head_sha': 'abc123',
                                             'head_branch': policy.upload_branches()[0]})
            if method == 'POST' and url == base + '/edits':
                state['edit'] += 1
                return FakeResponse(payload={'id': f"edit-{state['edit']}"})
            if method == 'DELETE' and '/edits/' in url:
                return FakeResponse(payload={})
            if method == 'GET' and '/edits/' in url and '/tracks/' in url:
                track = url.rsplit('/', 1)[1]
                return FakeResponse(payload={'track': track, 'releases': guarded.get(track, [])})
            if method == 'GET' and url.endswith('/bundles'):
                return FakeResponse(payload={'bundles': []})
            if method == 'POST' and 'uploadType=media' in url and '/bundles' in url:
                return FakeResponse(payload={'versionCode': 192, 'sha256': self.digest})
            if method == 'POST' and 'uploadType=media' in url and 'deobfuscationFiles' in url:
                return FakeResponse(payload={})
            if method == 'PUT' and url.endswith('/tracks/internal'):
                return FakeResponse(payload={})
            if method == 'POST' and ':commit' in url:
                return FakeResponse(payload={})
            if method == 'GET' and '/tracks/' in url and url.endswith('/releases'):
                track = url.split('/tracks/')[1].split('/')[0]
                return FakeResponse(payload={'releases': [{
                    'releaseName': 'x', 'track': track,
                    'releaseLifecycleState': 'RELEASE_LIFECYCLE_STATE_PUBLISHED',
                    'activeArtifacts': [{'versionCode': '192'}],
                }]})
            if method == 'GET' and '/generatedApks/' in url:
                return FakeResponse(payload={'generatedApks': [{'certificateSha256Hash': 'CERT'}]})
            raise AssertionError(f'unrouted {method} {url}')

        fake = FakeRequests(route)
        creds = SimpleNamespace(token='dummy-token')
        argv = ['recover_staging_internal.py', '--directory', str(self.root), '--aab', str(self.aab),
                '--source-run', '123', '--version-code', '192', '--upload-mapping', *extra]
        with mock.patch.object(recovery, 'load_requests', return_value=fake), \
                mock.patch.object(recovery, 'load_credentials', return_value=creds), \
                mock.patch.object(recovery, 'verify_b18_isolation', return_value=None), \
                mock.patch.dict(os.environ, {'SA_JSON': '{}', 'GH_TOKEN': 'gh-token'}), \
                mock.patch.object(sys, 'argv', argv), \
                contextlib.chdir(self.root), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            recovery.main()
        return fake

    def test_automatic_commit_omits_the_review_query(self):
        fake = self._run('--automatic-internal')
        commits = [c['url'] for c in fake.calls if c['method'] == 'POST' and ':commit' in c['url']]
        self.assertEqual(len(commits), 1)
        self.assertTrue(commits[0].endswith(':commit'), commits[0])
        self.assertNotIn('changesNotSentForReview', commits[0])

    def test_manual_mode_keeps_the_review_hold(self):
        fake = self._run()
        commits = [c['url'] for c in fake.calls if c['method'] == 'POST' and ':commit' in c['url']]
        self.assertEqual(len(commits), 1)
        self.assertTrue(commits[0].endswith(':commit?changesNotSentForReview=true'), commits[0])

    def test_only_the_internal_track_is_written(self):
        fake = self._run('--automatic-internal')
        puts = [c for c in fake.calls if c['method'] == 'PUT']
        self.assertEqual(len(puts), 1)
        self.assertTrue(puts[0]['url'].endswith('/tracks/internal'))
        self.assertEqual(puts[0]['body']['track'], 'internal')
        summary = json.loads((self.root / 'internal-recovery-result.json').read_text())
        self.assertTrue(summary['production_unchanged'])
        self.assertTrue(summary['alpha_unchanged'])

    def test_http_400_is_reported_without_secrets(self):
        fake_error = FakeRequests(lambda method, url: _play_api_400())
        creds = SimpleNamespace(token='dummy-token')
        argv = ['recover_staging_internal.py', '--directory', str(self.root), '--aab', str(self.aab),
                '--source-run', '123', '--version-code', '192']
        stderr = io.StringIO()
        stdout = io.StringIO()
        with mock.patch.object(recovery, 'load_requests', return_value=fake_error), \
                mock.patch.object(recovery, 'load_credentials', return_value=creds), \
                mock.patch.object(recovery, 'verify_b18_isolation', return_value=None), \
                mock.patch.dict(os.environ, {'SA_JSON': '{}', 'GH_TOKEN': 'gh-token'}), \
                mock.patch.object(sys, 'argv', argv), \
                contextlib.chdir(self.root), \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            with self.assertRaises(HttpStageError) as raised:
                recovery.main()
        self.assertIn('http_status', stderr.getvalue())
        self.assertIn('INVALID_ARGUMENT', stderr.getvalue())
        self.assertNotIn(SECRET, stderr.getvalue() + stdout.getvalue() + str(raised.exception))


if __name__ == '__main__':
    unittest.main()
