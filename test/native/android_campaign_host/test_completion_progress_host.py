"""Actual native queue/gates and event delivery; actual Dart source receipt is a separate executor."""
import hashlib
import json
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT=Path(__file__).resolve().parents[3]
backend=sys.argv[1] if len(sys.argv)>1 else 'kernel';assert backend in ('kernel','android')
launcher=ROOT/('.agent-runs/control-recovery-host/campaign-recovery-host' if backend=='android' else '.agent-runs/control-v2-host/campaign-v2-host')
with tempfile.TemporaryDirectory(prefix='completion-progress-host-') as directory,tempfile.TemporaryFile(mode='w+') as errors:
    process=subprocess.Popen([str(launcher),directory],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=errors,text=True)
    normal=queue.Queue();controls=queue.Queue()
    def read():
        for line in process.stdout:
            value=json.loads(line);(controls if 'testOp' in value else normal).put(value)
    threading.Thread(target=read,daemon=True).start()
    def write(value):process.stdin.write(json.dumps(value)+'\n');process.stdin.flush()
    def rpc(method,args):write(dict(method=method,args=args));return normal.get(timeout=30)
    def op(name,**args):
        write(dict(op=name,**args));value=controls.get(timeout=10);assert value['testOp']==name,value;return value
    def normal_op(name,**args):write(dict(op=name,**args));return normal.get(timeout=30)
    def wait_event(terminal=False):
        until=time.monotonic()+15
        while time.monotonic()<until:
            for delivery in op('progress_events')['events']:
                event=delivery['event']
                if bool(event.get('terminalResult'))==terminal:return delivery
                ack(delivery,'Received')
            time.sleep(.02) # test transport receive loop, never a product finish/state query
        raise AssertionError('native event missing')
    def ack(delivery,disposition):
        event=delivery['event'];value={k:event[k] for k in ['sessionId','engineId','runId','revision']}
        value.update(kind='completionProgressAck',protocol=2,disposition=disposition)
        return op('progress_ack',deliveryId=delivery['deliveryId'],ack=value)
    try:
        normal_op('new_session',kind='worker',task='community-upload-wake-v3')
        ready=normal_op('worker.ready');descriptor=ready['completionSession'];op('progress_subscribe')
        status=rpc('status',dict(protocol=2))
        completion=str(uuid.uuid4());notice={k:status[k] for k in ['ledgerEpoch','processEpoch','rootId','generation','producerCapability']}
        notice.update(protocol=2,producer='dartRoot',sessionId=descriptor['sessionId'],completionId=completion,ownerRevision=1)
        assert rpc('finishOwnedScope',notice)['disposition']=='OwnedScopeClosed'
        ack(wait_event(),'Received')
        packet=dict(outcome='not_eligible',completion=dict(sessionId=descriptor['sessionId'],engineId=descriptor['engineId'],runId=descriptor['runId'],completionId=completion,ownerRevision=1,control='closed'))
        head=op('serial_hold')['gateId']
        write(dict(op='worker.finish',args=packet))
        until=time.monotonic()+10
        while op('progress_snapshot')['queued']<2:
            assert time.monotonic()<until;time.sleep(.01)
        tail=op('serial_hold')['gateId'];op('serial_release',gateId=head)
        pending=normal.get(timeout=20);assert pending['code']=='CompletionPending' and pending['accepted'] is None,pending
        assert normal_op('snapshot')['controlState']['scopeClosed'] is True
        # The next actual finish is queued behind the held tail. The reader can
        # still release it out of band; no injected queue count or Pending value.
        write(dict(op='worker.finish',args=packet));op('serial_release',gateId=tail)
        lost_rpc_reply=normal.get(timeout=20);assert lost_rpc_reply['control']=='closed'
        event1=wait_event(True) # its native callback is deliberately left hanging
        event2=wait_event(True)
        assert event1['event']==event2['event']
        result=event2['event']['terminalResult'];canonical=json.dumps(packet,sort_keys=True,separators=(',',':'),ensure_ascii=False)
        assert result['packetDigest']==hashlib.sha256(canonical.encode()).hexdigest()
        assert result['reply']==lost_rpc_reply and result['completionKind']=='worker'
        ack(event2,'Received');assert op('progress_snapshot')['mailbox']['resultDeliveryPending']
        event3=wait_event(True);assert event3['event']==event1['event'] # same result after scheduling ACK
        # A source ResultReceived can itself be lost: no response is forwarded.
        event4=wait_event(True);assert event4['event']==event1['event'];ack(event4,'ResultReceived')
        snapshot=op('progress_snapshot');assert not snapshot['mailbox']['resultDeliveryPending']
        assert snapshot['mailbox']['terminalRevision']==event1['event']['revision']
        assert normal_op('counts')['request_stream']==0
        print(f'PASS {backend}: actual rootClosed/saved finish Pending, OOB FIFO gates, fixed terminal reply/digest, hanging+finite event/ACK loss, Received keeps pin, ResultReceived clears',flush=True)
    finally:
        process.stdin.close();code=process.wait(timeout=30)
        if code:errors.seek(0);print(errors.read()[-6000:])
        assert code==0
