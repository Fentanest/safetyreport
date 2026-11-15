"""Compile unchanged Android ledger/input with a real JDBC SQLite host adapter.

JVM host only: not Android SQLite/JNI, lifecycle, or device execution.
Caller holds the per-stage heavy lock. Downloads stay in ignored task output.
"""
import hashlib,json,os,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[3]
OUT=ROOT/'.agent-runs/ios-s2-review/toolchain'
OUT.mkdir(parents=True,exist_ok=True)
manifest=json.loads(Path(__file__).with_name('toolchain.json').read_text())
for name,item in manifest.items():
    p=OUT/name
    if not p.exists():
        tmp=p.with_suffix(p.suffix+'.part')
        subprocess.run(['/usr/bin/curl','-fL','--retry','2','--connect-timeout','20','--max-time','240','-o',str(tmp),item['url']],check=True)
        tmp.rename(p)
    assert hashlib.sha256(p.read_bytes()).hexdigest()==item['sha256'],name
jdk=OUT/'jdk'
if not jdk.exists():
    jdk.mkdir()
    subprocess.run(['tar','-xzf',str(OUT/'jdk.tar.gz'),'--strip-components=1','-C',str(jdk)],check=True)
java=jdk/'Contents/Home/bin/java'
# Only pinned dependencies, never an output jar from a previous compilation.
jars=[str(OUT/name) for name in manifest if name.endswith('.jar')]
cp=os.pathsep.join(jars)
android=ROOT/'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation'
sources=[str(p) for p in Path(__file__).parent.glob('*.kt')]+[str(android/'CampaignLedger.kt'),str(android/'CampaignInput.kt')]
jar=OUT/'android-ledger-host.jar'
subprocess.run([str(java),'-XX:ActiveProcessorCount=2','-Xmx512m','-cp',cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-jvm-target','17','-classpath',cp,'-d',str(jar),*sources],check=True)
# No shell interpolation of data: one fixed executable with forwarded argv.
launcher=OUT/'campaign-host'
import shlex
launcher.write_text('#!/bin/sh\nexec '+shlex.join([str(java),'-XX:ActiveProcessorCount=2','-Xmx256m','-cp',str(jar)+os.pathsep+cp,'com.fentanest.community_attestation.MainKt'])+' "$@"\n')
launcher.chmod(0o755)
print('Android CampaignLedger.kt + CampaignInput.kt compiled unchanged; real SQLite JDBC storage')
