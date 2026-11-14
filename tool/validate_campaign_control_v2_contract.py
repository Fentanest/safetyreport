"""Validate shared assets/codec only; does not execute the native v2 ledger."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import jsonschema

root = Path(__file__).resolve().parents[1]
folder = root / 'contracts/campaign-control-v2'
schema = json.loads((folder / 'schema.json').read_text())
vectors = json.loads((folder / 'golden-transitions.json').read_text())
jsonschema.Draft202012Validator.check_schema(schema)
validator = jsonschema.Draft202012Validator(schema)
for value in vectors['wireExamples']:
    validator.validate(value)
for case in vectors['scenarios']:
    for step in case['steps']:
        if step['action'] == 'rpc':
            validator.validate(step['args']['rpc'])
    for platform in ['android', 'ios']:
        policy = case['platforms'][platform]
        assert policy.get('steps', case['steps']), (case['name'], platform)
        for step in policy.get('steps', []):
            if step['action'] == 'rpc': validator.validate(step['args']['rpc'])
key = bytes.fromhex(vectors['syntheticHmacKeyHex'])
for case in vectors['codec']:
    value = case.get('core', case.get('value'))
    raw = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode()
    assert raw.decode() == case['canonical'], case['name']
    if 'hmacSha256' in case:
        mac = hmac.new(key, raw, hashlib.sha256).hexdigest()
        assert mac == case['hmacSha256']
        assert case['ticket'] == 'ct2.' + base64.urlsafe_b64encode(raw).decode().rstrip('=') + '.' + mac
    if 'sha256' in case:
        assert hashlib.sha256(raw).hexdigest() == case['sha256']
assert len(schema['x-businessMethods']) == 32
assert len({x['name'] for x in vectors['scenarios']}) == len(vectors['scenarios'])
assert {'work', 'settle'} == {x['core']['lane'] for x in vectors['codec'] if 'core' in x}
assert vectors['codec'][0]['ticket'] != vectors['codec'][1]['ticket']
print(f"PASS schema/codec/assets: {len(vectors['scenarios'])} normative scenarios; native runtime NOT_RUN")

for case in vectors.get('proofCodec', []):
    raw = json.dumps(case['claims'], sort_keys=True, separators=(',', ':')).encode()
    assert raw.decode() == case['canonical']
    mac = hmac.new(key, raw, hashlib.sha256).hexdigest()
    assert mac == case['mac']
    assert case['token'] == case['prefix'] + '.' + base64.urlsafe_b64encode(raw).decode().rstrip('=') + '.' + mac
