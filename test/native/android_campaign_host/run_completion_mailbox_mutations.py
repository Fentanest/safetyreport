"""Isolated compiled native overlays: mailbox safety and real closed-root producer regressions."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg
ROOT=Path(__file__).resolve().parents[3]
LOG=Path(os.environ.get('COMPLETION_MUTATION_LOG',str(ROOT/'.agent-runs/completion-mailbox-mutations')));LOG.mkdir(parents=True,exist_ok=True)
cp=(ROOT/'.agent-runs/control-recovery-host/runtime-classpath.txt').read_text();main=str(ROOT/'build/community_attestation/tmp/kotlin-classes/debug');ccp=main+os.pathsep+cp
friends=','.join(p for p in ccp.split(os.pathsep) if '/build/community_attestation/' in p or '/build/app_file_storage/' in p)
java=str(Path(os.environ['JAVA_HOME'])/'bin/java');compiler=next((Path.home()/'.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
support=[str(p) for p in (ROOT/'.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar','control-v2-host.jar'}]
compiler_cp=os.pathsep.join([str(compiler),cp,*support]);prefix=ROOT/'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation'
variants={
 'arm_only_after_pending':('NativeCompletionSession.kt','        completionMailbox.arm()\n',''),
 'received_discards_result':('NativeCompletionMailbox.kt','ackThrough=maxOf(ackThrough,current.revision)\n                    if(!current.terminal)', 'ackThrough=maxOf(ackThrough,current.revision);if(current.terminal)resultPending=false\n                    if(!current.terminal)'),
 'old_ack_clears_new':('NativeCompletionMailbox.kt','ackThrough=maxOf(ackThrough,current.revision)','ackThrough=maxOf(ackThrough,revision)'),
 'retry_resets_baseline':('NativeCompletionMailbox.kt','if(!armed && terminal==null)','if(terminal==null)'),
 'retry_budget_drops_dirty':('NativeCompletionMailbox.kt','if(offer?.generation!=token)return','if(offer?.generation!=token)return\n            if(attempts>=3)armed=false'),
 'scope_closed_disarms':('CampaignControl.kt','override fun available()=weak.get()?.detached==false','override fun available()=weak.get()?.detached==false && weak.get()?.completionSession?.scopeClosed!=true'),
 'terminal_changes_offered_revision':('NativeCompletionMailbox.kt','terminal=Terminal(revision,kind,hash,encoded)','terminal=Terminal(offer?.revision ?: revision,kind,hash,encoded)'),
 'stale_attempt_ack_accepted':('NativeCompletionMailbox.kt','current.generation!=token || ','false || '),
}
summary=[]
selected=os.environ.get('COMPLETION_MUTATION_ONLY')
OWNER.mkdir(parents=True, exist_ok=True)
for label in ['baseline',*([selected] if selected else variants)]:
 with tempfile.TemporaryDirectory(prefix='completion-mailbox-overlay-', dir=OWNER) as tmp:
  directory=Path(tmp);files=[]
  for name in ['NativeCompletionMailbox.kt','CampaignControl.kt','NativeCompletionSession.kt']:
   source=(prefix/name).read_text()
   if label!='baseline':
    target,before,after=variants[label]
    if name==target:
     assert source.count(before)==(3 if label=='old_ack_clears_new' else 2 if label=='arm_only_after_pending' else 1),(label,'mutation anchor count')
     source=source.replace(before,after)
   file=directory/name;file.write_text(source);files.append(str(file))
  jar=directory/'native-overlay.jar'
  cmd=[java,'-XX:ActiveProcessorCount=2','-Xmx768m','-cp',compiler_cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-jvm-target','17','-module-name','com.fentanest.community_attestation_community_attestation_debug','-classpath',ccp,'-Xfriend-paths='+friends,'-d',str(jar),*files]
  with (LOG/(label+'-compile.log')).open('w') as log:r=subprocess.run(cmd,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
  assert r.returncode==0,(label,'compile failure is not killed')
  tests=['com.fentanest.community_attestation.NativeCompletionMailboxTest']
  if label in ('baseline','scope_closed_disarms','arm_only_after_pending'):tests.append('com.fentanest.community_attestation.NativeCompletionProgressProducerTest')
  with child_jvm_tmp() as jtmp:
   cmd=[java, java_tmpdir_arg(jtmp),'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m','-cp',str(jar)+os.pathsep+cp,'org.junit.runner.JUnitCore',*tests]
   with (LOG/(label+'-run.log')).open('w') as log:r=subprocess.run(cmd,cwd=ROOT/'packages/community_attestation/android',stdout=log,stderr=subprocess.STDOUT)
  failed=r.returncode!=0;entry=dict(variant=label,result='KILLED' if failed else 'PASS',actual_native=True);summary.append(entry);print(json.dumps(entry),flush=True)
  assert failed==(label!='baseline'),(label,'baseline failed or mutation survived')
(LOG/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
