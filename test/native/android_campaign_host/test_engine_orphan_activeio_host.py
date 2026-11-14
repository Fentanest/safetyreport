"""ENGINE-ORPHAN ActiveIo vertical path over the REAL Android control channel AND the REAL app_file_storage
plugin on the same engine messenger (Robolectric host).

A gets the original bootstrap, admits its body record through storage dbConnect(controlBootstrap) BEFORE any
I/O, then the engine is destroyed (production control detach + storage detach). B in the same host process /
processEpoch / ledgerEpoch stays Busy while the record is held, even after clock+1h and even when a reclaim
presents only open-reservation evidence. Only helper body-scope evidence (closedScopes) through the
native-issued reclaim claim releases it, after which B is Granted. Helper evidence itself is produced by the
real sqflite helper in the Dart test test/storage/helper_body_scope_test.dart; here the reclaimer relays it
exactly as OrphanDbRecovery does. No expected value enters the host.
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
RID = 7

with tempfile.TemporaryDirectory(prefix='engine-orphan-activeio-') as directory, tempfile.TemporaryFile(mode='w+') as errors:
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

    def begin_bootstrap():
        status = rpc('status', dict(protocol=2))
        assert 'rootId' in status and 'accepted' not in status, status
        args = {k: status[k] for k in ['ledgerEpoch', 'processEpoch', 'rootId', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', lane='work', intentOrdinal=status['nextIntentOrdinal']['work'],
                    intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()))
        issued = rpc('issueIntentTicket', args)
        staged = rpc('stageRequest', dict(ticket=issued['ticket'], expectedNext=status['lanes']['work']['nextSeq'],
                                          command=dict(businessMethod='beginBootstrap', payload={})))
        reply = rpc('executeRequest', dict(handle=staged['handle']))
        assert reply.get('accepted') is True, reply
        rpc('consumeRequest', dict(handle=staged['handle'], consumption='metadata_registered'))
        rpc('ackRequest', dict(handle=staged['handle']))
        return reply['reply']['result']

    try:
        community = send(dict(op='db_path', name='community.db'))['path']
        a = send(dict(op='snapshot'))
        a_engine = a['currentSession']['engineId']
        granted = begin_bootstrap()
        assert granted['code'] == 'Granted', granted
        capability = granted['capability']
        assert send(dict(op='storage_attach'))['attached']
        record = storage('dbConnect', path=community, role='activity', hostId=HOST_ID, scopeReservation=RID, controlBootstrap=capability)
        assert 'value' in record and isinstance(record['value'], str), record  # A's body record admitted before I/O

        # Engine destroyed: production control detach + storage detach (no release).
        detached = send(dict(op='detach'))
        assert detached['sessionDetached'] and detached['ledger']['bootstrapEngineId'] == a_engine, detached['ledger']
        assert send(dict(op='storage_detach'))['detached']

        created = send(dict(op='new_session', kind='engine'))
        b_engine = created['currentSession']['engineId']
        assert send(dict(op='storage_attach'))['attached']
        # B1: B presenting A's copied capability first is refused and changes nothing.
        foreign = storage('dbConnect', path=community, role='activity', hostId=HOST_ID, scopeReservation=99, controlBootstrap=capability)
        assert foreign.get('storageError'), foreign
        busy1 = begin_bootstrap()['code']
        send(dict(op='clock', by=3600 * 1000))
        busy2 = begin_bootstrap()['code']

        # B reclaims A's community record through the native-issued claim.
        claim = storage('dbReclaimClaim', path=community)
        claim_id = claim['claimId']
        owners = storage('dbDetachedOwners', path=community)['value']
        a_rows = [o for o in owners if o['scopes']]
        assert len(a_rows) == 1 and a_rows[0]['scopes'] == [dict(host=HOST_ID, id=RID)] and a_rows[0]['reservations'] == [], owners
        a_owner = a_rows[0]['owner']
        # Open-reservation evidence (cancelled/reused) is NOT body drain: releases nothing.
        by_reservation = storage('dbReclaimFinish', claimId=claim_id, owner=a_owner, path=community, hostId=HOST_ID, closedIds=[], closedReservations=[RID])['value']
        busy3 = begin_bootstrap()['code']
        # Helper body-scope quiescence/exit evidence releases exactly that record.
        by_scope = storage('dbReclaimFinish', claimId=claim_id, owner=a_owner, path=community, hostId=HOST_ID, closedIds=[], closedScopes=[RID])['value']
        storage('dbReclaimDone', claimId=claim_id, released=by_scope)
        after = begin_bootstrap()
        # A late/stale drain of A's capability (e.g. A's serial task arriving after B's grant) leaves B's row.
        send(dict(op='stale_drain', engineId=a_engine, capability=capability))
        final = send(dict(op='snapshot'))
        observed = dict(busyBeforeEvidence=busy1, busyAfterOneHour=busy2, releasedByReservation=by_reservation, busyAfterReservationEvidence=busy3,
                        releasedByScope=by_scope, bAfterScopeEvidence=after['code'], bootstrapOwnerIsB=final['ledger']['bootstrapEngineId'] == b_engine,
                        sameProcessEpoch=final['ledger']['processEpoch'] == detached['ledger']['processEpoch'],
                        sameLedgerEpoch=final['ledger']['ledgerEpoch'] == detached['ledger']['ledgerEpoch'],
                        hostPidSame=final['hostPid'] == a['hostPid'])
        print('OBSERVED ' + json.dumps(observed, sort_keys=True), flush=True)
        assert busy1 == busy2 == busy3 == 'Busy', observed
        assert by_reservation == 0 and by_scope == 1, observed
        assert after['code'] == 'Granted' and observed['bootstrapOwnerIsB'] and observed['hostPidSame'], observed
        assert observed['sameProcessEpoch'] and observed['sameLedgerEpoch'], observed
        print('PASS android ActiveIo: record held through detach/1h/reservation evidence; scope evidence released it; B Granted same process', flush=True)
    finally:
        process.stdin.close()
        code = process.wait(timeout=60)
        if code:
            errors.seek(0); print(errors.read()[-6000:])
