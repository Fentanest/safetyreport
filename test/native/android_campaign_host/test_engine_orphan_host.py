"""ENGINE-ORPHAN reproduction over the real Android channel (Robolectric host).

Engine A obtains the original bootstrap capability through the ordinary Dart ticket path
(issue -> stage -> execute -> consume -> ACK), then the PRODUCTION CampaignControlChannel.detach()
runs (host op `detach`). Engine B in the SAME host OS process / same processEpoch / same ledgerEpoch
asks for its own bootstrap. Expected product requirement (RV-ENGINE-ORPHAN section 4/7): once A's
sealed scope has actually run down, B must be able to start preparation in the same process; time
alone must never release it. This script asserts the REQUIREMENT, so it fails until the fix exists.
No expected value enters the native host.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[3]
import os
launcher = Path(os.environ.get('ENGINE_ORPHAN_LAUNCHER', str(ROOT / '.agent-runs/control-recovery-host/campaign-recovery-host')))

with tempfile.TemporaryDirectory(prefix='engine-orphan-host-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
    process = subprocess.Popen([str(launcher), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True)

    def send(value):
        process.stdin.write(json.dumps(value) + '\n'); process.stdin.flush()
        line = process.stdout.readline()
        assert line, 'native host exited'
        return json.loads(line)

    def rpc(method, args):
        return send(dict(method=method, args=args))

    def begin_bootstrap():
        """Ordinary Dart path for beginBootstrap; returns the business result (Granted/Busy)."""
        status = rpc('status', dict(protocol=2))
        assert 'rootId' in status and 'accepted' not in status, status
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=status['nextIntentOrdinal']['work'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()))
        issued = rpc('issueIntentTicket', args)
        assert issued.get('disposition') == 'IssuedMine', issued
        staged = rpc('stageRequest', dict(ticket=issued['ticket'], expectedNext=status['lanes']['work']['nextSeq'],
                                          command=dict(businessMethod='beginBootstrap', payload={})))
        assert 'handle' in staged, staged
        reply = rpc('executeRequest', dict(handle=staged['handle']))
        assert reply.get('accepted') is True, reply
        assert rpc('consumeRequest', dict(handle=staged['handle'], consumption='metadata_registered'))['disposition'] == 'Consumed'
        assert rpc('ackRequest', dict(handle=staged['handle']))['disposition'] == 'Acked'
        return reply['reply']['result']

    try:
        a_session = send(dict(op='snapshot'))['currentSession']
        granted = begin_bootstrap()
        assert granted['code'] == 'Granted' and granted['grant'] is True, granted
        before = send(dict(op='snapshot'))
        assert before['ledger']['bootstrapPresent'] and before['ledger']['bootstrapEngineId'] == a_session['engineId'], before['ledger']

        detached = send(dict(op='detach'))  # production CampaignControlChannel.detach()
        assert detached['sessionDetached'] is True and detached['sessionClosing'] is True, detached
        after_detach = detached['ledger']

        created = send(dict(op='new_session', kind='engine'))
        assert created['currentSession']['engineId'] != a_session['engineId']
        b_first = begin_bootstrap()
        clocked = send(dict(op='clock', by=3600 * 1000))
        b_later = begin_bootstrap()
        final = send(dict(op='snapshot'))
        observed = dict(
            hostPidSame=before['hostPid'] == final['hostPid'],
            processEpochSame=before['ledger']['processEpoch'] == final['ledger']['processEpoch'],
            ledgerEpochSame=before['ledger']['ledgerEpoch'] == final['ledger']['ledgerEpoch'],
            elapsedAdvancedMs=clocked['elapsedRealtime'] - created['elapsedRealtime'],
            bootstrapAfterDetachPresent=after_detach['bootstrapPresent'],
            bootstrapOwnerAfterDetachIsA=after_detach['bootstrapEngineId'] == a_session['engineId'],
            bFirst=b_first['code'], bAfterOneHour=b_later['code'],
            bootstrapStillA=final['ledger']['bootstrapEngineId'] == a_session['engineId'],
            bootstrapOwnerIsB=final['ledger']['bootstrapEngineId'] == created['currentSession']['engineId'],
            health=final['ledger']['health'])
        print('OBSERVED ' + json.dumps(observed, sort_keys=True), flush=True)
        assert observed['hostPidSame'] and observed['processEpochSame'] and observed['ledgerEpochSame'], observed
        assert observed['elapsedAdvancedMs'] >= 3600 * 1000, observed
        # Requirement: A never admitted storage I/O (ReservedNoIo), so its sealed scope ran down at detach and B
        # obtains the bootstrap in the same process/epochs. B's own later request is Busy against B's live grant.
        assert 'Granted' in (b_first['code'], b_later['code']), 'ENGINE-ORPHAN: B stays Busy after production detach of A ' + json.dumps(observed, sort_keys=True)
        assert observed['bootstrapOwnerIsB'] and not observed['bootstrapStillA'], observed
        assert b_first['code'] == 'Granted' and b_later['code'] == 'Busy', observed
        print('PASS android: production detach of A, B Granted in the same process/epoch', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=60)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
