"""Offline artifact guards; no Play credentials or requests."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import staging_internal_policy as policy
from recover_staging_internal import artifact, mapping_path, source_verified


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


if __name__ == '__main__':
    unittest.main()
