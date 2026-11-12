"""iOS-only Swift state/IO scenarios derived from the contract review.

These are not Android Kotlin/JUnit tests. The separate compare_retry_pressure.py
executes the same assertions against unchanged Kotlin and Swift ledger code.
No Flutter channel fake or replacement iOS lock/durability implementation.
"""
import json
from pathlib import Path
import subprocess
import tempfile
import uuid
repo = Path(__file__).resolve().parents[3]
out = repo / '.agent-runs/ios-s2b'
out.mkdir(parents=True, exist_ok=True)
subprocess.run(['clang','-c',str(repo/'packages/app_file_storage/native/sr_storage.c'),'-o',str(out/'storage.o')],check=True)
classes = repo/'packages/community_attestation/ios/Classes'
subprocess.run(['swiftc',*[str(classes/x) for x in ['SessionOperationFence.swift','CampaignLedger.swift','CampaignDurableStore.swift']],str(Path(__file__).with_name('main.swift')),str(out/'storage.o'),'-o',str(out/'campaign-host')],check=True)

def uid(): return str(uuid.uuid4())
class Backend:
    def __init__(self, root):
        self.p = subprocess.Popen([str(out/'campaign-host'),root],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
        self.root = Path(root)
        self.engine = uid(); self.db=uid()
        self.status=self.call('status')
    def raw(self, cmd):
        self.p.stdin.write(json.dumps(cmd)+'\n'); self.p.stdin.flush()
        line=self.p.stdout.readline()
        assert line, f'native exited {self.p.poll()}'
        return json.loads(line)
    def args(self, method, **args):
        a={'protocol':1}
        if method not in ['status','processIncarnation','unitRetry']: a['requestId']=uid()
        if method not in ['status','processIncarnation','beginBootstrap']:
            a.update(ledgerEpoch=self.status['ledgerEpoch'],processEpoch=self.status['processEpoch'])
        a.update(args); return a
    def send(self,m,a,e=None): return self.raw({'method':m,'args':a,'engine':e or self.engine})
    def call(self,m,**a): return self.send(m,self.args(m,**a))
    def bind(self):
        b=self.call('beginBootstrap'); assert b['grant']
        assert self.call('bootstrapDbVerified',capability=b['capability'],dbUuid=self.db)['code']=='Ready'
    def driver(self):
        h=self.call('enterOrCoalesceDriver',dbUuid=self.db)['handle']
        assert self.call('enterUnit',handle=h)['grant']; return h
    def unit(self,h,covered=True):
        u=self.call('reserveUnit',dbUuid=self.db,parentHandle=h,unit='U-R',covered=covered)['handle']
        assert self.call('enterUnit',handle=u)['grant']; return u
    def stop(self,ttl=30000): return self.call('acquireStop',ownerId='owner',ttlMs=ttl)
    def bargs(self,b): return dict(barrierId=b['barrierId'],generation=b['generation'],ownerId='owner')
    def close(self): self.p.stdin.close(); self.p.wait(timeout=5); assert self.p.returncode==0

passed=0

def scenario(name, fn):
    global passed
    with tempfile.TemporaryDirectory(prefix='s2-campaign-') as root:
        b=Backend(root)
        try:
            b.bind(); fn(b)
        finally: b.close()
    passed+=1; print('PASS',name)

def normal(b):
    h=b.driver(); u=b.unit(h)
    p=b.call('beginWrite',handle=u,dbUuid=b.db)['permitId']; assert b.call('enterWrite',permitId=p)['grant']
    stop=b.stop(); a=b.bargs(stop)
    assert b.call('drain',**a)['code']=='Timeout'
    assert b.call('actualTxnEnd',permitId=p)['code']=='Closed'
    assert b.call('drain',**a)['code']=='DrainedFenced'
    assert b.call('beginWrite',handle=u,dbUuid=b.db)['code']=='Stopped'
    assert b.call('end',handle=h)['code']=='Busy'
    b.call('end',handle=u); b.call('end',handle=h)
    assert b.call('drain',**a)['code']=='Drained'
    p=b.call('beginProtected',**a,dbUuid=b.db,kind='personal_destructive')['permitId']
    assert b.call('enterProtected',permitId=p)['grant']
    assert b.call('releaseStop',**a)['code']=='Busy'
    assert b.call('closeProtected',permitId=p)['code']=='Closed'
    assert b.call('releaseStop',**a)['code']=='Released'

def replay(b):
    h=b.call('enterOrCoalesceDriver',dbUuid=b.db)['handle']; a=b.args('enterUnit',handle=h)
    assert b.send('enterUnit',a)['grant']
    r=b.send('enterUnit',a); assert not r['grant'] and r['replayed']
    assert not b.call('enterUnit',handle=h)['grant']
    p=b.call('beginWrite',handle=h,dbUuid=b.db)['permitId']; a=b.args('enterWrite',permitId=p)
    assert b.send('enterWrite',a)['grant']; assert not b.send('enterWrite',a)['grant']
    assert b.send('actualTxnEnd',a)['error']=='Invalid'
    assert b.send('actualTxnEnd',b.args('actualTxnEnd',permitId=p),uid())['error']=='Foreign'

def expiry(b):
    stop=b.stop(1000); a=b.bargs(stop)
    p=b.call('beginProtected',**a,dbUuid=b.db,kind='personal_destructive')['permitId']
    assert b.call('enterProtected',permitId=p)['grant']
    b.raw({'op':'clock','by':1001})
    assert b.stop()['code']=='Busy'; assert b.call('releaseStop',**a)['code']=='Busy'
    b.raw({'op':'detach','engine':b.engine})
    assert b.stop()['code']=='Busy'
    b.call('closeProtected',permitId=p)
    nxt=b.stop(); assert nxt['barrierId']!=stop['barrierId'] and nxt['generation']>stop['generation']

def unused(b):
    stop=b.stop(1000); a=b.bargs(stop)
    p=b.call('beginProtected',**a,dbUuid=b.db,kind='personal_destructive')['permitId']
    b.raw({'op':'clock','by':1001}); b.stop()
    assert not b.call('enterProtected',permitId=p)['grant']
    assert b.call('beginProtected',**a,dbUuid=b.db,kind='db_reset')['error']=='InvalidTransition'

def uncovered(b):
    h=b.driver(); u=b.unit(h,False); b.raw({'op':'detach','engine':b.engine}); b.stop()
    b.raw({'op':'clock','by':999999}); nxt=b.stop()
    r=b.call('heartbeat',handle=u); assert r['code']=='Revoking' and r['cancelRequested']
    assert b.call('end',handle=h)['code']=='Busy'
    assert b.call('drain',**b.bargs(nxt))['code']=='Timeout'

def fenced(b):
    b.driver(); stop=b.stop(); a=b.bargs(stop)
    assert b.call('drain',**a)['code']=='DrainedFenced'
    for k in ['personal_destructive','db_reset']: assert b.call('beginProtected',**a,dbUuid=b.db,kind=k)['code']=='Busy'
    assert b.call('beginProtected',**a,dbUuid=b.db,kind='community_prepare')['code']=='Granted'

def reset(b):
    h=b.driver(); b.call('end',handle=h); a=b.bargs(b.stop())
    p=b.call('beginProtected',**a,dbUuid=b.db,kind='db_reset')['permitId']
    b.call('enterProtected',permitId=p); new=uid()
    assert b.call('dbResetBegin',permitId=p,newDbUuid=new)['code']=='InProgress'
    assert b.call('enterOrCoalesceDriver',dbUuid=b.db)['error']=='StorageWait'
    assert b.call('dbResetComplete',permitId=p,newDbUuid=new)['code']=='Ready'
    b.call('closeProtected',permitId=p); b.call('releaseStop',**a)
    assert b.call('status')['boundDbUuid']==new
    assert b.call('enterOrCoalesceDriver',dbUuid=b.db)['error']=='Stale'

def retry(b):
    h=b.driver()
    for n in range(1,8):
        u=b.unit(h); b.call('end',handle=u)
        a=dict(handle=u,workIdentity='work',outcomeId=uid(),outcome='NoProgress',nowMs=1000000)
        r=b.call('recordUnitOutcome',**a)
        assert r['noProgressCount']==min(n,6) and r['retryAtMs']==1000000+min(30000*(2**(min(n,6)-1)),900000),r
        dup=b.call('recordUnitOutcome',**a); assert dup['noProgressCount']==r['noProgressCount']
    r=b.call('unitRetry',dbUuid=b.db,unit='U-R',workIdentity='work'); assert r['noProgressCount']==6
    u=b.unit(h); b.call('end',handle=u)
    b.call('recordUnitOutcome',handle=u,workIdentity='work',outcomeId=uid(),outcome='Progress',nowMs=1000000)
    assert b.call('unitRetry',dbUuid=b.db,unit='U-R',workIdentity='work')['noProgressCount']==0

def plan(b):
    h=b.driver(); p=b.call('acquirePlanner',handle=h)
    args=dict(handle=h,dbUuid=b.db,semantic='Ready',sampleNowMs=1000000,constraints={'batteryNotLow':False})
    first=b.call('publishPlan',**args)['ticket']; args['sampleNowMs']+=5000
    assert b.call('publishPlan',**args)['ticket']==first
    b.call('requestEvaluation',dbUuid=b.db,eventId=uid())
    assert b.call('finishDriverWithPlan',**args,sampleRevision=p['sampleRevision'],resourcesEnded=True)['code']=='RetryPlan'
    p=b.call('acquirePlanner',handle=h)
    assert b.call('finishDriverWithPlan',**args,sampleRevision=p['sampleRevision'],resourcesEnded=True)['code']=='Published'
    assert b.call('repairPendingDeliveries',limit=20)['code']=='ScheduleWait'
    b.driver()

def fault(b):
    h=b.driver(); b.raw({'op':'fault'})
    assert b.call('beginWrite',handle=h,dbUuid=b.db)['error']=='Fault'
    assert b.call('status')['error']=='Fault'

def unchanged_observation(b):
    path=b.root/'campaign_control_v1.json'
    before=path.read_bytes(); inode=path.stat().st_ino
    for _ in range(4):
        assert b.call('status')['code']=='Ready'
        assert b.call('unitRetry',dbUuid=b.db,unit='U-R',workIdentity='absent')['code']=='Ready'
    assert path.read_bytes()==before and path.stat().st_ino==inode
    b.stop(1000); inode=path.stat().st_ino
    b.raw({'op':'clock','by':1001})
    assert b.call('status')['barrier']['state']=='Stale'
    assert path.stat().st_ino!=inode
    assert next(iter(json.loads(path.read_text())['barrier'].values()))['state']=='Stale'

scenario('unchangedReadsDoNotReplaceSnapshotButExpiryPersists',unchanged_observation)

def reply_isolation(b):
    b.stop(1000)
    b.raw({'op':'capture','engine':b.engine})
    b.raw({'op':'clock','by':1001})
    assert b.call('status')['barrier']['state']=='Stale'
    assert b.raw({'op':'captured'})['barrier']['state']=='Held'

scenario('asynchronousReplyIsIsolatedFromLaterMutations',reply_isolation)

def owner_bytes(b):
    a=b.call('acquireStop',ownerId='\u00e9',ttlMs=30000)
    assert a['code']=='Held'
    assert b.call('acquireStop',ownerId='e\u0301',ttlMs=30000)['code']=='Busy'
    assert b.call('releaseStop',barrierId=a['barrierId'],ownerId='e\u0301',generation=a['generation'])['error']=='Foreign'
    assert b.call('releaseStop',barrierId=a['barrierId'],ownerId='\u00e9',generation=a['generation'])['code']=='Released'

scenario('ownerIdentityUsesExactBytesLikeAndroid',owner_bytes)

def g0(b):
    assert b.send('status',{'protocol':True})['error']=='Invalid'
    assert b.send('status',{'protocol':1,'extra':'unexpected'})['error']=='Invalid'
    assert b.send('unknown',{'protocol':1})['error']=='Unsupported'
    assert b.call('acquireStop',ownerId='owner',ttlMs=1000.0)['error']=='Invalid'
    assert b.call('enterOrCoalesceDriver',dbUuid='AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA')['error']=='Invalid'
    assert b.call('status')['code']=='Ready'

scenario('G0ExactFieldsTypesAndUuid',g0)

def capacity(b):
    h=b.driver()
    w=b.call('beginWrite',handle=h,dbUuid=b.db)['permitId']
    assert b.call('enterWrite',permitId=w)['grant']
    u=b.call('reserveUnit',dbUuid=b.db,parentHandle=h,unit='U-R',covered=True)['handle']
    b.raw({'op':'capacity'})
    r=b.call('enterUnit',handle=u); assert r['code']=='Stopped' and r['capacityWait']
    r=b.call('enterWrite',permitId=w); assert r['code']=='AlreadyEntered' and not r['grant']
    assert b.call('actualTxnEnd',permitId=w)['code']=='Closed'
    assert b.call('end',handle=h)['code']=='Ended'
    assert b.call('enterOrCoalesceDriver',dbUuid=b.db)['error']=='CapacityWait'

def owner_gone(b):
    b.raw({'op':'ownerGone'})
    assert b.call('status')['error']=='Fault'
    assert b.call('beginBootstrap')['error']=='Fault'

scenario('capacityStopsNewBodiesButAllowsActualClose',capacity)
scenario('ownerIdentityLossStickyFault',owner_gone)

for name,fn in [('normalWriteStopDrainAndActualEnd',normal),('responseLossCannotIssueSecondGrant',replay),('inUseProtectedSurvivesExpiryDetach',expiry),('unusedProtectedExpires',unused),('uncoveredRemainsActiveAfterDetach',uncovered),('fencedCannotAuthorizeDestruction',fenced),('resetRequiresProtection',reset),('retryOutcomeDedupeBackoffAndReset',retry),('planRevisionTicketAndScheduleWait',plan),('writeFailureStickyFault',fault)]: scenario(name,fn)

# Actual process exit/restart. Persistent ledger and OS owner are not mocked.
with tempfile.TemporaryDirectory(prefix='s2-restart-') as root:
    b=Backend(root); b.bind(); h=b.driver(); p=b.call('beginWrite',handle=h,dbUuid=b.db)['permitId']; b.call('enterWrite',permitId=p)
    epoch=b.status['ledgerEpoch']; old=b.status['processEpoch']; db=b.db
    b.p.kill(); b.p.wait(timeout=5)
    subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
    r=Backend(root)
    try:
        assert r.status['ledgerEpoch']==epoch and r.status['processEpoch']!=old and r.status['code']=='Recovering'
        assert r.status['lastRecovery']['permits']==1
        r.db=db; r.bind()
        assert r.call('actualTxnEnd',permitId=p)['error']=='Foreign'
        assert r.send('actualTxnEnd',dict(protocol=1,requestId=uid(),ledgerEpoch=epoch,processEpoch=old,permitId=p))['error']=='Stale'
    finally: r.close()
    print('PASS actual process death and recovery'); passed+=1
with tempfile.TemporaryDirectory(prefix='s2-schema-') as root:
    b=Backend(root); b.bind(); b.close()
    path=Path(root)/'campaign_control_v1.json'
    doc=json.loads(path.read_text()); doc['control']['schemaVersion']=2
    path.write_text(json.dumps(doc)); before=path.read_bytes()
    r=subprocess.run([str(out/'campaign-host'),root],capture_output=True,text=True,timeout=10)
    assert r.returncode==3 and json.loads(r.stdout)['bootError']=='Fault',r
    assert path.read_bytes()==before and not list(Path(root).glob('campaign-corrupt-*'))
    print('PASS future schema fails without resetting or rewriting'); passed+=1

with tempfile.TemporaryDirectory(prefix='s2-corrupt-') as root:
    path=Path(root)/'campaign_control_v1.json'; raw=b'{truncated snapshot'
    path.write_bytes(raw)
    b=Backend(root)
    try:
        assert b.status['code']=='Recovering'
        preserved=list(Path(root).glob('campaign-corrupt-*'))
        assert len(preserved)==1 and preserved[0].read_bytes()==raw
        b.bind()
    finally: b.close()
    print('PASS corrupt snapshot preserved before fresh recovery'); passed+=1

with tempfile.TemporaryDirectory(prefix='s2-inode-') as root:
    b=Backend(root); b.bind()
    try:
        path=Path(root)/'campaign_control_v1.json'
        before=path.read_bytes(); path.rename(Path(root)/'moved.json'); path.write_bytes(before)
        assert b.call('status')['error']=='Fault'
        assert b.call('status')['error']=='Fault'
    finally: b.close()
    print('PASS ledger path replacement causes sticky Fault'); passed+=1

for kind in ['retry_boolean_count','retry_string_time','intent_missing_due']:
    with tempfile.TemporaryDirectory(prefix='s2-stored-type-') as root:
        b=Backend(root); b.bind(); db=b.db; b.close()
        path=Path(root)/'campaign_control_v1.json'; doc=json.loads(path.read_text())
        if kind=='intent_missing_due':
            doc['intent']={'slot':{'id':'slot','dbUuid':db,'state':'Current','semantic':'At','constraints':{'batteryNotLow':False}}}
        else:
            doc['unit_retry']={'slot':{'id':'slot','dbUuid':db,'noProgressCount':False if kind=='retry_boolean_count' else 1,'retryAtMs':None if kind=='retry_boolean_count' else '1000000'}}
        path.write_text(json.dumps(doc)); before=path.read_bytes()
        r=subprocess.run([str(out/'campaign-host'),root],capture_output=True,text=True,timeout=10)
        assert r.returncode==3 and json.loads(r.stdout)['bootError']=='Fault',r
        assert path.read_bytes()==before and not list(Path(root).glob('campaign-corrupt-*'))
        print('PASS malformed stored field rejected without rewriting:',kind); passed+=1

print(f'{passed} scenarios PASS')
