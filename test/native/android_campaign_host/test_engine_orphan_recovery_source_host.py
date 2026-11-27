"""A new engine cannot take over a recovery while the retired engine owns source I/O."""
import os
from pathlib import Path
import tempfile

import test_recovery_publish_process_cuts as recovery

HOST_ID = 'abcdef12'
SCOPE = 7


def run():
    recovery.HOST = Path(os.environ.get('ENGINE_ORPHAN_LAUNCHER', recovery.HOST))
    with tempfile.TemporaryDirectory(prefix='engine-orphan-recovery-source-') as directory:
        recovery.bound_ledger(directory)
        recovery.damage(directory, 'json')
        host = recovery.Host(directory)

        def storage(method, **args):
            return host.send(dict(op='storage_call', method=method, args=args))

        try:
            community = host.send(dict(op='db_path', name='community.db'))['path']
            initial = recovery.observe(host)
            assert initial['phase'] == 'awaiting_source', initial
            check = initial['sourceCheckId']
            assert host.send(dict(op='storage_attach'))['attached']
            body = dict(path=community, role='activity', hostId=HOST_ID, scopeReservation=SCOPE)
            lease = storage('dbConnect', **body, controlRecoverySource=check)
            assert isinstance(lease.get('value'), str), lease

            assert host.send(dict(op='detach'))['sessionDetached']
            assert host.send(dict(op='storage_detach'))['detached']
            host.send(dict(op='new_session', kind='engine'))
            assert host.send(dict(op='storage_attach'))['attached']
            held = recovery.observe(host)
            assert held.get('code') == 'CompletionPending', ('takeover before source drain', held)
            foreign = storage('dbConnect', **body, controlRecoverySource=check)
            assert foreign.get('storageError'), foreign
            assert storage('dbRelease', token=lease['value']).get('storageError')
            claim = storage('dbReclaimClaim', path=community)['claimId']
            owners = storage('dbDetachedOwners', path=community)['value']
            active = [owner for owner in owners if owner['scopes']]
            assert len(active) == 1 and active[0]['scopes'] == [dict(host=HOST_ID, id=SCOPE)], owners
            reclaim = dict(claimId=claim, owner=active[0]['owner'], path=community, hostId=HOST_ID, closedIds=[])
            assert storage('dbReclaimFinish', **reclaim, closedReservations=[SCOPE])['value'] == 0
            held = recovery.observe(host)
            assert held.get('code') == 'CompletionPending', ('reservation is not a source drain', held)
            released = storage('dbReclaimFinish', **reclaim, closedScopes=[SCOPE])['value']
            assert released == 1, released
            storage('dbReclaimDone', claimId=claim, released=released)

            resumed = recovery.observe(host)
            assert resumed['phase'] == 'awaiting_source', resumed
            assert resumed['sourceCheckId'] != check, resumed
            for key in ['recoveryId', 'candidateEpoch']:
                assert resumed[key] == initial[key], (key, initial, resumed)
            assert storage('dbConnect', **body, controlRecoverySource=check).get('storageError')
            next_lease = storage('dbConnect', **body, controlRecoverySource=resumed['sourceCheckId'])
            assert isinstance(next_lease.get('value'), str), next_lease
            print('PASS recovery source registration: detached source blocks takeover until actual scope drain')
        finally:
            code, log = host.finish()
            assert code == 0, log


if __name__ == '__main__':
    run()
