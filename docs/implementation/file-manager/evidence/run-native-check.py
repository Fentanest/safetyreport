# Host-only compile of the SAF channel and pure collision regression; no device/Gradle/API.
from pathlib import Path
import subprocess
base = Path('~/.gradle/caches/modules-2/files-2.1')
coords = ['org.jetbrains.kotlin/kotlin-compiler-embeddable/2.2.20',
          'org.jetbrains.kotlin/kotlin-stdlib/2.2.20', 'org.jetbrains.kotlin/kotlin-script-runtime/2.2.20',
          'org.jetbrains.kotlin/kotlin-reflect/1.6.10', 'org.jetbrains.intellij.deps/trove4j',
          'org.jetbrains.kotlinx/kotlinx-coroutines-core-jvm', 'org.jetbrains/annotations']
jars = [next((base / coord).rglob('*.jar')) for coord in coords]
classpath = ':'.join(map(str, jars))
sdk = '~/Android/Sdk/platforms/android-36/android.jar'
flutter = '~/development/flutter-3.47.5/bin/cache/artifacts/engine/android-x64/flutter.jar'
output = 'build/file-manager-kotlin'
Path(output).mkdir(parents=True, exist_ok=True)
command = ['java', '-cp', classpath, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib', '-no-reflect',
           '-classpath', ':'.join([sdk, flutter, classpath]), '-d', output,
           'android/app/src/main/kotlin/com/fentanest/mysafetyreport/FileExportChannel.kt',
           'test/native/file_export_names_test.kt']
root = Path('docs/implementation/file-manager/evidence')
with (root / 'kotlin-compile.log').open('w') as log:
    result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT)
(root / 'kotlin-compile.exit').write_text(str(result.returncode) + '\n')
if result.returncode:
    raise SystemExit(result.returncode)
with (root / 'kotlin-test.log').open('w') as log:
    result = subprocess.run(['java', '-cp', ':'.join([output, sdk, flutter, classpath]),
                             'com.fentanest.mysafetyreport.File_export_names_testKt'], stdout=log, stderr=subprocess.STDOUT)
(root / 'kotlin-test.exit').write_text(str(result.returncode) + '\n')
raise SystemExit(result.returncode)
