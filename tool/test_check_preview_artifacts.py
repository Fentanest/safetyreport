"""tool/check_staging_artifacts.py --preview on synthetic archives; no build, no network.

D291 preview = release code + staging community server. The check must refuse an artifact that carries any
staging-only part (synthetic seed marker, staging native classes, StagingApplication/storage namespace in the
manifest), lacks the staging origin, or contains the production community origin anywhere.
"""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / 'tool/check_staging_artifacts.py'
PROD = 'https://production.invalid'


def build(path, libapp=b'code v3-staging.worklazy.net code', dex=b'Lcom/fentanest/mysafetyreport/SafetyReportApplication;',
          manifest=b'com.fentanest.mysafetyreport.SafetyReportApplication', extra=None):
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('base/lib/arm64-v8a/libapp.so', libapp)
        z.writestr('base/dex/classes.dex', dex)
        z.writestr('base/manifest/AndroidManifest.xml', manifest)
        for name, data in (extra or {}).items():
            z.writestr(name, data)
    return path


class PreviewArtifactCheck(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)

    def run_check(self, artifact, *extra):
        return subprocess.run([sys.executable, str(CHECK), '--preview', str(artifact), *extra],
                              capture_output=True, text=True, timeout=60)

    def test_clean_preview_passes(self):
        r = self.run_check(build(self.dir / 'ok.aab'), '--forbid-origin', PROD)
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertIn('production community server absent', r.stdout)

    def test_forbid_origin_is_required(self):
        r = self.run_check(build(self.dir / 'ok.aab'))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('--forbid-origin', r.stderr)

    def test_each_staging_part_or_wrong_server_is_refused(self):
        cases = {
            'no-staging-origin': dict(libapp=b'code only'),
            'seed-marker': dict(libapp=b'v3-staging.worklazy.net STAGING_SYNTHETIC_REPORTS_ONLY_V1'),
            'b9-marker': dict(libapp=b'v3-staging.worklazy.net STAGING_B9_LEGACY_REJECT_V1'),
            'staging-class': dict(dex=b'Lcom/fentanest/mysafetyreport/StagingStorageContext;'),
            'staging-app-manifest': dict(manifest=b'.StagingApplication'),
            'storage-namespace-utf16': dict(manifest='sr.storage.namespace'.encode('utf-16-le')),
            'production-origin-in-code': dict(libapp=b'v3-staging.worklazy.net production.invalid'),
            'production-origin-in-asset': dict(extra={'base/assets/flutter_assets/x.json': b'https://production.invalid/x'}),
        }
        for name, kwargs in cases.items():
            r = self.run_check(build(self.dir / f'{name}.aab', **kwargs), '--forbid-origin', PROD)
            self.assertNotEqual(r.returncode, 0, msg=name)

    def test_debug_kernel_without_aot_is_refused(self):
        path = self.dir / 'kernel.aab'
        with zipfile.ZipFile(path, 'w') as z:
            z.writestr('base/assets/flutter_assets/kernel_blob.bin', b'v3-staging.worklazy.net')
            z.writestr('base/manifest/AndroidManifest.xml', b'x')
        r = self.run_check(path, '--forbid-origin', PROD)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('AOT release artifact required', r.stderr)


if __name__ == '__main__':
    unittest.main()
