"""ENGINE-ORPHAN §5 source-lost disposition over the REAL Android channel (Robolectric host).

1000 engines each obtain the bootstrap through the ordinary ticket path, sometimes lose the consume/ACK
reply (receipt left), and are destroyed by the PRODUCTION channel detach. Every such bootstrap-only root is
closed by native source-lost disposition in the same process: request_stream/producer/head/receipt rows 0.
A root with unproven coverage keeps its rows: a staged-but-unexecuted head, or an unlabelled issued ticket
(purpose absent = UNKNOWN, D240). No expected value enters the host.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[3]
launcher = Path(os.environ.get('ENGINE_ORPHAN_LAUNCHER', str(ROOT / '.agent-runs/control-recovery-host/campaign-recovery-host')))
N = int(os.environ.get('ENGINE_ORPHAN_ROOTS', '1000'))

with tempfile.TemporaryDirectory(prefix='engine-orphan-rootgc-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
    process = subprocess.Popen([str(launcher), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True)

    def send(value):
        process.stdin.write(json.dumps(value) + '\n'); process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'native host exited'
        return json.loads(line)

    def rpc(method, args):
        return send(dict(method=method, args=args))

    def ticket(status, consumer=None):
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=status['nextIntentOrdinal']['work'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=consumer or str(uuid.uuid4()))
        return rpc('issueIntentTicket', args)['ticket']

    def bootstrap(lose_ack):
        status = rpc('status', dict(protocol=2))
        staged = rpc('stageRequest', dict(ticket=ticket(status), expectedNext=status['lanes']['work']['nextSeq'],
                                          command=dict(businessMethod='beginBootstrap', payload={})))
        reply = rpc('executeRequest', dict(handle=staged['handle']))
        if not lose_ack:
            rpc('consumeRequest', dict(handle=staged['handle'], consumption='metadata_registered'))
            rpc('ackRequest', dict(handle=staged['handle']))
        return reply['reply']['result']['code']

    def rows():
        c = send(dict(op='counts'))
        return {k: c[k] for k in ['request_stream', 'request_producer', 'request_head', 'operation_receipt']}

    try:
        codes = {}
        for i in range(N):
            if i:
                send(dict(op='new_session', kind='engine'))
            code = bootstrap(lose_ack=i % 2 == 1)
            codes[code] = codes.get(code, 0) + 1
            send(dict(op='detach'))
        after = rows()
        print('OBSERVED ' + json.dumps(dict(engines=N, codes=codes, rowsAfter=after), sort_keys=True), flush=True)
        assert codes.get('Granted') == N, codes
        assert after == dict(request_stream=0, request_producer=0, request_head=0, operation_receipt=0), after

        # Unproven coverage keeps the root (never auto-released).
        send(dict(op='new_session', kind='engine'))
        status = rpc('status', dict(protocol=2))
        rpc('stageRequest', dict(ticket=ticket(status), expectedNext=status['lanes']['work']['nextSeq'],
                                 command=dict(businessMethod='beginBootstrap', payload={})))
        send(dict(op='detach'))
        staged_kept = rows()
        send(dict(op='new_session', kind='engine'))
        ticket(rpc('status', dict(protocol=2)))  # unlabelled issued ticket, never staged
        send(dict(op='detach'))
        unlabelled_kept = rows()
        print('OBSERVED ' + json.dumps(dict(stagedHeadKept=staged_kept, unlabelledTicketKept=unlabelled_kept), sort_keys=True), flush=True)
        assert staged_kept['request_stream'] == 1 and staged_kept['request_head'] == 1, staged_kept
        assert unlabelled_kept['request_stream'] == 2, unlabelled_kept
        # A detached root that still references a live resource of its engine (a native-dispatcher participant,
        # no stage so no latch) is NOT bootstrap-only: it is kept with its participant.
        send(dict(op='new_session', kind='engine'))
        st = rpc('status', dict(protocol=2))
        consumer = str(uuid.uuid4())
        staged = rpc('stageRequest', dict(ticket=ticket(st, consumer), expectedNext=st['lanes']['work']['nextSeq'],
                                          command=dict(businessMethod='beginBootstrap', payload={})))
        cap = rpc('executeRequest', dict(handle=staged['handle']))['reply']['result']['capability']
        rpc('consumeRequest', dict(handle=staged['handle'], consumption='metadata_registered'))
        rpc('ackRequest', dict(handle=staged['handle']))
        db = str(uuid.uuid4())
        st = rpc('status', dict(protocol=2))
        args = {k: st[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='settle', intentOrdinal=st['nextIntentOrdinal']['settle'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=consumer)
        verify = rpc('stageRequest', dict(ticket=rpc('issueIntentTicket', args)['ticket'], expectedNext=st['lanes']['settle']['nextSeq'],
                                          command=dict(businessMethod='bootstrapDbVerified', payload=dict(capability=cap, dbUuid=db))))
        vr = rpc('executeRequest', dict(handle=verify.get('handle')))
        assert vr.get('reply', {}).get('result', {}).get('code') == 'Ready', (verify, vr)
        rpc('consumeRequest', dict(handle=verify['handle'], consumption='cleanup_confirmed'))
        rpc('ackRequest', dict(handle=verify['handle']))
        held = send(dict(op='native_request', args=dict(businessMethod='enterOrCoalesceDriver', payload=dict(dbUuid=db))))
        assert held['reply']['result']['code'] == 'Reserved', held
        before = rows()
        send(dict(op='detach'))
        resource_kept = rows()
        participants = send(dict(op='counts'))['participant']
        print('OBSERVED ' + json.dumps(dict(liveResourceRootKept=resource_kept, participants=participants), sort_keys=True), flush=True)
        assert resource_kept['request_stream'] == before['request_stream'] and participants >= 1, (before, resource_kept, participants)
        print(f'PASS android source-lost: {N} bootstrap-only roots closed in-process (rows 0); unproven and live-resource roots kept', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=120)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
