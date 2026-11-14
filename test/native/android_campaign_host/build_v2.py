"""Linux/macOS JSON-lines v2 host. Real Kotlin protocol + JDBC SQLite, not JNI/Flutter."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import urllib.request

ROOT = Path(__file__).resolve().parents[3]
OUT = Path(os.environ.get('CAMPAIGN_HOST_OUT', str(ROOT / '.agent-runs/control-v2-host')))
OUT.mkdir(parents=True, exist_ok=True)
manifest = json.loads(Path(__file__).with_name('toolchain.json').read_text())
for name, item in manifest.items():
    if not name.endswith('.jar'):
        continue
    dest = OUT / name
    if not dest.exists():
        candidates = [ROOT / '.agent-runs/control-v2-host' / name, ROOT / '.agent-runs/control-capacity-v275' / name]
        candidates.extend((Path.home() / '.gradle/caches/modules-2/files-2.1').glob('**/' + item['url'].rsplit('/', 1)[1]))
        cached = next((p for p in candidates if p.is_file() and hashlib.sha256(p.read_bytes()).hexdigest() == item['sha256']), None)
        if cached:
            shutil.copyfile(cached, dest)
        else:
            with urllib.request.urlopen(item['url'], timeout=30) as response:
                dest.write_bytes(response.read())
    assert hashlib.sha256(dest.read_bytes()).hexdigest() == item['sha256'], name
java = str(Path(os.environ['JAVA_HOME']) / 'bin/java') if os.environ.get('JAVA_HOME') else shutil.which('java')
assert java, 'Java17+ required'
cp = os.pathsep.join(str(OUT / name) for name in manifest if name.endswith('.jar'))
native = Path(os.environ.get('CAMPAIGN_NATIVE_SOURCE', str(ROOT / 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation')))
here = Path(__file__).parent
sources = [here / n for n in ['ContentValues.kt', 'Cursor.kt', 'SQLiteDatabase.kt', 'V2Main.kt', 'V2LongRun.kt', 'BarrierMutationMain.kt']]
sources.extend(native / n for n in ['CampaignLedger.kt', 'CampaignInput.kt', 'CampaignControlV2.kt', 'CampaignControlV2Input.kt', 'NativeCompletionSession.kt'])
sources.append(ROOT / 'packages/community_attestation/android/src/test/kotlin/com/fentanest/community_attestation/CampaignV2GoldenDriver.kt')
sources.append(ROOT / 'packages/community_attestation/android/src/test/kotlin/com/fentanest/community_attestation/BarrierNativeGoldenDriver.kt')
jar = OUT / 'control-v2-host.jar'
subprocess.run([java, '-XX:ActiveProcessorCount=2', '-Xmx512m', '-cp', cp, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
    '-no-stdlib', '-no-reflect', '-jvm-target', '17', '-classpath', cp, '-d', str(jar), *map(str, sources)], check=True)
launcher = OUT / 'campaign-v2-host'
launcher.write_text('#!/bin/sh\nexec ' + shlex.join([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-Dcampaign.control.vectors=' + str(ROOT / 'contracts/campaign-control-v2/golden-transitions.json'), '-cp', str(jar) + os.pathsep + cp,
    'com.fentanest.community_attestation.CampaignV2Host']) + ' "$@"\n')
launcher.chmod(0o755)
long_run = OUT / 'campaign-v2-long-run'
long_run.write_text('#!/bin/sh\nexec ' + shlex.join([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-Dcampaign.control.vectors=' + str(ROOT / 'contracts/campaign-control-v2/golden-transitions.json'), '-cp', str(jar) + os.pathsep + cp,
    'com.fentanest.community_attestation.CampaignV2LongRun']) + ' "$@"\n')
long_run.chmod(0o755)
print(launcher)
