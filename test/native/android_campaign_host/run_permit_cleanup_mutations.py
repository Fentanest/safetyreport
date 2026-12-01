"""Native original-cleanup pin regression mutations, compiled and run against real SQLite."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg
ROOT=Path(__file__).resolve().parents[3]
LOG=Path(os.environ.get('PERMIT_MUTATION_LOG',str(ROOT/'.agent-runs/original-permit-cleanup-mutations')));LOG.mkdir(parents=True,exist_ok=True)
cp=(ROOT/'.agent-runs/control-recovery-host/runtime-classpath.txt').read_text()
main=str(ROOT/'build/community_attestation/tmp/kotlin-classes/debug');compile_cp=main+os.pathsep+cp
friends=','.join(p for p in compile_cp.split(os.pathsep) if '/build/community_attestation/' in p or '/build/app_file_storage/' in p)
java=str(Path(os.environ['JAVA_HOME'])/'bin/java');cache=Path.home()/'.gradle/caches/modules-2/files-2.1'
compiler=next((cache/'org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
tooling=[str(p) for p in (ROOT/'.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar','control-v2-host.jar'}]
compiler_cp=os.pathsep.join([str(compiler),cp,*tooling]);original=(ROOT/'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignLedger.kt').read_text()
variants={
 'drop_original_close_pin': [('it.opt("originalCloseConfirmed")==true && ','')],
 'closed_bypasses_confirmation': [('val entered=when(state)', 'if(state=="Closed")return result("Closed");val entered=when(state)')],
 'protected_granted_rejected': [('val entered=when(state)', 'if(m=="closeProtected" && state=="Granted")throw ControlError("InvalidTransition");val entered=when(state)')],
 'unused_as_actual_sql_end': [('(m=="actualTxnEnd" && !entered)','false')],
 'auto_close_confirms_source': [('it.put("state","Closed"))','it.put("state","Closed").put("originalCloseConfirmed",true))')],
}

summary=[]
OWNER.mkdir(parents=True, exist_ok=True)
for variant in ['baseline',*variants]:
 with tempfile.TemporaryDirectory(prefix='original-permit-overlay-', dir=OWNER) as tmp:
  directory=Path(tmp);source=original
  for before,after in variants.get(variant,[]):assert source.count(before)==(2 if variant=="auto_close_confirms_source" else 1);source=source.replace(before,after)
  file=directory/'CampaignLedger.kt';file.write_text(source);jar=directory/'native-overlay.jar'
  cmd=[java,'-XX:ActiveProcessorCount=2','-Xmx768m','-cp',compiler_cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-jvm-target','17','-module-name','com.fentanest.community_attestation_community_attestation_debug','-classpath',compile_cp,'-Xfriend-paths='+friends,'-d',str(jar),str(file)]
  with (LOG/(variant+'-compile.log')).open('w') as log:result=subprocess.run(cmd,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
  assert result.returncode==0,(variant,'compile failure is not a killed mutation')
  with child_jvm_tmp() as jtmp:
   cmd=[java, java_tmpdir_arg(jtmp),'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m','-cp',str(jar)+os.pathsep+cp,'org.junit.runner.JUnitCore','com.fentanest.community_attestation.CampaignOriginalPermitCleanupTest']
   with (LOG/(variant+'-run.log')).open('w') as log:result=subprocess.run(cmd,cwd=ROOT/'packages/community_attestation/android',stdout=log,stderr=subprocess.STDOUT)
  failed=result.returncode!=0;entry=dict(variant=variant,result='KILLED' if failed else 'PASS',actual_native_sqlite=True);summary.append(entry);print(json.dumps(entry),flush=True)
  assert failed==(variant!='baseline'),(variant,'baseline failed or mutation survived')
(LOG/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
