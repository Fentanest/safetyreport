"""Actual unpublished-stage process kills. This is part of case48, not publication/source approval."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[3]
ARTIFACT=ROOT/'.agent-runs/control-recovery-host'
cp=str(ARTIFACT/'control-v2-host.jar')+os.pathsep+(ARTIFACT/'runtime-classpath.txt').read_text()
java=str(Path(os.environ['JAVA_HOME'])/'bin/java')
logdir=Path(os.environ.get('STAGE_PROCESS_LOG',str(ROOT/'.agent-runs/recovery-stage-process-cuts')))
logdir.mkdir(parents=True,exist_ok=True)
tables=['request_stream','request_producer','request_head','pending_outcome','control','barrier','participant','permit','intent','delivery','operation_receipt','unit_retry','evaluation_event']
cuts=['candidate_opened','synchronous',*('table_'+t for t in tables),'control_before_write','control_after_write','creation_committed','candidate_after_close','candidate_stage_durable']
assert len(cuts)==20
records=[]
def invoke(directory,cut,label):
    output=logdir/(label+'.json')
    cmd=[java,'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m',f'-Drecovery.stage.dir={directory}',f'-Drecovery.stage.output={output}',f'-Drecovery.stage.cut={cut}',f'-Drecovery.stage.artifact={ARTIFACT}','-cp',cp,'org.junit.runner.JUnitCore','com.fentanest.community_attestation.ControlRecoveryStageProcessFixture']
    with (logdir/(label+'.log')).open('w') as log:
        process=subprocess.Popen(cmd,cwd=ROOT/'packages/community_attestation/android',stdout=log,stderr=subprocess.STDOUT)
        try:code=process.wait(timeout=55)
        except subprocess.TimeoutExpired:process.kill();process.wait();raise
    if code!=0 or not output.is_file():
        # The child's own error goes into the CI output (the workspace and its log files do not outlive the job).
        tail=(logdir/(label+'.log')).read_text(errors='replace').splitlines()[-60:]
        print(f'--- child log {label} (exit {code}), last {len(tail)} lines ---',flush=True)
        print('\n'.join(tail),flush=True)
        raise AssertionError((label,code,'child failed; its log tail is printed above'))
    result=json.loads(output.read_text());assert result['pid']==process.pid
    return result
for index,cut in enumerate(cuts):
    with tempfile.TemporaryDirectory(prefix='native-stage-kill-') as raw:
        directory=Path(raw);prefix=f'{index:02}-{cut}'
        killed=invoke(directory,cut,prefix+'-killed');assert killed['cutReached']==cut and killed['phase']=='archived'
        plan=json.loads((directory/'campaign_control_recovery_v1.json').read_text())
        saved={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in directory.iterdir() if '.corrupt.' in p.name or '.manifest.json.complete' in p.name}
        assert saved and not (directory/'campaign_control_v1.db').exists()
        resumed=invoke(directory,'',prefix+'-resumed')
        assert killed['pid']!=resumed['pid']
        for field in ['recoveryId','candidateEpoch','archiveOperation']:assert killed[field]==resumed[field]==plan[field]
        assert resumed['normalGatePhase']=='awaiting_source' and resumed['stageLedgerEpoch']==plan['candidateEpoch'] and resumed['rootCount']==0
        assert saved=={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in directory.iterdir() if '.corrupt.' in p.name or '.manifest.json.complete' in p.name}
        item=dict(cut=cut,result='PASS',killedPid=killed['pid'],resumedPid=resumed['pid'],sameOperation=True,originalArchiveBytesUnchanged=True,normalGatePhase=resumed['normalGatePhase'])
        records.append(item);print(json.dumps(item),flush=True)
(logdir/'summary.json').write_text(json.dumps(records,indent=2)+'\n')
