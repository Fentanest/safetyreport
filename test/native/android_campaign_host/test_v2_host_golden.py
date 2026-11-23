"""Shared golden transport scenarios through JSON lines and the real native driver.
The native driver receives only seed/action/args, never expect. Remaining platform
and proof scenarios stay outside this explicitly scoped suite until implemented.
"""
import json
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[3]
vectors = json.loads((root / 'contracts/campaign-control-v2/golden-transitions.json').read_text())
names = {'normal_stage_execute_consume_ack', 'lost_reply_replay_no_grant', 'lost_ack_retry', 'rollback_no_cursor_advance',
    'gap_and_other_nonce', 'old_v1_rpc_rejected', 'gc_replay_retired_never_reexecutes', 'lane_bound_ticket_cannot_cross_consume',
    'native_producer_advances_before_first_dart_intent', 'other_producer_wins_between_snapshot_and_stage'}
with tempfile.TemporaryDirectory(prefix='v2-golden-host-') as directory:
    process = subprocess.Popen([str(root / '.agent-runs/control-v2-host/campaign-v2-host'), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def send(request):
        assert 'expect' not in request
        process.stdin.write(json.dumps(request) + '\n');process.stdin.flush()
        reply = process.stdout.readline()
        assert reply, 'native host exited'
        return json.loads(reply)
    cases = steps = 0
    try:
        for case in vectors['scenarios']:
            if case['name'] not in names:
                continue
            policy = case['platforms']['android']
            seed = {**vectors['defaultSeed'], **case.get('seed', {}), **policy.get('seed', {})}
            assert send(dict(op='golden_reset', seed=seed)) == dict(ok=True)
            for step in policy.get('steps', case['steps']):
                actual = send(dict(op='golden_action', action=step['action'], args=step['args']))
                for key, expected in step['expect'].items():
                    assert actual.get(key) == expected, (case['name'], key, expected, actual)
                steps += 1
            cases += 1
            print('PASS native host golden ' + case['name'])
        assert cases == 10
        bad = send(dict(op='golden_reset', seed=dict(vectors['defaultSeed'], schemaVersion=3)))
        assert bad == dict(code='Unsupported', accepted=False, retryable=False)
        print(f'PASS {cases} scoped transport scenarios / {steps} real native actions; no expected state enters host')
    finally:
        process.stdin.close()
        assert process.wait(timeout=10) == 0
