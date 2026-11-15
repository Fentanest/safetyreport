"""Step executor for shared native case51. Actual processes and SQLite; no expected values accepted."""
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
ROOT=Path(__file__).resolve().parents[3]
class Host:
    def __init__(self,directory):
        self.errors=tempfile.TemporaryFile(mode='w+')
        self.p=subprocess.Popen([str(ROOT/'.agent-runs/control-recovery-host/campaign-recovery-host'),directory],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=self.errors,text=True)
    def send(self,value):
        self.p.stdin.write(json.dumps(value)+'\n');self.p.stdin.flush();line=self.p.stdout.readline()
        if not line:self.errors.seek(0);raise RuntimeError(self.errors.read()[-5000:])
        return json.loads(line)
    def observe(self):return self.send(dict(method='recoverControl',args=dict(protocol=2,action='observe')))
    def close(self):
        if self.p.poll() is None:
            self.p.stdin.close();code=self.p.wait(timeout=30)
            if code:self.errors.seek(0);raise RuntimeError(self.errors.read()[-5000:])
        self.errors.close()
with tempfile.TemporaryDirectory(prefix='native-case51-') as directory:
    hosts=[];a=None;b=None;c=None;original=None
    try:
        for line in sys.stdin:
            command=json.loads(line);assert set(command)=={'action','args'} and command['args']=={}
            action=command['action']
            if action=='recovery_actual_competing_process_owner':
                assert a is None
                a=Host(directory);hosts.append(a);original=a.send(dict(method='status',args=dict(protocol=2)))
                b=Host(directory);hosts.append(b);denied=b.observe()
                if denied.get('code')!='Unavailable':raise AssertionError('actual competing OS owner was admitted')
                count=len(list(Path(directory).glob('campaign_control_v1.db.stage-*')))+int((Path(directory)/'campaign_control_recovery_v1.json').exists())
                b.close();result=dict(candidateWhileOldProcessLivesCount=count)
            elif action=='recovery_corrupt_after_normal_ledger_publication':
                assert a and a.p.poll() is None
                with sqlite3.connect(Path(directory)/'campaign_control_v1.db') as db:db.execute("INSERT INTO barrier VALUES('actual-corrupt-resource','{broken')")
                fault=a.send(dict(method='status',args=dict(protocol=2)));observed=a.observe()
                if fault.get('code')!='Fault' or observed.get('reason')!='live_fault':raise AssertionError('published live corruption did not remain live fault')
                result=dict(hotResetCount=len(list(Path(directory).glob('campaign_control_v1.db.stage-*')))+int((Path(directory)/'campaign_control_recovery_v1.json').exists()))
            elif action=='recovery_reopen_screen_or_engine_and_expire_ttl':
                a.send(dict(op='new_session',kind='engine'))
                a.send(dict(op='clock',by=600000))
                observed=a.observe()
                if observed.get('reason')!='live_fault':raise AssertionError('engine recreation/time changed live fault boundary')
                result=dict(sameProcessFreshCount=len(list(Path(directory).glob('campaign_control_v1.db.stage-*')))+int((Path(directory)/'campaign_control_recovery_v1.json').exists()))
            elif action=='recovery_actual_process_exit_then_acquire':
                a.close();c=Host(directory);hosts.append(c);observed=c.observe()
                acquired=observed.get('state')=='recovering' and (Path(directory)/'campaign_control_recovery_v1.json').is_file()
                if observed.get('candidateEpoch')==original['ledgerEpoch']:raise AssertionError('old ledger epoch reused as candidate')
                if len({a.p.pid,b.p.pid,c.p.pid})!=3:raise AssertionError('not three actual independent OS processes')
                result=dict(newColdOwnerAcquired=acquired,actualProcessIds=[a.p.pid,b.p.pid,c.p.pid])
            else:raise NotImplementedError(action)
            print(json.dumps(result),flush=True)
    finally:
        for host in hosts:host.close()
