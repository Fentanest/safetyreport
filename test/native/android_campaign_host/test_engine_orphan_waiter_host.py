"""ENGINE-ORPHAN 4.1 waiter over the REAL Android channel + REAL storage plugin (Robolectric host).

B waits through `awaitBootstrapAvailability` while A's detached ActiveIo record is held. Values:
- registration returns at once (deferred reply pending), the session serial is not blocked (B status works);
- a replaced delivery attempt of the SAME waiter ends CompletionUnavailable, the newer one stays pending;
- a different waiterId of the same generation is Retired; a higher generation while pending is Busy;
- helper scope evidence → A's row removed by a committed transition → B's current attempt gets ONE
  BootstrapAvailable{waiterId,generation}; re-observing the same waiter returns the retained result;
- B then retries its original preparation and is Granted; after that a new generation is accepted;
- C's pending waiter ends CompletionUnavailable when C's engine detaches (W2).
No expected value enters the host.
"""
import json
from pathlib import Path
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[3]
import os
launcher = Path(os.environ.get('ENGINE_ORPHAN_LAUNCHER', str(ROOT / '.agent-runs/control-recovery-host/campaign-recovery-host')))
HOST_ID = 'abcdef12'
RID = 11

with tempfile.TemporaryDirectory(prefix='engine-orphan-waiter-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
    process = subprocess.Popen([str(launcher), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True)

    def send(value):
        process.stdin.write(json.dumps(value) + '\n'); process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'native host exited'
        return json.loads(line)

    def rpc(method, args):
        return send(dict(method=method, args=args))

    def storage(method, **args):
        return send(dict(op='storage_call', method=method, args=args))

    def wait_send(waiter, generation):
        return send(dict(op='async_send', method='awaitBootstrapAvailability', args=dict(protocol=2, waiterId=waiter, generation=generation)))['id']

    def wait_result(handle, session=None):
        """Snapshot: the reply so far, or {'pending': True} (used only to assert that nothing was delivered)."""
        return send(dict(op='async_result', id=handle, **({'sessionId': session} if session else {})))

    def delivered(handle, session=None):
        """A reply this test expects: waits until native delivers it (async), never a fixed short window."""
        return send(dict(op='async_await', id=handle, **({'sessionId': session} if session else {})))

    def begin_bootstrap():
        status = rpc('status', dict(protocol=2))
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=status['nextIntentOrdinal']['work'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()))
        issued = rpc('issueIntentTicket', args)
        staged = rpc('stageRequest', dict(ticket=issued['ticket'], expectedNext=status['lanes']['work']['nextSeq'],
                                          command=dict(businessMethod='beginBootstrap', payload={})))
        reply = rpc('executeRequest', dict(handle=staged['handle']))
        rpc('consumeRequest', dict(handle=staged['handle'], consumption='metadata_registered'))
        rpc('ackRequest', dict(handle=staged['handle']))
        return reply['reply']['result']

    try:
        community = send(dict(op='db_path', name='community.db'))['path']
        cap = begin_bootstrap()['capability']
        send(dict(op='storage_attach'))
        assert isinstance(storage('dbConnect', path=community, role='activity', hostId=HOST_ID, scopeReservation=RID, controlBootstrap=cap)['value'], str)
        send(dict(op='detach')); send(dict(op='storage_detach'))

        b = send(dict(op='new_session', kind='engine'))['currentSession']['sessionId']
        send(dict(op='storage_attach'))
        assert begin_bootstrap()['code'] == 'Busy'
        w1 = str(uuid.uuid4())
        first = wait_send(w1, 1)
        r0 = wait_result(first)
        assert r0 == dict(pending=True), r0
        assert 'rootId' in rpc('status', dict(protocol=2)), 'session serial must not be blocked by the waiter'
        second = wait_send(w1, 1)  # delivery retry of the SAME waiter
        replaced = delivered(first)
        assert replaced.get('code') == 'CompletionUnavailable', replaced
        assert wait_result(second) == dict(pending=True)
        retired = delivered(wait_send(str(uuid.uuid4()), 1))
        busy = delivered(wait_send(str(uuid.uuid4()), 2))
        assert retired.get('code') == 'Retired' and busy.get('code') == 'Busy', (retired, busy)
        assert begin_bootstrap()['code'] == 'Busy'

        claim = storage('dbReclaimClaim', path=community)['claimId']
        a_owner = next(o for o in storage('dbDetachedOwners', path=community)['value'] if o['scopes'])['owner']
        assert storage('dbReclaimFinish', claimId=claim, owner=a_owner, path=community, hostId=HOST_ID, closedIds=[], closedScopes=[RID])['value'] == 1
        woke = delivered(second)
        assert woke == dict(disposition='BootstrapAvailable', grant=False, waiterId=w1, generation=1), woke
        again = delivered(wait_send(w1, 1))
        assert again == woke, 'same waiter re-observed returns the retained outcome'
        assert begin_bootstrap()['code'] == 'Granted'
        nxt = delivered(wait_send(str(uuid.uuid4()), 2))
        assert nxt.get('disposition') == 'BootstrapAvailable', 'own row → available at once (new generation accepted)'

        # W2: C waits on B's live row; C's engine detaches → its waiter ends unavailable.
        c = send(dict(op='new_session', kind='engine'))['currentSession']['sessionId']
        assert begin_bootstrap()['code'] == 'Busy'
        c_wait = wait_send(str(uuid.uuid4()), 1)
        assert wait_result(c_wait, c) == dict(pending=True)
        send(dict(op='detach'))
        ended = delivered(c_wait, c)
        assert ended.get('code') == 'CompletionUnavailable', ended
        # W2: a live engine's own stopAdmission (deadline/onStopped) also ends its waiter.
        d = send(dict(op='new_session', kind='engine'))['currentSession']['sessionId']
        assert begin_bootstrap()['code'] == 'Busy'
        d_wait = wait_send(str(uuid.uuid4()), 1)
        assert wait_result(d_wait, d) == dict(pending=True)
        send(dict(op='stop_admission'))
        stopped = delivered(d_wait, d)
        assert stopped.get('code') == 'CompletionUnavailable', stopped
        print('PASS android waiter: non-blocking registration, attempt replacement, Retired/Busy fence, one wake from committed removal, re-observation, W2 unregister', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=60)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
