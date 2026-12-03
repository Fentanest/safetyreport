"""Linux/macOS JSON-lines v2 host. Real Kotlin protocol + JDBC SQLite, not JNI/Flutter."""
import hashlib
import io
import json
import os
import platform
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[3]
OUT = Path(os.environ.get('CAMPAIGN_HOST_OUT', str(ROOT / '.agent-runs/control-v2-host')))
OUT.mkdir(parents=True, exist_ok=True)
manifest = json.loads(Path(__file__).with_name('toolchain.json').read_text())
gradle_home = Path(os.environ.get('GRADLE_USER_HOME') or Path.home() / '.gradle').expanduser()
gradle_cache = gradle_home / 'caches/modules-2/files-2.1'
for name, item in manifest.items():
    if not name.endswith('.jar'):
        continue
    dest = OUT / name
    if not dest.exists():
        candidates = [ROOT / '.agent-runs/control-v2-host' / name, ROOT / '.agent-runs/control-capacity-v275' / name]
        candidates.extend(gradle_cache.glob('**/' + item['url'].rsplit('/', 1)[1]))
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
inputs = json.loads((here / 'host-inputs.json').read_text())
source_prefix = 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/'
def input_file(name):
    return native / name[len(source_prefix):] if name.startswith(source_prefix) else ROOT / name
sources = [input_file(name) for name in inputs['kotlin']]
all_inputs = set(inputs['kotlin'] + inputs['metadata'])
for directory in inputs.get('additionalInputRoots', []):
    all_inputs.update(p.relative_to(ROOT).as_posix() for p in (ROOT / directory).rglob('*') if p.is_file() and p.suffix in {'.kt', '.java', '.c', '.h', '.xml', '.pem'})
fingerprints = {name: hashlib.sha256(input_file(name).read_bytes()).hexdigest() for name in sorted(all_inputs)}
def read_cached_host(path, key, source_manifest):
    try:
        with zipfile.ZipFile(path) as bundle:
            metadata = json.loads(bundle.read('build.json'))
            if metadata['key'] != key:
                return None
            contents = bundle.read('control-v2-host.jar')
        if hashlib.sha256(contents).hexdigest() != metadata['sha256']:
            return None
        with zipfile.ZipFile(io.BytesIO(contents)) as host:
            if json.loads(host.read('META-INF/campaign-host-sources.json')) != source_manifest:
                return None
        return contents
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile):
        return None


def save_cached_host(path, key, contents):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='v2-cache-', dir=path.parent) as temporary:
        pending = Path(temporary) / path.name
        with zipfile.ZipFile(pending, 'w') as bundle:
            bundle.writestr('build.json', json.dumps(dict(
                key=key, sha256=hashlib.sha256(contents).hexdigest())))
            bundle.writestr('control-v2-host.jar', contents)
        os.replace(pending, path)


jar = OUT / 'control-v2-host.jar'
source_manifest = dict(version=1, sources=fingerprints)
cache_dir = os.environ.get('SR_CONTROL_V2_BUILD_CACHE')
cached = None
if cache_dir:
    cache_path = Path(cache_dir) / 'control-v2-host.zip'
    java_path = Path(java).resolve()
    identity = dict(
        sources=fingerprints,
        tools=manifest,
        builder=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        java=hashlib.sha256(java_path.read_bytes()).hexdigest(),
        jdk=hashlib.sha256((java_path.parent.parent / 'release').read_bytes()).hexdigest(),
        flutter=(ROOT / 'tool/flutter-version').read_text().strip(),
        platform=[sys.platform, platform.machine()],
        jvm_options={
            name: hashlib.sha256(os.environ.get(name, '').encode()).hexdigest()
            for name in ('JAVA_TOOL_OPTIONS', 'JDK_JAVA_OPTIONS', '_JAVA_OPTIONS')
        },
    )
    cache_key = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    cached = read_cached_host(cache_path, cache_key, source_manifest)

if cached is None:
    subprocess.run([java, '-XX:ActiveProcessorCount=2', '-Xmx512m', '-cp', cp, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
        '-no-stdlib', '-no-reflect', '-jvm-target', '17', '-classpath', cp, '-d', str(jar), *map(str, sources)], check=True)
    # Tie the artifact to the inputs before any launcher may use the jar.
    with zipfile.ZipFile(jar, 'a') as archive:
        archive.writestr('META-INF/campaign-host-sources.json', json.dumps(source_manifest, sort_keys=True))
    if cache_dir:
        save_cached_host(cache_path, cache_key, jar.read_bytes())
else:
    jar.write_bytes(cached)
    print('Reused input-matched v2 host JAR; regenerating this checkout’s launchers.', file=sys.stderr)
(OUT / 'build-manifest.json').write_text(json.dumps(dict(source_manifest, jarSha256=hashlib.sha256(jar.read_bytes()).hexdigest()), indent=2) + '\n')
launcher = OUT / 'campaign-v2-host'
launcher.write_text('#!/bin/sh\nexec ' + shlex.join([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-Dcampaign.control.vectors=' + str(ROOT / 'contracts/campaign-control-v2/golden-transitions.json'), '-cp', str(jar) + os.pathsep + cp,
    'com.fentanest.community_attestation.CampaignV2Host']) + ' "$@"\n')
launcher.chmod(0o755)
long_run = OUT / 'campaign-v2-long-run'
long_run.write_text('#!/bin/sh\nexec ' + shlex.join([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-Dcampaign.control.vectors=' + str(ROOT / 'contracts/campaign-control-v2/golden-transitions.json'), '-cp', str(jar) + os.pathsep + cp,
    'com.fentanest.community_attestation.CampaignV2LongRun']) + ' "$@"\n')
long_run.chmod(0o755)
print(launcher)
