#!/usr/bin/env python3
"""Build/run the isolated real-channel APK; kill only this emulator package's PID."""
import argparse,json,os,pathlib,sqlite3,subprocess,time
ROOT=pathlib.Path(__file__).resolve().parents[1]
PKG='com.fentanest.mysafetyreport.m1fjoinprobe'
ADB=pathlib.Path.home()/'Android/Sdk/platform-tools/adb'
FLUTTER=pathlib.Path.home()/'development/flutter-3.47.5/bin/flutter'
JBR=pathlib.Path.home()/'development/android-studio/jbr'
p=argparse.ArgumentParser();p.add_argument('--serial',default='emulator-5582');p.add_argument('--output',default='/tmp/sol-m1f-join-real');p.add_argument('--skip-build',action='store_true');a=p.parse_args()
if not a.serial.startswith('emulator-'):raise SystemExit('This destructive fixture is restricted to an emulator.')
OUT=pathlib.Path(a.output);OUT.mkdir(parents=True,exist_ok=True)
def run(cmd,**kw):return subprocess.run([str(v) for v in cmd],check=True,**kw)
def adb(*args,**kw):return run([ADB,'-s',a.serial,*args],**kw)
def private(path):
    r=subprocess.run([str(ADB),'-s',a.serial,'shell','run-as',PKG,'cat',path],capture_output=True,text=True)
    return r.stdout if r.returncode==0 else ''
def report():
    try:return json.loads(private('files/m1f-join-report.json'))
    except json.JSONDecodeError:return {}
def wait_report(phase,seconds=240):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        r=report()
        if r.get('phase')==phase and r.get('done'):return r
        time.sleep(.5)
    raise TimeoutError(f'{phase} app report not completed: {report()}')
def traces():
    result=[]
    for line in private('files/m1f-join-trace.jsonl').splitlines():
        try:result.append(json.loads(line))
        except json.JSONDecodeError:pass
    return result
try:
    if not a.skip_build:
        env=os.environ|{'CI':'true','JAVA_HOME':str(JBR),'SR_TEST_APPLICATION_ID':PKG}
        with (OUT/'build.log').open('w') as log:
            run([FLUTTER,'--suppress-analytics','build','apk','--debug','--no-pub','-t','integration_test/m1f_channel_app.dart'],cwd=ROOT,env=env,stdout=log,stderr=subprocess.STDOUT)
    apk=ROOT/'build/app/outputs/flutter-apk/app-debug.apk'
    adb('install','-r','-t',apk,stdout=(OUT/'install.log').open('w'))
    # Only a newly installed dedicated fixture package, never an account/device app.
    adb('shell','pm','clear',PKG,stdout=subprocess.DEVNULL)
    adb('shell','am','start','-W','-n',f'{PKG}/com.fentanest.mysafetyreport.MainActivity',stdout=(OUT/'launch-before.log').open('w'))
    before=wait_report('before');(OUT/'before.json').write_text(json.dumps(before,ensure_ascii=False,indent=2))
    state=json.loads(private('files/m1f-join-state.json'));(OUT/'state.json').write_text(json.dumps(state,indent=2))
    if state.get('stage')!='restart-ready':raise RuntimeError('fixture did not reach process-restart boundary')
    adb('shell','input','keyevent','KEYCODE_HOME')
    pid_text=adb('shell','pidof',PKG,capture_output=True,text=True).stdout.strip()
    pids=[int(v) for v in pid_text.split()]
    if pids!=[state['beforePid']]:raise RuntimeError(f'PID ownership check failed: {pids}')
    # Real process death without Android force-stop (which would suppress OS jobs).
    adb('shell','run-as',PKG,'kill','-9',str(pids[0]))
    (OUT/'process-death.json').write_text(json.dumps({'package':PKG,'serial':a.serial,'killedPids':pids,'signal':9}))
    # R8 adds a failed bootstrap: At delay + 30s/60s WM backoffs + three engine starts.
    # This is a bounded host-test deadline, not a product timeout or relaxed assertion.
    uuid=state['ticket']['requestUuid'];end=time.monotonic()+240
    bootstrap=business=False
    while time.monotonic()<end:
        rows=traces()
        bootstrap=any(r.get('event')=='wake-ready' and r.get('input',{}).get('run_id')==uuid and r.get('input',{}).get('campaignBootstrap') is True for r in rows)
        business=any(r.get('event')=='wake-ready' and r.get('input',{}).get('run_id')==uuid and r.get('input',{}).get('campaignControl',{}).get('handle') for r in rows)
        if bootstrap and business:break
        time.sleep(.5)
    (OUT/'restart-observation.json').write_text(json.dumps({'bootstrap':bootstrap,'business':business,'ticket':state['ticket']},indent=2))
    if not (bootstrap and business):raise TimeoutError('cold bootstrap/retry must reach business BEFORE foreground launch')
    adb('shell','am','start','-W','-n',f'{PKG}/com.fentanest.mysafetyreport.MainActivity',stdout=(OUT/'launch-after.log').open('w'))
    after=wait_report('after',270);(OUT/'after.json').write_text(json.dumps(after,ensure_ascii=False,indent=2))
    (OUT/'trace.jsonl').write_text(private('files/m1f-join-trace.jsonl'))
    # Independent, read-only copy of the native authority for row/state assertions.
    data=adb('exec-out','run-as',PKG,'cat','no_backup/campaign_control_v1.db',capture_output=True).stdout
    dbfile=OUT/'native-control.db';dbfile.write_bytes(data)
    db=sqlite3.connect(f'file:{dbfile}?mode=ro',uri=True)
    if db.execute('pragma quick_check').fetchone()[0]!='ok':raise RuntimeError('native copy inconsistent')
    control=json.loads(db.execute("select body from control where id='1'").fetchone()[0])
    old_permit=db.execute('select body from permit where id=?',[state['oldPermit']]).fetchone()
    old_participant=db.execute('select body from participant where id=?',[state['oldHandle']]).fetchone()
    independent={'oldPermitCollected':old_permit is None,'oldParticipantCollected':old_participant is None,
                 'processEpochChanged':control['processEpoch']!=state['processEpoch'],'ledgerEpochPreserved':control['ledgerEpoch']==state['ledgerEpoch'],
                 'dbUuidPreserved':control['boundDbUuid']==state['dbUuid'],'nextSeq':control['nextSeq'],'lastRecovery':control.get('lastRecovery')}
    (OUT/'native-observation.json').write_text(json.dumps(independent,indent=2));db.close()
    # WorkManager 2.11.2 WorkSpec state=2 is SUCCEEDED. Observe the real OS
    # scheduler DB, rather than equating Dart dispatch with Worker completion.
    work_name='androidx.work.workdb'
    for suffix in ['', '-wal', '-shm']:
        r=subprocess.run([str(ADB),'-s',a.serial,'exec-out','run-as',PKG,'cat','no_backup/'+work_name+suffix],capture_output=True)
        if r.returncode==0:(OUT/(work_name+suffix)).write_bytes(r.stdout)
    work_db=sqlite3.connect(f'file:{OUT/work_name}?mode=ro',uri=True)
    if work_db.execute('pragma quick_check').fetchone()[0]!='ok':raise RuntimeError('WorkManager copy inconsistent')
    work_row=work_db.execute('select id,state,run_attempt_count from WorkSpec where id=?',[uuid]).fetchone();work_db.close()
    if not work_row or work_row[1]!=2 or work_row[2]<2:raise RuntimeError(f'cold bootstrap/retry did not complete: {work_row}')
    work_observation={'id':work_row[0],'state':work_row[1],'runAttemptCount':work_row[2]}
    (OUT/'work-observation.json').write_text(json.dumps(work_observation,indent=2))
    ready=[r for r in traces() if r.get('event')=='wake-ready' and (r.get('input') or {}).get('run_id')==uuid]
    boot=next(r for r in ready if (r.get('input') or {}).get('campaignBootstrap') is True)
    business_ready=next(r for r in ready if ((r.get('input') or {}).get('campaignControl') or {}).get('handle'))
    if boot['control']['engineId']==business_ready['control']['engineId']:raise RuntimeError('bootstrap and business reused an engine')
    if boot['control']['processEpoch']!=business_ready['control']['processEpoch']:raise RuntimeError('unexpected process change between same-ticket retry')
    cases=before.get('cases',[])+after.get('cases',[])
    run(['python3',ROOT/'tool/m1f_r8_evidence.py','--evidence',OUT])
    summary={'serial':a.serial,'package':PKG,'passed':sum(c['passed'] for c in cases),'failed':sum(not c['passed'] for c in cases),
             'cases':cases,'native':independent,'workManager':work_observation,'restart':{'bootstrap':bootstrap,'business':bool(business)}}
    (OUT/'summary.json').write_text(json.dumps(summary,ensure_ascii=False,indent=2))
    print(json.dumps({'passed':summary['passed'],'failed':summary['failed'],'output':str(OUT)},ensure_ascii=False),flush=True)
    if summary['failed'] or not all(independent[k] for k in ['oldPermitCollected','oldParticipantCollected','processEpochChanged','ledgerEpochPreserved','dbUuidPreserved']):raise SystemExit(1)
except BaseException:
    (OUT/'last-report.json').write_text(json.dumps(report(),ensure_ascii=False,indent=2))
    (OUT/'trace.jsonl').write_text(private('files/m1f-join-trace.jsonl'))
    subprocess.run([str(ADB),'-s',a.serial,'logcat','-d'],stdout=(OUT/'logcat.txt').open('w'))
    raise
