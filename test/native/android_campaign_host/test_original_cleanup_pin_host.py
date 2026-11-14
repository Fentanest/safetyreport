"""Observe actual Reserved stop -> allocation ACK -> original cleanup on a native host."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import uuid
ROOT=Path(__file__).resolve().parents[3]
backend=sys.argv[1] if len(sys.argv)>1 else 'kernel'
assert backend in ('kernel','android')
launcher=ROOT/('.agent-runs/control-recovery-host/campaign-recovery-host' if backend=='android' else '.agent-runs/control-v2-host/campaign-v2-host')
with tempfile.TemporaryDirectory(prefix='original-cleanup-host-') as raw,tempfile.TemporaryFile(mode='w+') as errors:
    directory=Path(raw)
    process=subprocess.Popen([str(launcher),raw],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=errors,text=True)
    def send(value):
        process.stdin.write(json.dumps(value)+'\n');process.stdin.flush();line=process.stdout.readline();assert line,'native host exited';return json.loads(line)
    def rpc(method,args):return send(dict(method=method,args=args))
    consumer=str(uuid.uuid4())
    def stage(method,payload):
        status=rpc('status',dict(protocol=2));lane='work' if method=='enterOrCoalesceDriver' else 'settle'
        args={k:status[k] for k in ['ledgerEpoch','processEpoch','rootId','producerCapability']}
        args.update(protocol=2,producer='dartRoot',lane=lane,intentOrdinal=status['nextIntentOrdinal'][lane],intentNonce=str(uuid.uuid4()),consumerOwner=consumer)
        ticket=rpc('issueIntentTicket',args)['ticket']
        return ticket,rpc('stageRequest',dict(ticket=ticket,expectedNext=status['lanes'][lane]['nextSeq'],command=dict(businessMethod=method,payload=payload)))['handle']
    def ack(handle,consumption='observed'):
        assert rpc('consumeRequest',dict(handle=handle,consumption=consumption))['disposition']=='Consumed'
        assert rpc('ackRequest',dict(handle=handle))['disposition']=='Acked'
    def native(method,**payload):return send(dict(op='native_request',args=dict(businessMethod=method,payload=payload)))['reply']['result']
    def participant(id):
        file=directory/('campaign_control_v1.db' if backend=='android' else 'android-control.db')
        with sqlite3.connect('file:'+str(file)+'?mode=ro',uri=True) as db:
            row=db.execute('SELECT body FROM participant WHERE id=?',(id,)).fetchone()
            return None if row is None else json.loads(row[0])
    try:
        d=str(uuid.uuid4());boot=native('beginBootstrap');native('bootstrapDbVerified',capability=boot['capability'],dbUuid=d)
        ticket,handle=stage('enterOrCoalesceDriver',dict(dbUuid=d))
        committed=rpc('executeRequest',dict(handle=handle));id=committed['reply']['result']['handle']
        before=participant(id)['state'];send(dict(op='stop_admission'));after_stop=participant(id)['state']
        rejected=rpc('cancelUnaccepted',dict(ticket=ticket,unassignedPhase='cancel'))
        assert rejected['code']=='InvalidTransition' and rejected['accepted'] is False
        replay=rpc('resolveRequest',dict(ticket=ticket,expectedNext=handle['seq']))
        assert replay['reply']['result']['code']=='Reserved' and replay['reply']['result']['grant'] is False
        ack(handle,'reservation_owned');after_ack=participant(id)
        _,cleanup=stage('finishDriverWithoutPlan',dict(handle=id,resourcesEnded=True,outcome='stopped'))
        ended=rpc('executeRequest',dict(handle=cleanup))
        if ended.get('disposition')=='AcceptedMine':ack(cleanup)
        facts=dict(backend=backend,stateBeforeStop=before,stateAfterStop=after_stop,participantAfterReplayAck=int(after_ack is not None),cleanupReply=ended.get('code',ended.get('reply',{}).get('result',{}).get('code')),participantAfterCleanup=int(participant(id) is not None))
        print(json.dumps(facts),flush=True)
        if os.environ.get('CLEANUP_PIN_FACTS'):Path(os.environ['CLEANUP_PIN_FACTS']).write_text(json.dumps(facts,indent=2)+'\n')
        assert before=='Reserved' and after_stop=='Ended'
        assert after_ack is not None,'allocation ACK collected the original cleanup obligation'
        assert ended['reply']['result']['code']=='Ended' and participant(id) is None
        print('PASS native execute winner: original cleanup pin survives allocation ACK; authenticated cleanup then GC',flush=True)
    finally:
        process.stdin.close();code=process.wait(timeout=30)
        if code:errors.seek(0);print(errors.read()[-5000:])
        assert code==0
