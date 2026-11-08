#!/usr/bin/env python3
"""Overlay ONLY an owned build worktree. Shipping entry/manifests stay unchanged."""
import argparse
from pathlib import Path
import shutil
p = argparse.ArgumentParser()
p.add_argument('build_worktree', type=Path)
a = p.parse_args()
root = a.build_worktree.resolve()
assert root.name.startswith('build-filestore-'), 'owned build worktree required'
assert (root / '.git').is_file(), 'separate git worktree required'
here = Path(__file__).resolve().parent
entry = root / 'lib/staging_main.dart'
s = entry.read_text()
assert 'file_storage_c5_probe.dart' not in s, 'already overlaid'
probe_entry=root/'lib/staging/file_storage_c5_probe.dart'
shutil.copy2(here/'probe.dart',probe_entry)
s = "import 'staging/file_storage_c5_probe.dart' as storage_c5_probe;\n" + s
s = s.replace('Future<void> main() async {', 'Future<void> main() async {\n  await storage_c5_probe.main();\n  return;\n}\n\nFuture<void> unusedStandardMain() async {', 1)
entry.write_text(s)
target = root/'android/app/src/staging/kotlin/com/fentanest/mysafetyreport'
target.mkdir(parents=True, exist_ok=True)
shutil.copy2(here/'FileStorageC5ProbeActivity.kt', target)
manifest = root/'android/app/src/staging/AndroidManifest.xml'
s = manifest.read_text().replace('    </application>', '        <activity android:name=".FileStorageC5ProbeActivity" android:exported="true" />\n    </application>')
manifest.write_text(s)
print('Probe overlay prepared; build ONLY staging with SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport.v3stagingprobe')
