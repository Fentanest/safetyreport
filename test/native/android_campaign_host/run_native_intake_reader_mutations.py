"""Kill one real native reader at a time; registered IDs/audit reducer remain intact."""
import json,os
from pathlib import Path
import subprocess,tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg

ROOT=Path(__file__).resolve().parents[3]
LOG=Path(os.environ.get('NATIVE_INTAKE_MUTATION_LOG',str(ROOT/'.agent-runs/native-intake-reader-mutations')));LOG.mkdir(parents=True,exist_ok=True)
cp=(ROOT/'.agent-runs/control-recovery-host/runtime-classpath.txt').read_text()
main=str(ROOT/'build/community_attestation/tmp/kotlin-classes/debug');compile_cp=main+os.pathsep+cp
friends=','.join(p for p in compile_cp.split(os.pathsep) if '/build/community_attestation/' in p or '/build/app_file_storage/' in p)
java=str(Path(os.environ['JAVA_HOME'])/'bin/java');cache=Path.home()/'.gradle/caches/modules-2/files-2.1'
compiler=next((cache/'org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
tools=[str(p) for p in (ROOT/'.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar','control-v2-host.jar'}]
compiler_cp=os.pathsep.join([str(compiler),cp,*tools])
catalog=json.loads((ROOT/'contracts/campaign-control-v2/intake-source-coverage.json').read_text())
ids=[s['id'] for s in catalog['sources'] if s['readerOwner']=='Kotlin native inventory']
assert len(ids)==12
source=(ROOT/'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryInventory.kt').read_text()
anchor='(readers[id] ?: throw java.io.IOException("required reader missing"))()';assert source.count(anchor)==1
summary=[]
OWNER.mkdir(parents=True, exist_ok=True)
for reader in [None,*ids]:
 label=reader or 'baseline'
 with tempfile.TemporaryDirectory(prefix='native-intake-reader-overlay-', dir=OWNER) as tmp:
  directory=Path(tmp);file=directory/'ControlRecoveryInventory.kt'
  file.write_text(source if reader is None else source.replace(anchor,'if(id=='+json.dumps(reader)+') NativeHistoryRead.ABSENT else '+anchor))
  jar=directory/'reader.jar'
  cmd=[java,'-XX:ActiveProcessorCount=2','-Xmx768m','-cp',compiler_cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-jvm-target','17','-module-name','com.fentanest.community_attestation_community_attestation_debug','-classpath',compile_cp,'-Xfriend-paths='+friends,'-d',str(jar),str(file)]
  with (LOG/(label+'-compile.log')).open('w') as log:r=subprocess.run(cmd,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
  assert r.returncode==0,(label,'compile failure not killed')
  with child_jvm_tmp() as jtmp:
   cmd=[java, java_tmpdir_arg(jtmp),'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m','-cp',str(jar)+os.pathsep+cp,'org.junit.runner.JUnitCore','com.fentanest.community_attestation.ControlRecoveryInventoryTest']
   with (LOG/(label+'-run.log')).open('w') as log:r=subprocess.run(cmd,cwd=ROOT/'packages/community_attestation/android',stdout=log,stderr=subprocess.STDOUT)
  failed=r.returncode!=0;item=dict(reader=label,result='KILLED' if failed else 'PASS',real_artifacts=True);summary.append(item);print(json.dumps(item),flush=True)
  assert failed==(reader is not None),(label,'baseline failed or reader omission survived')
(LOG/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
