"""Real checked-store/process checks for the Swift v2 host (synthetic data only)."""
import json
from pathlib import Path
import subprocess
import sys
import uuid

exe, repo, evidence = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])

def start(folder, backend=False):
    folder.mkdir(parents=True, exist_ok=True)
    return subprocess.Popen([str(exe), '--backend', str(repo), str(folder)] if backend
                            else [str(exe), '--wire-host', str(folder)],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

def rpc(p, method, args):
    p.stdin.write(json.dumps({'method': method, 'args': args}) + '\n')
    p.stdin.flush()
    line = p.stdout.readline()
    assert line, 'native host exited unexpectedly'
    return json.loads(line)

def action(p, name, args):
    p.stdin.write(json.dumps({'action': name, 'args': args}) + '\n')
    p.stdin.flush()
    line = p.stdout.readline()
    assert line, 'native backend exited unexpectedly'
    reply = json.loads(line)
    assert 'harnessFailure' not in reply, reply
    return reply

def stop(p):
    p.stdin.close()
    p.wait(timeout=10)
    assert p.returncode == 0, p.returncode

# Plugin routing before storage: even a valid-shaped foreign completion does not get.
folder = evidence / 'lazy-invalid-host'
p = start(folder)
for method in ['requestEvaluation', 'beginBootstrap', 'repairPendingDeliveries']:
    r = rpc(p, method, {'protocol': 1})
    assert r == {'code': 'Unsupported', 'accepted': False, 'retryable': False}, r
r = rpc(p, 'finishOwnedScope', {'protocol': 2, 'resourcesEnded': True})
assert r['code'] == 'Invalid' and r['accepted'] is None, r
r = rpc(p, 'finishOwnedScope', True)
assert r['code'] == 'Invalid' and r['accepted'] is None, r
assert not (folder / 'campaign_control_v1.json').exists()
stop(p)
assert not list(folder.iterdir()), 'invalid control initialized files'
print('PASS G0/removed/boolean finish before store creation')

# Same real directory/owner guard, no replacement locks.
folder = evidence / 'owner-exclusion-host'
a = start(folder)
s = rpc(a, 'status', {'protocol': 2})
assert s['completionSession']['engineId'] == s['engineId']
b = start(folder)
r = rpc(b, 'status', {'protocol': 2})
assert r == {'code': 'Unavailable', 'accepted': False, 'retryable': True}, r
stop(b)
assert rpc(a, 'status', {'protocol': 2})['processEpoch'] == s['processEpoch']
stop(a)
print('PASS independent process owner excluded; original ownership remains valid')

# Preserve corrupt authoritative bytes across two actual new processes.
folder = evidence / 'corrupt-host'
folder.mkdir()
corrupt = b'{not-json-pending-duties'
path = folder / 'campaign_control_v1.json'
path.write_bytes(corrupt)
for _ in range(2):
    p = start(folder)
    r = rpc(p, 'status', {'protocol': 2})
    assert r['code'] == 'Fault' and r['accepted'] is None, r
    stop(p)
    assert path.read_bytes() == corrupt
print('PASS corrupt snapshot unchanged and Fault on two process launches')

# The actual execute transaction commits; injected error is AFTER durable save.
# The lost outcome is null, fenced in this process, and old wire cannot execute
# after real process death/recovery. Assets never receive updated expected values.
v = json.loads((repo / 'contracts/campaign-control-v2/golden-transitions.json').read_text())
folder = evidence / 'ambiguous-host'
p = start(folder, backend=True)
seed = dict(v['defaultSeed'], activeDriverOwnedByOtherRoot=True)
action(p, 'seed', seed)
wire = v['wireExamples'][0]
staged = action(p, 'rpc', {'rpc': wire})
h = staged['handle']
action(p, 'inject_ambiguous_commit', {})
r = action(p, 'rpc', {'rpc': {'method': 'executeRequest', 'args': {'handle': h}}})
assert r['error'] == 'Fault' and r['accepted'] is None, r
persisted = json.loads((folder / 'campaign_control_v1.json').read_text())
assert persisted['request_lane'][h['rootId'] + ':work']['acceptedThrough'] == 1
assert persisted['request_receipt'][h['rootId'] + ':work']['reply']['result']['code'] == 'Coalesced'
r = action(p, 'rpc', {'rpc': {'method': 'status', 'args': {'protocol': 2}}})
assert r['error'] == 'Fault' and r['accepted'] is None
stop(p)
p = start(folder, backend=True)
r = action(p, 'rpc', {'rpc': {'method': 'executeRequest', 'args': {'handle': h}}})
assert r['error'] == 'Stale' and r['newAllocationCount'] == 0, r
stop(p)
print('PASS post-durable-commit Fault=null, same-process fence, actual restart old-epoch rejection')
