"""External kills only at explicit protection/latch boundaries on the S2 fixture."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

sim, app = sys.argv[1:]
bundle = 'com.fentanest.mysafetyreport'
def run(args, **kw):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kw).stdout.strip()
def canary():
    run(['/usr/local/bin/gh','--version'],timeout=5)
def launch(mode):
    env = dict(os.environ, SIMCTL_CHILD_S2_KILL_BOUNDARY=mode)
    text = run(['xcrun','simctl','launch',sim,bundle],env=env,timeout=30)
    return int(text.rsplit(':',1)[1].strip())
canary()
run(['xcrun','simctl','install',sim,app],timeout=60)
container = Path(run(['xcrun','simctl','get_app_container',sim,bundle,'data'],timeout=10))
marker = container/'Library/Application Support/s2-boundary.json'
results=[]
for mode in ['latch','reserved','protected']:
    canary()
    marker.unlink(missing_ok=True)
    pid=launch(mode)
    deadline=time.monotonic()+60
    while not marker.exists():
        if time.monotonic()>deadline: raise TimeoutError(mode)
        time.sleep(.25)
    held=json.loads(marker.read_text())
    assert held['mode']==mode and held['held'],held
    # Actual app process only, reached its explicit native-held boundary.
    os.kill(pid,9)
    canary()
    marker.unlink()
    recover_pid=launch('recover')
    deadline=time.monotonic()+60
    while not marker.exists():
        if time.monotonic()>deadline: raise TimeoutError('recovery '+mode)
        time.sleep(.25)
    r=json.loads(marker.read_text()); s=r['status']
    assert r['mode']=='recover' and s['code']=='Recovering',r
    assert held['processEpoch']!=s['processEpoch'],r
    if mode in ['reserved','protected']: assert s['lastRecovery']['permits']==1,s
    results.append({'boundary':mode,'process_changed':True,'health':s['code'],'lastRecovery':s['lastRecovery']})
    run(['xcrun','simctl','terminate',sim,bundle],timeout=15)
    canary()
print(json.dumps(results,indent=2))
print('3 product boundaries PASS')
