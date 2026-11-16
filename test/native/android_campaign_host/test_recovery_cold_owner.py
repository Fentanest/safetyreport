"""case51 physical boundary: actual independent product-channel hosts and SQLite, no restart simulation."""
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[3]
class Host:
    def __init__(self,directory):
        self.p=subprocess.Popen([str(ROOT/'.agent-runs/control-recovery-host/campaign-recovery-host'),directory],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    def send(self,value):
        assert 'expect' not in value
        self.p.stdin.write(json.dumps(value)+'\n');self.p.stdin.flush();line=self.p.stdout.readline();assert line, 'native owner host exited'
        return json.loads(line)
    def observe(self):return self.send(dict(method='recoverControl',args=dict(protocol=2,action='observe')))
    def close(self):
        if self.p.poll() is None:
            self.p.stdin.close();code=self.p.wait(timeout=30)
            if code:raise AssertionError(self.p.stderr.read()[-5000:])
        self.p.stdout.close();self.p.stderr.close()

with tempfile.TemporaryDirectory(prefix='recovery-real-cold-owner-') as directory:
    hosts=[]
    try:
        a=Host(directory);hosts.append(a)
        original=a.send(dict(method='status',args=dict(protocol=2)))
        b=Host(directory);hosts.append(b);denied=b.observe()
        assert denied['code']=='Unavailable',denied
        assert not list(Path(directory).glob('campaign_control_v1.db.stage-*'))
        assert not (Path(directory)/'campaign_control_recovery_v1.json').exists()
        b.close()
        # Real durable semantic damage while the ordinary product instance is already published.
        with sqlite3.connect(Path(directory)/'campaign_control_v1.db') as db:
            db.execute("INSERT INTO barrier VALUES('actual-corrupt-resource','{broken')")
        fault=a.send(dict(method='status',args=dict(protocol=2)));assert fault['code']=='Fault',fault
        live=a.observe();assert live['state']=='fault' and live['reason']=='live_fault',live
        assert not (Path(directory)/'campaign_control_recovery_v1.json').exists()
        a.send(dict(op='new_session',kind='engine'))
        again=a.observe();assert again['state']=='fault' and again['reason']=='live_fault'
        assert not list(Path(directory).glob('campaign_control_v1.db.stage-*'))
        a.close() # actual OS process exit releases process-life owner lock
        c=Host(directory);hosts.append(c);cold=c.observe()
        assert cold['state']=='recovering',cold
        assert cold['candidateEpoch']!=original['ledgerEpoch']
        assert c.send(dict(op='snapshot'))['rootCount']==0
        assert (Path(directory)/'campaign_control_recovery_v1.json').exists()
        assert len({a.p.pid,b.p.pid,c.p.pid})==3
        print('PASS case51 actual old-live owner rejects B; live fault/engine recreation fresh0; actual A exit lets new cold C own planned recovery/root0; source verification/publication not asserted')
    finally:
        for h in hosts:h.close()
