#!/usr/bin/env python3
"""Independently assert R8 sequences from the saved real-channel run, read-only."""
import argparse
import json
import pathlib
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('--evidence', required=True, type=pathlib.Path)
root = parser.parse_args().evidence
state = json.loads((root / 'state.json').read_text())
rows = [json.loads(line) for line in (root / 'trace.jsonl').read_text().splitlines() if line]
uuid = state['ticket']['requestUuid']
cold = [r for r in rows if r.get('input', {}).get('run_id') == uuid]
ready = [r for r in cold if r.get('event') == 'wake-ready']
bootstrap = [r for r in ready if r['input'].get('campaignBootstrap') is True]
business = [r for r in ready if r['input'].get('campaignControl', {}).get('handle')]
outcomes = [r['outcome'] for r in cold if r.get('event') == 'wake-dispatched']
assert len(bootstrap) >= 2 and business, 'failed + verified bootstrap, then business required'
assert 'bootstrap_failed' in outcomes and 'executed' in outcomes, outcomes
assert not [r for r in cold if r.get('event') == 'wake-error'], 'unexpected worker error'
assert all(r['pid'] != state['beforePid'] for r in ready), 'must be a real new process'
engines = [r['control']['engineId'] for r in ready]
assert len(set(engines)) == len(engines), 'each retry uses a distinct engine'
assert len({r['control']['processEpoch'] for r in ready}) == 1, 'one new process incarnation'
pending = [r for r in cold if r.get('event') == 'r8-finish-pending']
assert len(pending) == len(ready), 'every dispatch retains failed-transport completion'
assert all(r['attempts'] == 1 for r in pending)
malformed = [r for r in rows if r.get('event') == 'r8-wire-malformed']
assert len(malformed) == 1 and malformed[0]['bodyCount'] == 0
assert malformed[0]['result'] == 'ProtocolUnknown'
db = sqlite3.connect(f'file:{root / "androidx.work.workdb"}?mode=ro', uri=True)
work = db.execute('select state,run_attempt_count from WorkSpec where id=?', [uuid]).fetchone()
assert work and work[0] == 2 and work[1] >= 3, work
warm = [r for r in rows if r.get('event') == 'wake-ready' and r['pid'] == state['beforePid']]
assert warm, 'warm distinct-engine wake required'
for r in warm:
    observed = db.execute('select state from WorkSpec where id=?', [r['input']['run_id']]).fetchone()
    assert observed and observed[0] == 2, observed
db.close()
result = {'coldBootstrapCount':len(bootstrap),'coldBusinessCount':len(business),
          'distinctEngines':engines,'finishTransportPendingCount':len(pending),
          'coldOutcomes':outcomes,'workState':work[0],'workAttemptCount':work[1],
          'malformedBodyCount':malformed[0]['bodyCount'],'passed':True}
(root / 'r8-observation.json').write_text(json.dumps(result, indent=2))
print(json.dumps(result))
