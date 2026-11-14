"""Exercise the real JSON-lines v2 host; no expected values enter native code."""
import json
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[3]
with tempfile.TemporaryDirectory(prefix='campaign-v2-host-') as directory:
    process = subprocess.Popen([str(root / '.agent-runs/control-v2-host/campaign-v2-host'), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def send(value):
        process.stdin.write(json.dumps(value) + '\n')
        process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'host exited before reply'
        return json.loads(line)
    def rpc(method, args):
        value = send(dict(method=method, args=args))
        assert 'accepted' not in value or 'code' not in value, value
        return value
    owners = {}
    def ticket(lane, consumer=None):
        status = rpc('status', dict(protocol=2))
        import uuid
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', intentOrdinal=status['nextIntentOrdinal'][lane], intentNonce=str(uuid.uuid4()), consumerOwner=consumer or str(uuid.uuid4()), lane=lane)
        return rpc('issueIntentTicket', args)['ticket']
    def command(method, payload, lane):
        consumer = next((owners[payload[k]] for k in ['handle','permitId','barrierId','capability','parentHandle'] if k in payload and payload[k] in owners), None)
        t = ticket(lane, consumer)
        status = rpc('status', dict(protocol=2))
        h = rpc('stageRequest', dict(ticket=t, expectedNext=status['lanes'][lane]['nextSeq'], command=dict(businessMethod=method, payload=payload)))['handle']
        reply = rpc('executeRequest', dict(handle=h))
        assert rpc('executeRequest', dict(handle=h))['reply']['result']['replayed'] is True
        assert rpc('consumeRequest', dict(handle=h, consumption='metadata_registered'))['disposition'] == 'Consumed'
        assert rpc('ackRequest', dict(handle=h))['disposition'] == 'Acked'
        assert rpc('ackRequest', dict(handle=h))['disposition'] == 'AlreadyAcked'
        assert send(dict(method='executeRequest', args=dict(handle=h))) == dict(code='Retired', accepted=False, retryable=False)
        result = reply['reply']['result']
        for key in ['handle', 'permitId', 'barrierId', 'capability']:
            if key in result:
                owners[result[key]] = t['consumerOwner']
        if method in ['end', 'actualTxnEnd', 'abandonWrite', 'closeProtected', 'releaseStop', 'bootstrapDbVerified', 'bootstrapActualEnd', 'finishDriverWithoutPlan']:
            for key in ['handle','permitId','barrierId','capability']:
                if key in payload:
                    owners.pop(payload[key], None)
        return result
    try:
        initial = send(dict(op='snapshot'))
        assert initial['initialized'] is False and initial['controlFilePresent'] is False and initial['rows'] is None and initial['lanes'] is None, initial
        bad = send(dict(method='status', args=dict(protocol=1)))
        assert bad == dict(code='Invalid', accepted=False, retryable=False), bad
        assert send(dict(op='snapshot'))['initialized'] is False
        bootstrap = command('beginBootstrap', {}, 'work')
        import uuid
        database = str(uuid.uuid4())
        command('bootstrapDbVerified', dict(capability=bootstrap['capability'], dbUuid=database), 'settle')
        for _ in range(25):
            parent = command('enterOrCoalesceDriver', dict(dbUuid=database), 'work')['handle']
            assert command('enterUnit', dict(handle=parent), 'work')['grant'] is True
            child = command('reserveUnit', dict(dbUuid=database, parentHandle=parent, unit='U-M2', covered=True), 'work')['handle']
            assert command('enterUnit', dict(handle=child), 'work')['grant'] is True
            permit = command('beginWrite', dict(handle=child, dbUuid=database), 'work')['permitId']
            assert command('enterWrite', dict(permitId=permit), 'work')['grant'] is True
            before = rpc('status', dict(protocol=2))
            native = send(dict(op='native_request', args=dict(businessMethod='enterOrCoalesceDriver', payload=dict(dbUuid=database))))
            assert native['reply']['result']['code'] == 'Coalesced', native
            after = rpc('status', dict(protocol=2))
            assert after['lanes']['work']['acceptedThrough'] == before['lanes']['work']['acceptedThrough'] + 1
            command('actualTxnEnd', dict(permitId=permit), 'settle')
            command('end', dict(handle=child), 'settle')
            command('finishDriverWithoutPlan', dict(handle=parent, resourcesEnded=True, outcome='yield'), 'settle')
        assert owners == {}, owners
        snapshot = send(dict(op='snapshot'))
        assert snapshot['rows']['operation_receipt'] == snapshot['rows']['request_head'] == snapshot['rows']['evaluation_event'] == 0
        assert snapshot['lanes']['work']['headState'] == 'empty'
        print('PASS host v2: bootstrap/two lanes, execute/ACK loss+retired replay, 25 retained auth/write cycles bounded, nativeDispatcher shared sequence, typed G0 error; no retired evaluation RPC')
    finally:
        process.stdin.close()
        assert process.wait(timeout=10) == 0
