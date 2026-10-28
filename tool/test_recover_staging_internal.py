"""Offline artifact guards; no Play credentials or requests."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from recover_staging_internal import artifact


class ArtifactGuards(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'aab').mkdir()
        self.aab = self.root / 'aab/mysafetyreport.aab'
        self.aab.write_bytes(b'synthetic CI artifact')
        (self.root / 'build-profile.txt').write_text('staging\n')
        self.meta = {'version': '2.7.0+192', 'signing': 'release',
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


if __name__ == '__main__':
    unittest.main()
