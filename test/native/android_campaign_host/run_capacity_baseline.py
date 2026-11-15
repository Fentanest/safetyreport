"""v2.7.5 defect baseline: unchanged native source + JDBC SQLite on Linux/macOS.
Not an Android/JNI/lifecycle/device run. Downloads use the existing pinned manifest.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.request

root = Path(__file__).resolve().parents[3]
out = root / '.agent-runs/control-capacity-v275'
out.mkdir(parents=True, exist_ok=True)
manifest = json.loads(Path(__file__).with_name('toolchain.json').read_text())
for name, item in manifest.items():
    if not name.endswith('.jar'):  # Use the installed Java17+, never download a macOS JDK on Linux.
        continue
    dest = out / name
    if not dest.exists():
        cached = Path.home() / '.gradle/caches/modules-2/files-2.1'
        matches = list(cached.glob('**/' + item['url'].rsplit('/', 1)[1]))
        match = next((p for p in matches if hashlib.sha256(p.read_bytes()).hexdigest() == item['sha256']), None)
        if match:
            shutil.copyfile(match, dest)
        else:
            with urllib.request.urlopen(item['url'], timeout=30) as source:
                dest.write_bytes(source.read())
    assert hashlib.sha256(dest.read_bytes()).hexdigest() == item['sha256'], name
cp = os.pathsep.join(str(out / name) for name in manifest if name.endswith('.jar'))
java = shutil.which('java')
assert java, 'Java17+ required'
native = root / 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation'
# Pin the defect baseline to the implementation's starting commit. Future v2 code
# must not silently change the source on which the v1 defect assertions run.
source_dir = out / 'v275-source'
source_dir.mkdir(exist_ok=True)
sources = [str(Path(__file__).parent / n) for n in ['ContentValues.kt', 'Cursor.kt', 'SQLiteDatabase.kt', 'CapacityBaseline.kt']]
for name in ['CampaignLedger.kt', 'CampaignInput.kt']:
    target = source_dir / name
    relative = 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/' + name
    target.write_bytes(subprocess.check_output(['git', '-C', str(root), 'show', 'bd6f0755cefc09e93aa8840af7f839cbdbb30fbf:' + relative]))
    sources.append(str(target))
jar = out / 'capacity-baseline.jar'
subprocess.run([java, '-XX:ActiveProcessorCount=2', '-Xmx512m', '-cp', cp,
    'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib', '-no-reflect',
    '-jvm-target', '17', '-classpath', cp, '-d', str(jar), *sources], check=True)
with tempfile.TemporaryDirectory(prefix='control-v275-') as tmp:
    subprocess.run([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-cp', str(jar) + os.pathsep + cp,
        'com.fentanest.community_attestation.CapacityBaseline', tmp], check=True)
