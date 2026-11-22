"""Actual unpublished-stage process kills. This is part of case48, not publication/source approval."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading

from child_jvm_tmp import child_jvm_tmp, java_tmpdir_arg

ROOT=Path(__file__).resolve().parents[3]
ARTIFACT=ROOT/'.agent-runs/control-recovery-host'
LOG_BASE=Path(os.environ.get('STAGE_PROCESS_LOG',str(ROOT/'.agent-runs/recovery-stage-process-cuts')))
def new_run_dir(base):
    # This run's own folder for results, first errors and the summary: two runs on the same checkout or the same
    # STAGE_PROCESS_LOG never share (or remove) each other's files.
    base.mkdir(parents=True,exist_ok=True)
    return Path(tempfile.mkdtemp(prefix='run-',dir=base))
def child_paths(rundir,label):
    return rundir/(label+'.json'),rundir/(label+'.error.json')
def summary_path(rundir):
    return rundir/'summary.json'
tables=['request_stream','request_producer','request_head','pending_outcome','control','barrier','participant','permit','intent','delivery','operation_receipt','unit_retry','evaluation_event']
cuts=['candidate_opened','synchronous',*('table_'+t for t in tables),'control_before_write','control_after_write','creation_committed','candidate_after_close','candidate_stage_durable']
assert len(cuts)==20
def system_native_runtimes():
    return {p.name for p in Path(tempfile.gettempdir()).glob('robolectric-nativeruntime*')}
def pump(process,label):
    # The child's output goes through a pipe into this script's own output (the CI log), line by line as it comes.
    # A file would be cut short when the disk is full (CI once cut it at 4096 bytes); the pipe does not need disk space.
    for line in iter(process.stdout.readline,b''):
        # A halted child can end mid-line; end it here so the next child's first line starts on its own.
        sys.stdout.buffer.write(f'[{label}] '.encode()+line+(b'' if line.endswith(b'\n') else b'\n'));sys.stdout.buffer.flush()
def diagnostics(label,code,directory,jtmp):
    print(f'--- child {label} failed (exit {code}); its whole output is above, each line prefixed [{label}], including any FIRST_ERROR line ---',flush=True)
    error=logdir/(label+'.error.json')
    print(f'--- child first error file {label}: '+(f'{error.stat().st_size} bytes: '+error.read_text(errors='replace') if error.is_file() else 'none written'),flush=True)
    for name,path in (('child java.io.tmpdir',jtmp),('stage folder',directory),('log folder',logdir)):
        usage=shutil.disk_usage(path);print(f'--- disk ({name}) {path}: free {usage.free} of {usage.total} bytes',flush=True)
    memory={line.split(':')[0]:line.split(':')[1].strip() for line in Path('/proc/meminfo').read_text().splitlines() if line.split(':')[0] in ('MemTotal','MemAvailable','SwapTotal','SwapFree')}
    print(f'--- memory: {memory}',flush=True)
def invoke(directory,cut,label):
    output,error=child_paths(logdir,label)
    assert not output.exists() and not error.exists(),(label,'result file already exists in this run\'s own folder')
    # Robolectric unpacks its native runtime (about 200 MB) under java.io.tmpdir and removes it only from a shutdown
    # hook, which the cut's Runtime.halt skips. The child gets a folder of its own, removed once the child has ended.
    with child_jvm_tmp() as jtmp:
        cmd=[java,'--add-opens=java.base/java.io=ALL-UNNAMED','-XX:ActiveProcessorCount=2','-Xmx768m',java_tmpdir_arg(jtmp),f'-Drecovery.stage.dir={directory}',f'-Drecovery.stage.output={output}',f'-Drecovery.stage.cut={cut}',f'-Drecovery.stage.artifact={ARTIFACT}','-cp',cp,'org.junit.runner.JUnitCore','com.fentanest.community_attestation.ControlRecoveryStageProcessFixture']
        process=subprocess.Popen(cmd,cwd=ROOT/'packages/community_attestation/android',stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        reader=threading.Thread(target=pump,args=(process,label));reader.start()
        try:code=process.wait(timeout=55)
        except subprocess.TimeoutExpired:
            process.kill();process.wait();reader.join();diagnostics(label,'killed after 55 s',directory,jtmp);raise
        reader.join()
        if code!=0 or not output.is_file():
            diagnostics(label,code,directory,jtmp)
            raise AssertionError((label,code,'child failed; its output, first error, disk and memory are printed above'))
        left=sorted(p.name for p in jtmp.iterdir())
    assert not jtmp.exists(),(label,'child java.io.tmpdir not removed',jtmp)
    result=json.loads(output.read_text());assert result['pid']==process.pid
    assert result['javaTmpdir']==str(jtmp),(label,'child did not use its own java.io.tmpdir',result['javaTmpdir'])
    if cut:
        # Proof that the halted child's leftover went into the folder removed above, not the system temp folder.
        assert any(name.startswith('robolectric-nativeruntime') for name in left),(label,'halted child left no native runtime',left)
    result['leftInChildTmpdir']=left
    return result
def main():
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
            item=dict(cut=cut,result='PASS',killedPid=killed['pid'],resumedPid=resumed['pid'],sameOperation=True,originalArchiveBytesUnchanged=True,normalGatePhase=resumed['normalGatePhase'],childTmpdirsRemoved=True,killedLeftInOwnTmpdir=[n.rstrip('0123456789') for n in killed['leftInChildTmpdir']])
            records.append(item);print(json.dumps(item),flush=True)
    summary_path(logdir).write_text(json.dumps(records,indent=2)+'\n')
    # Information only: anything new here came from another process, since every child above used its own folder.
    print(json.dumps(dict(systemTmpNativeRuntimeBefore=len(system_before),systemTmpNativeRuntimeAfter=len(system_native_runtimes()),newInSystemTmp=len(system_native_runtimes()-system_before))),flush=True)
if __name__=='__main__':
    cp=str(ARTIFACT/'control-v2-host.jar')+os.pathsep+(ARTIFACT/'runtime-classpath.txt').read_text()
    java=str(Path(os.environ['JAVA_HOME'])/'bin/java')
    logdir=new_run_dir(LOG_BASE);print(f'results of this run: {logdir}',flush=True)
    records=[];system_before=system_native_runtimes()
    main()
