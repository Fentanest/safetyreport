#!/usr/bin/env python3
"""Build/run the isolated typed-v2 real-channel APK; kill only this package's PID."""
import argparse,json,os,pathlib,subprocess,time
ROOT=pathlib.Path(__file__).resolve().parents[1]
PKG='com.fentanest.mysafetyreport.m1fjoinprobe'
ADB=pathlib.Path.home()/'Android/Sdk/platform-tools/adb'
FLUTTER=pathlib.Path.home()/'development/flutter-3.47.5/bin/flutter'
JBR=pathlib.Path.home()/'development/android-studio/jbr'
p=argparse.ArgumentParser();p.add_argument('--serial',default='emulator-5582');p.add_argument('--output',default='/tmp/m1f-join-real');p.add_argument('--skip-build',action='store_true');a=p.parse_args()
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
def worker_reports():
    # One report per worker engine instance (m1f-join-worker-report-<sessionId>.json).
    r=subprocess.run([str(ADB),'-s',a.serial,'shell','run-as',PKG,'ls','files'],capture_output=True,text=True)
    d=OUT/'worker-reports';d.mkdir(exist_ok=True)
    for name in (r.stdout.split() if r.returncode==0 else []):
        if name.startswith('m1f-join-worker-report-') and name.endswith('.json'):(d/name).write_text(private('files/'+name))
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
            # Kakao key: one source (dart-define) for the app and the manifest; Gradle refuses an empty one.
            run([FLUTTER,'--suppress-analytics','build','apk','--debug','--no-pub','-t','integration_test/m1f_channel_app.dart',f"--dart-define=KAKAO_NATIVE_APP_KEY={os.environ['KAKAO_NATIVE_APP_KEY']}"],cwd=ROOT,env=env,stdout=log,stderr=subprocess.STDOUT)
    apk=ROOT/'build/app/outputs/flutter-apk/app-debug.apk'
    adb('install','-r','-t',apk,stdout=(OUT/'install.log').open('w'))
    # Only a newly installed dedicated fixture package, never an account/device app.
    adb('shell','pm','clear',PKG,stdout=subprocess.DEVNULL)
    adb('shell','am','start','-W','-n',f'{PKG}/com.fentanest.mysafetyreport.MainActivity',stdout=(OUT/'launch-before.log').open('w'))
    # The before phase schedules and awaits a real WorkManager worker run.
    before=wait_report('before',900);(OUT/'before.json').write_text(json.dumps(before,ensure_ascii=False,indent=2))
    state=json.loads(private('files/m1f-join-state.json'));(OUT/'state.json').write_text(json.dumps(state,indent=2))
    if state.get('stage')!='restart-ready':raise RuntimeError('fixture did not reach process-restart boundary')
    if not state.get('dbUuid') or not state.get('ledgerEpoch'):raise RuntimeError('fixture state missing binding identity')
    adb('shell','input','keyevent','KEYCODE_HOME')
    pid_text=adb('shell','pidof',PKG,capture_output=True,text=True).stdout.strip()
    pids=[int(v) for v in pid_text.split()]
    if pids!=[state['beforePid']]:raise RuntimeError(f'PID ownership check failed: {pids}')
    # Real process death without Android force-stop (which would suppress OS jobs).
    adb('shell','run-as',PKG,'kill','-9',str(pids[0]))
    (OUT/'process-death.json').write_text(json.dumps({'package':PKG,'serial':a.serial,'killedPids':pids,'signal':9}))
    adb('shell','am','start','-W','-n',f'{PKG}/com.fentanest.mysafetyreport.MainActivity',stdout=(OUT/'launch-after.log').open('w'))
    after=wait_report('after',270);(OUT/'after.json').write_text(json.dumps(after,ensure_ascii=False,indent=2))
    (OUT/'trace.jsonl').write_text(private('files/m1f-join-trace.jsonl'))
    # Worker engine records (written before its first finish; see the doc).
    worker_reports()
    native=after.get('nativeStatus') or {}
    after_cases={c.get('name'):c.get('passed') for c in after.get('cases',[])}
    continuity={'ledgerEpochPreserved':native.get('ledgerEpoch')==state.get('ledgerEpoch'),
                'dbUuidPreserved':native.get('boundDbUuid')==state.get('dbUuid'),
                'processEpochChanged':native.get('processEpoch')!=state.get('processEpoch'),
                'authRowsPreserved':after_cases.get('actual process restart preserves ledger DB identity and business SQL') is True}
    (OUT/'continuity.json').write_text(json.dumps(continuity,indent=2))
    cases=before.get('cases',[])+after.get('cases',[])
    EXPECTED=17
    missing=[c for c in cases if not isinstance(c,dict) or 'passed' not in c]
    summary={'serial':a.serial,'package':PKG,'passed':sum(c['passed'] for c in cases),'failed':sum(not c['passed'] for c in cases),
             'cases':cases,'continuity':continuity,'expected':EXPECTED}
    (OUT/'summary.json').write_text(json.dumps(summary,ensure_ascii=False,indent=2))
    print(json.dumps({'passed':summary['passed'],'failed':summary['failed'],'output':str(OUT)},ensure_ascii=False),flush=True)
    if summary['failed'] or len(cases)!=EXPECTED or missing or not all(continuity.values()):raise SystemExit(1)
except BaseException:
    (OUT/'last-report.json').write_text(json.dumps(report(),ensure_ascii=False,indent=2))
    (OUT/'trace.jsonl').write_text(private('files/m1f-join-trace.jsonl'))
    worker_reports()
    subprocess.run([str(ADB),'-s',a.serial,'logcat','-d'],stdout=(OUT/'logcat.txt').open('w'))
    raise
