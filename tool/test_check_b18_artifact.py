"""Exercise the deployment gate on local synthetic APK/AAB containers."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

if __package__:
    from . import check_b18_artifact as gate
else:
    import check_b18_artifact as gate


class ArtifactTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='b18-artifact-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.aapt2 = Path(gate.sdk_aapt2()).resolve()
        sdk = Path(os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT')
                   or self.aapt2.parents[2])
        android_jars = sorted(
            (p for p in (sdk / 'platforms').glob('android-*/android.jar')
             if p.parent.name.removeprefix('android-').isdigit()),
            key=lambda p: int(p.parent.name.removeprefix('android-')),
        )
        self.assertTrue(android_jars, 'Android SDK platform android.jar required')
        self.android_jar = android_jars[-1]

    def manifest(self, package, application, *, proto, permissions=''):
        source = self.root / 'AndroidManifest.xml'
        source.write_text(
            f'<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{package}">'
            f'{permissions}<application>{application}</application></manifest>'
        )
        apk = self.root / 'manifest.apk'
        subprocess.run(
            [self.aapt2, 'link', *(['--proto-format'] if proto else []), '-I', self.android_jar,
             '--manifest', source, '-o', apk],
            check=True, capture_output=True,
        )
        with zipfile.ZipFile(apk) as archive:
            return archive.read('AndroidManifest.xml')

    def artifact(self, filename, members):
        path = self.root / filename
        with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            for name, data in members.items():
                archive.writestr(name, data)
        return path

    def test_standard_archives_and_independent_contamination(self):
        for proto in (False, True):
            with self.subTest(format='AAB' if proto else 'APK'):
                filename = 'artifact.aab' if proto else 'artifact.apk'
                prefix = 'base/' if proto else ''
                manifest = prefix + ('manifest/' if proto else '') + 'AndroidManifest.xml'
                dex_dir = prefix + ('dex/' if proto else '')
                dex = dex_dir + 'classes2.dex'
                dart = prefix + 'lib/arm64-v8a/libapp.so'
                asset = prefix + 'assets/ordinary.bin'
                entries = {
                    manifest: self.manifest(gate.PRODUCT_PACKAGE, '', proto=proto),
                    dex_dir + 'classes.dex': b'ordinary dex',
                    dex: b'another dex',
                    dart: b'ordinary arm64 AOT',
                    prefix + 'lib/x86_64/libapp.so': b'ordinary x64 AOT',
                    asset: b'ordinary asset',
                }
                path = self.artifact(filename, entries)
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                self.assertEqual(gate.inspect(path, expected=digest), digest)
                contaminated_manifest = self.manifest(
                    gate.PRODUCT_PACKAGE,
                    f'<activity android:name="{gate.B18_ACTIVITY}" android:exported="false"/>',
                    proto=proto,
                )
                for kind, member, content in (
                    ('Dart AOT', dart, gate.DART_MARKER),
                    ('DEX', dex, gate.NATIVE_MARKERS[0]),
                    ('DEX', dex, b'B18Harness'),
                    ('Manifest', manifest, contaminated_manifest),
                    ('asset', asset, gate.DART_MARKER),
                ):
                    with self.subTest(kind=kind):
                        # A clean container is the base of each mutation.
                        path = self.artifact(filename, entries | {member: content})
                        with self.assertRaisesRegex(ValueError, f'B18 {kind} contamination'):
                            gate.inspect(path)
                        with self.assertRaisesRegex(ValueError, 'SHA-256 differs'):
                            gate.inspect(path, expected=digest)

    def test_download_exports_only_the_checked_path_and_build_digest(self):
        entries = {
            'base/manifest/AndroidManifest.xml': self.manifest(gate.PRODUCT_PACKAGE, '', proto=True),
            'base/dex/classes.dex': b'ordinary dex',
            'base/lib/arm64-v8a/libapp.so': b'ordinary AOT',
        }
        path = self.artifact('mysafetyreport.aab', entries)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        records = self.root / 'metadata'
        records.mkdir()
        (records / 'build-meta.json').write_text(json.dumps({
            'outputs': {'aab': {'files': {path.name: digest}}},
        }))
        output = self.root / 'github-output'
        command = [sys.executable, '-B', gate.__file__, '--release', path,
                   '--build-record', records, '--github-output', output]
        subprocess.run(command, check=True, capture_output=True)
        self.assertEqual(output.read_text(), f'aab={path}\naab_sha256={digest}\n')
        output.unlink()
        self.artifact(path.name, entries | {'base/assets/ordinary.txt': b'changed after build'})
        failed = subprocess.run(command, check=False, capture_output=True, text=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn('SHA-256 differs', failed.stderr)
        self.assertFalse(output.exists())

    def test_aab_feature_module_is_decoded(self):
        base = self.manifest(gate.PRODUCT_PACKAGE, '', proto=True)
        feature = self.manifest(
            gate.PRODUCT_PACKAGE,
            f'<receiver android:name="{gate.B18_ACTIVITY}" android:exported="false"/>',
            proto=True,
        )
        path = self.artifact('modules.aab', {
            'base/manifest/AndroidManifest.xml': base,
            'base/dex/classes.dex': b'ordinary dex',
            'base/lib/arm64-v8a/libapp.so': b'ordinary AOT',
            'feature/manifest/AndroidManifest.xml': feature,
            'feature/assets/example.txt': b'ordinary asset',
        })
        with self.assertRaisesRegex(ValueError, 'B18 Manifest contamination: feature/'):
            gate.inspect(path)

    def test_fixture_rejects_network_and_external_entries(self):
        launcher = (
            f'<activity android:name="{gate.B18_ACTIVITY}" android:exported="true">'
            '<intent-filter><action android:name="android.intent.action.MAIN"/>'
            '<category android:name="android.intent.category.LAUNCHER"/></intent-filter></activity>'
        )
        initializer = (
            '<provider android:name="androidx.startup.InitializationProvider" '
            f'android:authorities="{gate.B18_PACKAGE}.androidx-startup" android:exported="false">'
            '<meta-data android:name="androidx.work.WorkManagerInitializer" android:value="androidx.startup"/>'
            '</provider>'
        )
        entries = {
            'classes.dex': b' '.join(gate.NATIVE_MARKERS),
            'assets/flutter_assets/kernel_blob.bin': b' '.join(
                (gate.DART_MARKER, gate.DART_STAGE_TWO_MARKER, gate.DART_STAGE_THREE_MARKER)
            ),
        }
        for extra, permissions, failure in (
            (initializer, '', None),
            (initializer, '<uses-permission android:name="android.permission.INTERNET"/>', 'INTERNET'),
            ('', '', 'exactly one Startup provider'),
            (initializer + '<provider android:name=".Other" android:authorities="wrong"/>', '', 'provider'),
            (initializer.replace('androidx.startup.InitializationProvider', '.Other'), '', 'provider'),
            (initializer.replace('.androidx-startup', '.wrong'), '', 'provider'),
            (initializer.replace('exported="false"', 'exported="true"'), '', 'provider'),
            (initializer.replace('exported="false"', 'exported="false" android:grantUriPermissions="true"'), '', 'provider'),
            (initializer.replace('androidx.work.WorkManagerInitializer', '.OtherInitializer'), '', 'initializer'),
            (initializer.replace('</provider>', '<meta-data android:name=".Other" android:value="x"/></provider>'),
             '', 'unexpected children'),
            (initializer + '<activity android:name=".OAuth" android:exported="true"/>', '', 'single launcher'),
            (initializer + '<service android:name=".Worker" android:exported="false"/>', '', 'service'),
        ):
            with self.subTest(failure=failure):
                manifest = self.manifest(gate.B18_PACKAGE, launcher + extra, proto=False,
                                         permissions=permissions)
                apk = self.artifact('fixture.apk', entries | {'AndroidManifest.xml': manifest})
                if failure:
                    with self.assertRaisesRegex(ValueError, failure):
                        gate.inspect(apk, fixture=True)
                else:
                    self.assertEqual(gate.inspect(apk, fixture=True), hashlib.sha256(apk.read_bytes()).hexdigest())
                    for name, data in (
                        ('classes.dex', b' '.join(m for m in gate.NATIVE_MARKERS if m != b'SR_B18_CUT')),
                        ('assets/flutter_assets/kernel_blob.bin', gate.DART_MARKER),
                    ):
                        incomplete = self.artifact('incomplete.apk', entries | {
                            'AndroidManifest.xml': manifest, name: data,
                        })
                        with self.assertRaisesRegex(ValueError, 'case marker is absent'):
                            gate.inspect(incomplete, fixture=True)


if __name__ == '__main__':
    unittest.main()
