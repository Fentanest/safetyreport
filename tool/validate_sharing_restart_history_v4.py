"""Validate the separate F7 V4 contract and its scenario inventory."""
import hashlib
import json
from pathlib import Path


def main():
    contracts = Path(__file__).resolve().parents[1] / 'contracts/campaign-control-v2'
    fixture = json.loads((contracts / 'sharing-restart-history-golden.json').read_text())
    name = 'SHARING-RESTART-HISTORY-V4.md'
    assert fixture['document'] == name
    assert hashlib.sha256((contracts / name).read_bytes()).hexdigest() == fixture['documentSha256']
    for index in ['README.md', 'EXECUTORS.md']:
        assert f']({name})' in (contracts / index).read_text()
    assert fixture['id'] == 'F7-D251-V4'
    assert fixture['platforms'] == {'android': 'runtime', 'ios': 'DEFERRED_IOS'}
    cases = {case['source']: case for case in fixture['cases']}
    assert len(cases) == len(fixture['cases']) == 6
    for source in ['lost_family_with_product_counter', 'none_planned_with_matching_pin']:
        case = cases[source]
        assert (case['ordinaryOffer'], case['setupOffer'], case['requestsBeforeConfirmation'],
                case['movesBeforeColdStart'], case['genesis']) == (0, 1, 0, 0, 1)
    for source in ['changed_source_before_begin', 'outstanding_upload_before_begin', 'unreadable_obligation']:
        assert cases[source]['moves'] == 0
    assert cases['complete_then_response_lost']['secondManifest'] == 0
    assert cases['complete_then_response_lost']['secondGenesis'] == 0
    print('PASS D251 V4 sharing restart appendix and scenario inventory')


if __name__ == '__main__':
    main()
