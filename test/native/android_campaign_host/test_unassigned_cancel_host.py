"""Real native session/SQLite observation. Dart collector/source proof is a separate executor."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[3]
backend = sys.argv[1] if len(sys.argv) > 1 else 'kernel'
assert backend in ('kernel', 'android')
launcher = ROOT / ('.agent-runs/control-recovery-host/campaign-recovery-host' if backend == 'android' else '.agent-runs/control-v2-host/campaign-v2-host')
with tempfile.TemporaryDirectory(prefix='unassigned-cancel-host-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
    process = subprocess.Popen([str(launcher), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True)
    def send(value):
        process.stdin.write(json.dumps(value) + '\n'); process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'native host exited'
        return json.loads(line)
    def call(method, args):
        return send(dict(method=method, args=args))
    try:
        send(dict(op='new_session', kind='worker', task='community-upload-wake-v3'))
        ready = send(dict(op='worker.ready'))
        status = call('status', dict(protocol=2))
        original = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        original.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=1, intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()))
        lost_issue = call('issueIntentTicket', original)  # real reply then discarded by caller
        assert lost_issue['disposition'] == 'IssuedMine'
        stopped = send(dict(op='stop_admission'))
        memory = stopped['controlState']
        assert memory['closing'] and memory['admissionClosed'] and not memory['detached']
        assert memory['producers']['dartRoot']['work']['current']
        replay = call('issueIntentTicket', original)
        assert replay == lost_issue
        assert call('issueIntentTicket', dict(original, intentNonce=str(uuid.uuid4())))['code'] == 'CompletionPending'
        assert call('issueIntentTicket', dict(original, intentOrdinal=2))['code'] == 'CompletionPending'
        ticket = replay['ticket']
        assert call('stageRequest', dict(ticket=ticket, expectedNext=1, command=dict(businessMethod='beginBootstrap', payload={})))['code'] == 'CompletionPending'
        cancelled = call('cancelUnaccepted', dict(ticket=ticket, unassignedPhase='cancel'))
        assert cancelled['disposition'] == 'Cancelled' and cancelled['accepted'] and not cancelled['grant']
        pending = send(dict(op='snapshot'))['controlState']['producers']['dartRoot']['work']
        assert pending == dict(issued=1, retired=1, current=False, assignedSeq=None, pendingCancel=True, cancelCache=True), pending
        assert call('cancelUnaccepted', dict(ticket=ticket, unassignedPhase='cancel')) == cancelled
        ack = call('cancelUnaccepted', dict(ticket=ticket, unassignedPhase='ack'))
        assert ack['disposition'] == 'Acked' and not ack['grant']
        assert call('cancelUnaccepted', dict(ticket=ticket, unassignedPhase='ack')) == ack
        assert call('cancelUnaccepted', dict(ticket=ticket, unassignedPhase='cancel')) == cancelled
        after = send(dict(op='snapshot'))['controlState']['producers']['dartRoot']['work']
        assert after['issued'] == 1 and not after['pendingCancel'] and not after['current']
        final = call('status', dict(protocol=2))
        assert final['lanes'] == status['lanes']
        packet = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'generation', 'producerCapability']}
        packet.update(protocol=2, producer='dartRoot', sessionId=status['completionSession']['sessionId'], completionId=str(uuid.uuid4()), ownerRevision=1)
        assert call('finishOwnedScope', packet)['disposition'] == 'OwnedScopeClosed'
        desc = ready['completionSession']
        finished = send(dict(op='worker.finish', args=dict(outcome='not_eligible', completion=dict(sessionId=desc['sessionId'], engineId=desc['engineId'], runId=desc['runId'], completionId=packet['completionId'], ownerRevision=1, control='closed'))))
        assert finished['control'] == 'closed'
        rows = send(dict(op='counts'))
        assert rows['request_stream'] == rows['request_producer'] == rows['request_head'] == rows['operation_receipt'] == 0
        print(f'PASS {backend}: actual stopAdmission, lost issue exact replay, cancel/ACK reply loss, cursor delta0, original closure/root rows0', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=30)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
        assert code == 0
