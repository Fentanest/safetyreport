"""Contract reference reducer, NOT a production reader/native verdict source.

Runtime source adapters must read actual artifacts; these functions only define
complete aggregation and detect omitted mandatory readers in asset fixtures.
"""
import hashlib
import json

# Frozen audited reader inventory: dropping a subsource from both map/fixtures
# must not hide the omission. Update only through a reviewed coverage revision.
APPROVED_SOURCE_IDS_SHA256 = 'de098fdc3b4294d4e93d03b3e413663ec49c3e841b03928e228abc79d7363d2d'

def check_catalog(catalog, read_keys):
    sources = catalog['sources']
    ids = [s['id'] for s in sources]
    assert len(ids) == len(set(ids)) == 68
    encoded = json.dumps(sorted(ids), separators=(',', ':')).encode()
    assert hashlib.sha256(encoded).hexdigest() == APPROVED_SOURCE_IDS_SHA256
    assert catalog['coverageRevision'] == catalog['wireReadSetVersion'] == 1
    assert {s['readKey'] for s in sources} == set(read_keys)
    for source in sources:
        assert source['locator'] and source['readerOwner'] and source['references']
        assert source['positive'] and source['neutral']
    return ids

def aggregate(catalog, observations, read_keys):
    """Observations are actual-reader outcomes, not fixture seed verdicts.

    Missing/extra readers, partial enumerations and unsupported outcomes cannot
    produce absent. Failure dominates positive, but every such status denies D228.
    """
    required = {s['id'] for s in catalog['sources']}
    if set(observations) != required:
        return {'version': 1, 'reads': {k: 'unreadable' for k in read_keys}}
    values = {k: [] for k in read_keys}
    for source in catalog['sources']:
        result = observations[source['id']]
        if result in ('unsupported', 'invalid'):
            result = 'malformed'
        elif result not in ('present', 'absent', 'unreadable', 'malformed'):
            result = 'unreadable'
        values[source['readKey']].append(result)
    priority = {'absent': 0, 'present': 1, 'unreadable': 2, 'malformed': 3}
    return {'version': 1, 'reads': {
        key: max(statuses, key=priority.__getitem__)
        for key, statuses in values.items()
    }}

def legacy_eligible(read_set):
    return all(v == 'absent' for v in read_set['reads'].values())
