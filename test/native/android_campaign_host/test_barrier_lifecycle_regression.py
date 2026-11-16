"""Fail-first A/B/C from Astra's 54f9d5df probe, using production Kotlin + real JDBC SQLite.

DB UUIDs/ordinary owner IDs, native method order, TTL1000/30000, clock+2000/+40000,
null observation and stopped disposition match the recorded probe. Native-issued
root/session/resource/capability IDs remain runtime-issued: replaying old credentials
would test a different (Foreign/Stale) path. No expected values are sent to the host.
"""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[3]
EVIDENCE = Path(os.environ.get('OPTLINK_BARRIER_EVIDENCE_DIR', str(ROOT / '.agent-runs/barrier-fail-first')))


def redact(value):
    if isinstance(value, dict):
        return {key: ('<native-credential-redacted>' if key in {'producerCapability', 'intentTicket', 'capability'} else redact(item)) for key, item in value.items()}
    if isinstance(value, list):
        return [redact(item) for item in value]
    return value


class Host:
    def __init__(self, name):
        self.name = name
        self.directory = tempfile.TemporaryDirectory(prefix='barrier-regression-')
        self.path = Path(self.directory.name)
        self.trace = []
        self.process = subprocess.Popen([str(ROOT / '.agent-runs/control-v2-host/campaign-v2-host'), str(self.path)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def send(self, command):
        self.process.stdin.write(json.dumps(command) + '\n')
        self.process.stdin.flush()
        line = self.process.stdout.readline()
        if not line:
            raise AssertionError('native host exited before reply')
        reply = json.loads(line)
        self.trace.append(redact(dict(input=command, output=reply)))
        return reply

    def native(self, method, payload=None):
        reply = self.send(dict(op='native_request', args=dict(businessMethod=method, payload=payload or {})))
        return reply.get('reply', {}).get('result', reply)

    def status(self):
        return self.send(dict(method='status', args=dict(protocol=2)))

    def bootstrap(self, database):
        self.original_status = self.status()
        self.database = database
        bootstrap = self.native('beginBootstrap')
        assert bootstrap['code'] == 'Granted', bootstrap
        assert self.native('bootstrapDbVerified', dict(capability=bootstrap['capability'], dbUuid=database))['code'] == 'Ready'

    def rows(self, table):
        assert table in {'control', 'barrier', 'participant', 'permit'}
        with sqlite3.connect(self.path / 'android-control.db') as db:
            return [json.loads(row[0]) for row in db.execute('SELECT body FROM ' + table)]

    def finish_original_scope(self):
        status = self.original_status
        args = {key: status[key] for key in ['ledgerEpoch', 'processEpoch', 'rootId', 'generation', 'producerCapability']}
        args.update(protocol=2, producer='dartRoot', sessionId=status['completionSession']['sessionId'], completionId=str(uuid.uuid4()), ownerRevision=1)
        return self.send(dict(method='finishOwnedScope', args=args))

    def observe(self, **values):
        self.trace.append(dict(actual=redact(values)))

    def close(self):
        try:
            self.process.stdin.close()
            code = self.process.wait(timeout=20)
            if code != 0:
                raise AssertionError(f'native host exit {code}')
        finally:
            self.process.stdout.close()
            EVIDENCE.mkdir(parents=True, exist_ok=True)
            (EVIDENCE / (self.name + '.jsonl')).write_text('\n'.join(json.dumps(item, ensure_ascii=False) for item in self.trace) + '\n')
            self.directory.cleanup()


class BarrierLifecycleRegression(unittest.TestCase):
    def setUp(self):
        self.host = Host(self._testMethodName)

    def tearDown(self):
        self.host.close()

    def test_A_internal_stop_releases_without_a_replacement_owner_and_root_closes(self):
        h = self.host
        h.bootstrap('a8e1f120-a602-4141-ab9a-a4a660e1a94f')
        parent = h.native('enterOrCoalesceDriver', dict(dbUuid=h.database))['handle']
        self.assertTrue(h.native('enterUnit', dict(handle=parent))['grant'])
        h.native('dbResetObserved', dict(handle=parent, observedDbUuid=None))
        self.assertEqual('Ended', h.native('finishDriverWithoutPlan', dict(handle=parent, resourcesEnded=True, outcome='stopped'))['code'])
        h.send(dict(op='clock', by=40000))
        status = h.status()
        barriers = h.rows('barrier')
        closed = h.finish_original_scope()
        counts = h.send(dict(op='counts'))
        h.observe(resetState=status['resetState'], boundDbUuid=status['boundDbUuid'], barriers=barriers, finish=closed, counts=counts)
        self.assertEqual('InProgress', status['resetState'])
        self.assertEqual(h.database, status['boundDbUuid'])
        for table in ['participant', 'permit', 'request_head', 'operation_receipt']:
            self.assertEqual(0, counts[table], table)
        self.assertEqual('OwnedScopeClosed', closed.get('disposition'), f'A: actual finish={closed}; remaining barrier states={[row["state"] for row in barriers]}')
        self.assertEqual(0, counts['barrier'])
        self.assertEqual(0, counts['request_stream'])
        self.assertEqual(0, counts['request_producer'])

    def test_B_replaced_ordinary_stop_survives_until_original_owner_release_and_ack(self):
        h = self.host
        h.bootstrap('848c6b40-3f38-417d-88b4-3ae4b0f43c28')
        session_a = h.original_status['completionSession']['sessionId']
        owner_a = '3a87fe14-f6ef-4c73-a5d7-5e1273e2fcc7'
        owner_b = 'bfdb44cb-856e-4041-9a80-5825a9ba94f2'
        barrier_a = h.native('acquireStop', dict(ownerId=owner_a, ttlMs=1000))
        h.send(dict(op='clock', by=2000))
        h.send(dict(op='new_session', kind='engine'))
        h.status()
        barrier_b = h.native('acquireStop', dict(ownerId=owner_b, ttlMs=30000))
        self.assertEqual('Held', barrier_b['code'])
        before_release = h.rows('barrier')
        retained = [row for row in before_release if row['id'] == barrier_a['barrierId']]
        h.send(dict(op='use_session', sessionId=session_a))
        released = h.native('releaseStop', dict(barrierId=barrier_a['barrierId'], ownerId=owner_a, generation=barrier_a['generation']))
        after_release = h.rows('barrier')
        h.observe(oldBarrierRetained=bool(retained), beforeRelease=before_release, lateRelease=released, afterRelease=after_release)
        self.assertTrue(retained, f'B: A was collected before its release; actual late release={released}')
        self.assertEqual('Released', released['code'])
        self.assertFalse(any(row['id'] == barrier_a['barrierId'] for row in after_release))
        self.assertTrue(any(row['id'] == barrier_b['barrierId'] and row['state'] == 'Held' for row in after_release))

    def test_C_fenced_original_handle_db_loss_still_fences_new_general_work(self):
        h = self.host
        h.bootstrap('dae316bf-0667-44aa-bd98-21d80503c93a')
        session_a = h.original_status['completionSession']['sessionId']
        parent = h.native('enterOrCoalesceDriver', dict(dbUuid=h.database))['handle']
        self.assertTrue(h.native('enterUnit', dict(handle=parent))['grant'])
        h.send(dict(op='new_session', kind='engine'))
        session_b = h.status()['completionSession']['sessionId']
        owner_b = 'e8a746e8-49c8-4ba1-8000-836d0136c7d9'
        barrier_b = h.native('acquireStop', dict(ownerId=owner_b, ttlMs=30000))
        h.send(dict(op='use_session', sessionId=session_a))
        before_observation = next(row for row in h.rows('participant') if row['id'] == parent)
        self.assertEqual('Fenced', before_observation['state'])
        observed = h.native('dbResetObserved', dict(handle=parent, observedDbUuid=None))
        control = h.rows('control')[0]
        h.send(dict(op='use_session', sessionId=session_b))
        self.assertEqual('Released', h.native('releaseStop', dict(barrierId=barrier_b['barrierId'], ownerId=owner_b, generation=barrier_b['generation']))['code'])
        new_parent = h.native('enterOrCoalesceDriver', dict(dbUuid=h.database))
        entered = h.native('enterUnit', dict(handle=new_parent['handle'])) if new_parent.get('code') == 'Reserved' else new_parent
        h.observe(observation=observed, resetState=control['resetState'], boundDbUuid=control['boundDbUuid'], newAdmission=new_parent, newEntry=entered)
        self.assertEqual('InProgress', control['resetState'], f'C: actual new entry={entered}')
        self.assertEqual(h.database, control['boundDbUuid'])
        self.assertIsNot(entered.get('grant'), True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
