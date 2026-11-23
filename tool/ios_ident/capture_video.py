"""Capture the actual Simulator framebuffer while the local-only widget fixture runs."""
import argparse,json,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
OUT=ROOT/'.agent-runs/ios-ident';BUNDLE='com.fentanest.mysafetyreport'
p=argparse.ArgumentParser();p.add_argument('--device',required=True);p.add_argument('--app',required=True);a=p.parse_args()
def run(*cmd): return subprocess.check_output(cmd,text=True,cwd=ROOT).strip()
run('xcrun','simctl','install',a.device,a.app)
container=Path(run('xcrun','simctl','get_app_container',a.device,BUNDLE,'data'))
support=container/'Library/Application Support';support.mkdir(parents=True,exist_ok=True)
for old in support.glob('ios-ident-video-*'): old.unlink()
records=OUT/'https-records.jsonl';initial=len(records.read_text().splitlines())
with (OUT/'video-ui.log').open('w') as log:
    process=subprocess.Popen(['xcrun','simctl','launch','--console','--terminate-running-process',a.device,BUNDLE],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
    try:
        for stage in ['video-progress','video-cancelled','video-local-ready']:
            ready=support/f'ios-ident-{stage}-ready';deadline=time.monotonic()+180
            while not ready.exists() and time.monotonic()<deadline:
                if process.poll() is not None: raise RuntimeError('fixture app exited before visual checkpoint')
                complete=support/'ios-ident-video-complete.json'
                if complete.exists():
                    result=json.loads(complete.read_text())
                    if not result['passed']: raise RuntimeError(result)
                time.sleep(.2)
            if not ready.exists(): raise TimeoutError(f'visual checkpoint missing: {stage}')
            run('xcrun','simctl','io',a.device,'screenshot',str(OUT/f'{stage}.png'))
            (support/f'ios-ident-{stage}-captured').write_text('actual Simulator framebuffer captured\n')
            print(f'captured {stage}',flush=True)
        complete=support/'ios-ident-video-complete.json';deadline=time.monotonic()+60
        while not complete.exists() and time.monotonic()<deadline: time.sleep(.2)
        assert complete.exists(),'fixture did not confirm local playback cleanup'
        proof=json.loads(complete.read_text());assert proof['passed'] and proof['framework_complete'] and not proof['failures'] and proof['network_players']==0 and proof['deleted_after_completion'],proof
        rows=[json.loads(line) for line in records.read_text().splitlines()[initial:]]
        video_rows=[r for r in rows if r['path'].startswith('/preview/video.mp4?token=synthetic-ui')]
        concurrent_rows=[r for r in rows if r['path'].startswith('/compression/')]
        assert len(rows)==6 and len(video_rows)==2 and len(concurrent_rows)==4,[(r['method'],r['path']) for r in rows]
        assert {r['path'] for r in concurrent_rows}=={'/compression/'+e for e in ['plain','gzip','deflate','br']}
        assert proof['real_event_channel_concurrent_tasks']==4 and proof['cancel_label_and_44pt_target']
        for r in video_rows:
            assert r['method']=='GET' and r['path'].startswith('/preview/video.mp4?token=synthetic-ui')
            h=r['headers'];assert 'range' not in h and 'content-type' not in h
            assert h['accept']=='*/*' and h['cookie']=='WMONID=synthetic-video' and h['user-agent'].startswith('MobileClient/2.1.5.5 CFNetwork/')
        for r in concurrent_rows:
            assert r['method']=='GET' and r['headers']['cookie']=='WMONID=synthetic-concurrent'
        (OUT/'video-ui-proof.json').write_text(json.dumps({**proof,'whole_gets':len(video_rows),'range_absent':True,'no_http_during_local_playback':True},indent=2)+'\n')
        print('PASS actual progress/cancel/local playback/cleanup/44pt target; two whole GETs, no AVPlayer HTTP, four concurrent EventChannel tasks',flush=True)
    finally:
        subprocess.run(['xcrun','simctl','terminate',a.device,BUNDLE],capture_output=True)
        try: process.wait(timeout=5)
        except subprocess.TimeoutExpired: process.terminate()
