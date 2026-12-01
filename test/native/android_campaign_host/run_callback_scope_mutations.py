"""Actual Android channel regressions in isolated native overlays; no worktree source revert."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg

ROOT=Path(__file__).resolve().parents[3]
LOG=Path(os.environ.get('CALLBACK_MUTATION_LOG',str(ROOT/'.agent-runs/callback-mutations')))
LOG.mkdir(parents=True,exist_ok=True)
CP=(ROOT/'.agent-runs/control-recovery-host/runtime-classpath.txt').read_text()
java=str(Path(os.environ['JAVA_HOME'])/'bin/java')
cache=Path.home()/'.gradle/caches/modules-2/files-2.1'
compiler=next((cache/'org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
tooling=[str(p) for p in (ROOT/'.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar','control-v2-host.jar'}]
compiler_cp=os.pathsep.join([str(compiler),CP,*tooling])
main_classes=str(ROOT/'build/community_attestation/tmp/kotlin-classes/debug')
compile_cp=main_classes+os.pathsep+CP
friends=','.join([p for p in compile_cp.split(os.pathsep) if '/build/community_attestation/' in p or '/build/app_file_storage/' in p])
prefix='packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/'
files=['CampaignLedger.kt','CampaignControlV2.kt','CampaignControl.kt']
variants=['baseline','old_global_pin','method_name_readonly','ignore_all_callbacks']
summary=[]
OWNER.mkdir(parents=True, exist_ok=True)
for variant in variants:
    with tempfile.TemporaryDirectory(prefix='callback-native-overlay-', dir=OWNER) as tmp:
        directory=Path(tmp);sources=[]
        for name in files:
            source=(ROOT/prefix/name).read_text()
            if name=='CampaignControlV2.kt' and variant=='old_global_pin':
                before='callbacks.any {!it.provenReadonly}'
                assert source.count(before)==1
                source=source.replace(before,'callbacks.isNotEmpty()')
            if name=='CampaignControlV2.kt' and variant=='method_name_readonly':
                before='observationalResult && !effect.newAttachment && ledger.callbackMutationRevision()==effect.revision'
                assert source.count(before)==1
                source=source.replace(before,'observationalResult')
            if name=='CampaignControlV2.kt' and variant=='ignore_all_callbacks':
                before='callbacks.any {!it.provenReadonly}'
                assert source.count(before)==1
                source=source.replace(before,'false')
            file=directory/name;file.write_text(source);sources.append(str(file))
        jar=directory/'native-overlay.jar'
        command=[java,'-XX:ActiveProcessorCount=2','-Xmx768m','-cp',compiler_cp,'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler','-no-stdlib','-no-reflect','-jvm-target','17','-module-name','com.fentanest.community_attestation_community_attestation_debug','-classpath',compile_cp,'-Xfriend-paths='+friends,'-d',str(jar),*sources]
        with (LOG/(variant+'-compile.log')).open('w') as log:result=subprocess.run(command,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
        assert result.returncode==0,(variant,'compilation failure is not a killed mutation')
        with child_jvm_tmp() as jtmp:
            command=[java, java_tmpdir_arg(jtmp),'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m','-cp',str(jar)+os.pathsep+CP,'org.junit.runner.JUnitCore','com.fentanest.community_attestation.InternalStopActualCallbackTest']
            with (LOG/(variant+'-run.log')).open('w') as log:result=subprocess.run(command,cwd=ROOT/'packages/community_attestation/android',stdout=log,stderr=subprocess.STDOUT)
        failed=result.returncode!=0
        entry=dict(variant=variant,result='FAIL_AS_EXPECTED' if failed else 'PASS',actual_android_channel=True)
        summary.append(entry);print(json.dumps(entry),flush=True)
        assert failed==(variant!='baseline'),(variant,'baseline failed or regression survived')
(LOG/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
