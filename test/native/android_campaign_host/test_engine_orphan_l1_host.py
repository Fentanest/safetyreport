"""ENGINE-ORPHAN §5 / L1 over the REAL Android channel (Robolectric host): the five unassigned-ticket cancel
cut points with a D240 purpose-bound ticket, each followed by the PRODUCTION channel detach. Native source-lost
disposition closes the root in the same process (root rows 0) — never recorded as Acked. Unlabelled tickets at
the same cuts keep their root (purpose absent = UNKNOWN; the retire/cancel latch). No expected value enters
the host.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[3]
launcher = Path(os.environ.get('ENGINE_ORPHAN_LAUNCHER', str(ROOT / '.agent-runs/control-recovery-host/campaign-recovery-host')))

with tempfile.TemporaryDirectory(prefix='engine-orphan-l1-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
    process = subprocess.Popen([str(launcher), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True)

    def send(value):
        process.stdin.write(json.dumps(value) + '\n'); process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'native host exited'
        return json.loads(line)

    def rpc(method, args):
        return send(dict(method=method, args=args))

    def rows():
        c = send(dict(op='counts'))
        keys = ['request_stream', 'request_producer', 'request_head', 'operation_receipt']
        return {k: c.get(k, 0) for k in keys}  # before the ledger exists: zero rows

    def issue(purpose):
        status = rpc('status', dict(protocol=2))
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=status['nextIntentOrdinal']['work'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()))
        if purpose:
            args['purpose'] = 'bootstrap'
        reply = rpc('issueIntentTicket', args)
        assert reply.get('disposition') == 'IssuedMine', reply
        return reply['ticket']

    def cancel(ticket, phase):
        reply = rpc('cancelUnaccepted', dict(ticket=ticket, unassignedPhase=phase))
        assert reply.get('disposition') in ('Cancelled', 'Acked'), (phase, reply)
        return reply

    cuts = {
        'issued_before_cancel': [],
        'cancel_committed_reply_lost': ['cancel'],
        'local_disposition_before_ack': ['cancel'],  # native state equals the previous cut; Dart side differs only
        'ack_committed_reply_lost': ['cancel', 'ack'],
    }
    try:
        observed = {}
        first = True
        for purpose in (True, False):
            for name, phases in cuts.items():
                if not first:
                    send(dict(op='new_session', kind='engine'))
                first = False
                before = rows()
                ticket = issue(purpose)
                if phases:
                    send(dict(op='stop_admission'))  # worker deadline/onStopped before cleanup (UNASSIGNED-CANCEL)
                for phase in phases:
                    cancel(ticket, phase)
                send(dict(op='detach'))
                after = rows()
                observed[f"{'purpose' if purpose else 'unlabelled'}:{name}"] = after['request_stream'] - before['request_stream']
        print('OBSERVED ' + json.dumps(observed, sort_keys=True), flush=True)
        # Each case's root is created by its first status call (after `before`): closed → delta 0, kept → delta 1.
        assert all(observed[f'purpose:{n}'] == 0 for n in cuts), observed
        assert all(observed[f'unlabelled:{n}'] == 1 for n in cuts), observed
        print('PASS android L1: purpose-bound unassigned tickets at every cancel/ack cut → root closed by source-lost disposition; unlabelled kept', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=120)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
