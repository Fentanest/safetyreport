"""Native session/closure boundary only. Does not simulate a Dart completion collector or Android Worker."""
import json
from pathlib import Path
import subprocess
import tempfile
import uuid

root = Path(__file__).resolve().parents[3]
with tempfile.TemporaryDirectory(prefix='owned-session-host-') as directory:
    process = subprocess.Popen([str(root / '.agent-runs/control-v2-host/campaign-v2-host'), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def send(value):
        process.stdin.write(json.dumps(value) + '\n');process.stdin.flush()
        reply = process.stdout.readline()
        assert reply, 'host exited before response'
        return json.loads(reply)
    def request(method, args):
        result = send(dict(method=method, args=args))
        assert 'code' not in result or 'accepted' not in result, result
        return result
    def native(method, payload):
        result = send(dict(op='native_request', args=dict(businessMethod=method, payload=payload)))
        assert result.get('disposition') == 'AcceptedMine', result
        return result['reply']['result']
    def notice(status, completion_id=None):
        return dict(protocol=2, ledgerEpoch=status['ledgerEpoch'], processEpoch=status['processEpoch'], rootId=status['rootId'], generation=status['generation'],
            producer='dartRoot', producerCapability=status['producerCapability'], sessionId=status['completionSession']['sessionId'], completionId=completion_id or str(uuid.uuid4()), ownerRevision=1)
    def finish(ready, completion_id, control, revision=1):
        s = ready['completionSession']
        return dict(outcome='not_eligible', completion=dict(sessionId=s['sessionId'], engineId=s['engineId'], runId=s['runId'], completionId=completion_id, ownerRevision=revision, control=control))
    try:
        created = send(dict(op='new_session', kind='worker', task='community-upload-wake-v3'))
        ready = send(dict(op='worker.ready'))
        assert ready['completionSession'] == created['currentSession'] and ready['controlBinding'] is None
        assert send(dict(op='snapshot'))['initialized'] is False
        legacy = send(dict(op='worker.finish', args=dict(outcome='executed', resourcesEnded=True)))
        assert legacy == dict(code='CompletionRequired', accepted=None, retryable=False), legacy
        completion = str(uuid.uuid4())
        assert send(dict(op='worker.finish', args=finish(ready, completion, 'unused')))['control'] == 'unused'
        assert send(dict(op='snapshot'))['initialized'] is False
        assert send(dict(method='status', args=dict(protocol=2)))['code'] == 'Foreign'
        assert send(dict(op='snapshot'))['initialized'] is False
        print('PASS actual native worker session: ready memory-only, boolean rejected, unused finish with zero ledger', flush=True)

        send(dict(op='new_session', kind='worker', task='community-upload-wake-v3'))
        ready = send(dict(op='worker.ready'))
        status = request('status', dict(protocol=2))
        assert status['completionSession'] == ready['completionSession']
        observed = send(dict(op='worker.ready'))
        assert observed['controlBinding'] == {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'generation', 'producerCapability']}
        database = str(uuid.uuid4())
        boot = native('beginBootstrap', {})
        native('bootstrapDbVerified', dict(capability=boot['capability'], dbUuid=database))
        parent = native('enterOrCoalesceDriver', dict(dbUuid=database))['handle']
        native('enterUnit', dict(handle=parent))
        packet = notice(status)
        pending = send(dict(method='finishOwnedScope', args=packet))
        assert pending['code'] == 'CompletionPending' and pending['accepted'] is None, pending
        assert send(dict(op='snapshot'))['rootCount'] == 1
        assert send(dict(op='native_request', args=dict(businessMethod='enterOrCoalesceDriver', payload=dict(dbUuid=database))))['code'] == 'CompletionPending'
        native('end', dict(handle=parent))
        ack = request('finishOwnedScope', packet)
        assert ack['disposition'] == 'OwnedScopeClosed'
        assert request('finishOwnedScope', packet) == ack
        bad = send(dict(method='finishOwnedScope', args=dict(packet, ownerRevision=2)))
        assert bad['code'] == 'CompletionMismatch', bad
        assert send(dict(op='snapshot'))['rootCount'] == 0
        assert send(dict(op='worker.finish', args=finish(ready, packet['completionId'], 'closed')))['control'] == 'closed'
        print('PASS actual native closure: matching ready/status, live resource denial, same-ID retry/cached ACK, terminal rows0', flush=True)

        for i in range(1000):
            send(dict(op='new_session', kind='engine'))
            status = request('status', dict(protocol=2))
            ack = request('finishOwnedScope', notice(status))
            assert ack['disposition'] == 'OwnedScopeClosed'
        snapshot = send(dict(op='currentSession'))
        assert snapshot['rootCount'] == 0 and snapshot['rows']['request_producer'] == 0 and snapshot['activeSessionCount'] == 1, snapshot
        print('PASS 1000 actual native engine sessions: stream/producer rows0, host live-session registry1; Dart collector not asserted', flush=True)
    finally:
        process.stdin.close()
        assert process.wait(timeout=20) == 0
