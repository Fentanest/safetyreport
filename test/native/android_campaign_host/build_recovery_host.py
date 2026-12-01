"""Build the real Android-channel/SQLite JSON-lines host. No recovery verdict or expected input."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[3]
OUT = ROOT / '.agent-runs/control-recovery-host'
OUT.mkdir(parents=True, exist_ok=True)
classpath = OUT / 'runtime-classpath.txt'
with tempfile.TemporaryDirectory(prefix='recovery-host-gradle-', dir=OUT) as tmp:
    init = Path(tmp) / 'export.gradle'
    init.write_text('''allprojects { afterEvaluate { p -> if (p.name == "community_attestation") {
        tasks.register("exportRecoveryHostClasspath") {
            dependsOn("compileDebugJavaWithJavac", "compileDebugUnitTestJavaWithJavac", "processDebugUnitTestJavaRes", "processDebugJavaRes", "packageDebugUnitTestForUnitTest", "generateDebugUnitTestConfig")
            doLast { new File(''' + json.dumps(str(classpath)) + ''').text = tasks.named("testDebugUnitTest").get().classpath.files.collect { it.absolutePath }.join(File.pathSeparator) }
        }
    } } }
''')
    subprocess.run(['bash', str(ROOT / 'android/gradlew'), '-p', str(ROOT / 'android'), '-I', str(init), ':community_attestation:exportRecoveryHostClasspath', '--console=plain', '--max-workers=2', '-Dorg.gradle.jvmargs=-Xmx2g'], cwd=ROOT, check=True)

inputs = json.loads(Path(__file__).with_name('host-inputs.json').read_text())
names = set(inputs['kotlin'] + inputs['metadata'])
for directory in inputs.get('additionalInputRoots', []):
    names.update(p.relative_to(ROOT).as_posix() for p in (ROOT / directory).rglob('*') if p.is_file() and p.suffix in {'.kt', '.java', '.c', '.h', '.xml', '.pem'})
fingerprints = {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest() for name in sorted(names)}
# Package the exact Gradle-produced Android/test classes; no JDBC override classes.
jar = OUT / 'control-v2-host.jar'
classdirs = [
    ROOT / 'build/community_attestation/tmp/kotlin-classes/debug',
    ROOT / 'build/community_attestation/tmp/kotlin-classes/debugUnitTest',
    ROOT / 'build/community_attestation/intermediates/javac/debug/compileDebugJavaWithJavac/classes',
    ROOT / 'build/community_attestation/intermediates/javac/debugUnitTest/compileDebugUnitTestJavaWithJavac/classes',
    ROOT / 'build/app_file_storage/tmp/kotlin-classes/debug',
    ROOT / 'build/app_file_storage/intermediates/javac/debug/compileDebugJavaWithJavac/classes',
    ROOT / 'packages/community_attestation/android/src/test/resources',
]
seen = set()
with zipfile.ZipFile(jar, 'w', zipfile.ZIP_DEFLATED) as archive:
    for directory in classdirs:
        for file in directory.rglob('*'):
            if file.is_file():
                name = file.relative_to(directory).as_posix()
                if name not in seen:
                    archive.write(file, name);seen.add(name)
    archive.writestr('META-INF/campaign-host-sources.json', json.dumps(dict(version=1,sources=fingerprints),sort_keys=True))
(OUT / 'build-manifest.json').write_text(json.dumps(dict(version=1,sources=fingerprints,jarSha256=hashlib.sha256(jar.read_bytes()).hexdigest()),indent=2)+'\n')
java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')
# Robolectric resolves its android-all jar the way the Gradle unit tests do (local Maven repo, fetched if absent),
# not from a hand-filled offline directory.
cp = str(jar) + os.pathsep + classpath.read_text()
launcher = OUT / 'campaign-recovery-host'
command = [java, '--add-opens=java.base/java.io=ALL-UNNAMED', '-XX:ActiveProcessorCount=2', '-Xmx768m']
# Verify starts a fresh JVM at each process boundary. Limit compilation to
# C1 for this short-lived host; the Gradle processes above use their own JVM.
if os.environ.get('SR_VERIFY_RECOVERY_HOST_C1') == 'true':
    command.append('-XX:TieredStopAtLevel=1')
command.extend(['-cp', cp, 'com.fentanest.community_attestation.ControlRecoveryNativeHostMain'])
launcher.write_text(f"""#!/usr/bin/env python3
import os
import shlex
import shutil
import sys

target = os.path.abspath(sys.argv[1])
os.chdir({str(ROOT / 'packages/community_attestation/android')!r})
command = {command!r} + [target, {str(OUT)!r}]
caller_tmpdir = any(
    arg == '-Djava.io.tmpdir' or arg.startswith('-Djava.io.tmpdir=')
    for name in ('JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'JDK_JAVA_OPTIONS')
    for arg in shlex.split(os.environ.get(name, ''))
)
if not caller_tmpdir:
    # The launcher execs Java in place so a process-cut test kills the JVM.
    # Remove directories left by previous JVMs at the next launch.
    tmp_root = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'jvm-tmp')
    os.makedirs(tmp_root, exist_ok=True)
    with os.scandir(tmp_root) as entries:
        for entry in entries:
            prefix, sep, pid = entry.name.partition('-')
            if prefix != 'pid' or not sep or not pid.isascii() or not pid.isdecimal():
                continue
            if not entry.is_dir(follow_symlinks=False) or not 0 < int(pid) < 2**31:
                continue
            try:
                os.kill(int(pid), 0)
            except ProcessLookupError:
                shutil.rmtree(entry.path, ignore_errors=True)
            except PermissionError:
                pass
    run_tmp = os.path.join(tmp_root, f'pid-{{os.getpid()}}')
    os.makedirs(run_tmp, exist_ok=True)
    command.insert(1, f'-Djava.io.tmpdir={{run_tmp}}')

os.execv(command[0], command)
""")
launcher.chmod(0o755)
print(launcher)
