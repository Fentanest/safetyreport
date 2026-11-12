"""Same requests and assertions against actual Kotlin and Swift ledger code.

Kotlin uses unchanged Android sources over host JDBC SQLite; Swift uses S1 IO.
Neither transport manufactures grants/results. Android OS/native owner locks
are not covered by this host adapter.
"""
import json,subprocess,tempfile,uuid
from pathlib import Path
ROOT=Path(__file__).resolve().parents[3]
DB='22222222-2222-4222-8222-222222222222'
ENGINE='11111111-1111-4111-8111-111111111111'

def exercise(executable):
    with tempfile.TemporaryDirectory(prefix='retry-parity-') as root:
        p=subprocess.Popen([str(executable),root],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
        def raw(cmd):
            p.stdin.write(json.dumps(cmd)+'\n');p.stdin.flush()
            line=p.stdout.readline(); assert line, p.poll()
            return json.loads(line)
        status=raw({'method':'status','args':{'protocol':1},'engine':ENGINE})
        serial=0
        def call(method,**fields):
            nonlocal serial
            serial+=1
            args={'protocol':1}
            if method not in ['status','processIncarnation','unitRetry']:args['requestId']=f'eeeeeeee-eeee-4eee-8eee-{serial:012d}'
            if method not in ['status','processIncarnation','beginBootstrap']:args.update(ledgerEpoch=status['ledgerEpoch'],processEpoch=status['processEpoch'])
            args.update(fields)
            return raw({'method':method,'args':args,'engine':ENGINE})
        try:
            cap=call('beginBootstrap')['capability']
            assert call('bootstrapDbVerified',capability=cap,dbUuid=DB)['code']=='Ready'
            h=call('enterOrCoalesceDriver',dbUuid=DB)['handle']; assert call('enterUnit',handle=h)['grant']
            u=call('reserveUnit',dbUuid=DB,parentHandle=h,unit='U-R',covered=True)['handle']; assert call('enterUnit',handle=u)['grant']
            assert call('end',handle=u)['code']=='Ended'
            r=call('recordUnitOutcome',handle=u,workIdentity='same-work',outcomeId='33333333-3333-4333-8333-333333333333',outcome='NoProgress',nowMs=1000000)
            assert r['noProgressCount']==1 and r['retryAtMs']==1030000
            query={'dbUuid':DB,'unit':'U-R','workIdentity':'same-work'}
            before=call('unitRetry',**query)
            assert before['code']=='Ready' and before['grant'] is False
            assert raw({'op':'capacity'})['ok']
            assert call('enterOrCoalesceDriver',dbUuid=DB)['error']=='CapacityWait'
            after=call('unitRetry',**query)
            assert after==before, (before,after)
            absent=call('unitRetry',dbUuid=DB,unit='U-R',workIdentity='absent')
            assert absent=={'code':'Ready','grant':False,'noProgressCount':0},absent
            stale=call('unitRetry',dbUuid='44444444-4444-4444-8444-444444444444',unit='U-R',workIdentity='same-work')
            assert stale=={'error':'Stale'},stale
            return {'existing':after,'absent':absent,'stale':stale}
        finally:
            p.stdin.close();p.wait(timeout=10);assert p.returncode==0

results=[]
for name,path in [('Android Kotlin/JDBC',ROOT/'.agent-runs/ios-s2-review/toolchain/campaign-host'),('iOS Swift/S1',ROOT/'.agent-runs/ios-s2b/campaign-host')]:
    r=exercise(path);results.append(r); print('PASS',name,json.dumps(r,sort_keys=True))
assert results[0]==results[1],results
print('PASS same requests -> exactly equal unitRetry results before/after receipt pressure')
