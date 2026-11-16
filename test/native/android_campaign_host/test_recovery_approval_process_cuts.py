"""D221 K1b: control-only source notices and the two durable approval commits, killed at every K1b step in an
actual host OS process and re-entered by a NEW process.

The actor plays the source side only as a schema-valid notice (program bootstrap_only for the original bound DB
read back from the plan the product wrote). That is native physical evidence, never source verification (case 46
counts Dart's real verification). Only product entry points are driven; the host gets a step NAME to halt at.
"""
import json
from pathlib import Path
import sqlite3
import tempfile
import uuid

from test_recovery_publish_process_cuts import Host, bound_ledger, damage, journal, status, observe

K1B_SEAMS = {
    'source_verified_applied': 'awaiting_pending',
    'approval_journal_approving': 'approving',
    'approval_candidate_committed': 'approving',
    'approval_journal_committed': 'approved',
}


def notice(h, latest, action, bound, revision=None):
    program = dict(kind='bootstrap_only', dbUuid=bound, pendingOperationId=None, targetDigest=None, authGeneration=None, targetDbUuid=None)
    return h.send(dict(method='recoverControl', args=dict(
        protocol=2, action=action, sessionId=latest['completionSession']['sessionId'], recoveryId=latest['recoveryId'],
        challenge=latest['challenge'], candidateEpoch=latest['candidateEpoch'], sourceCheckId=latest['sourceCheckId'],
        sourceRevision=revision or str(uuid.uuid4()), program=program, sourceEvidence=dict(kind='verified_control_only'))))


def candidate(d):
    with sqlite3.connect(f"file:{Path(d) / 'campaign_control_v1.db'}?mode=ro", uri=True) as c:
        return json.loads(c.execute("SELECT body FROM control WHERE id='1'").fetchone()[0])


def approve(h, bound):
    seen = observe(h)
    assert (seen['state'], seen['phase']) == ('recovering', 'awaiting_source'), seen
    refused = status(h)
    assert refused.get('code') == 'BootstrapRequired', ('normal before source', refused)
    verified = notice(h, seen, 'sourceVerified', bound)
    assert verified.get('phase') == 'awaiting_pending', verified
    gated = status(h)  # the binding session observes the gated candidate (not an ordinary grant)
    assert gated.get('boundDbUuid') == bound and gated.get('code') != 'Ready', gated
    return notice(h, verified, 'pendingResolved', bound)


def run_cut(seam, phase):
    with tempfile.TemporaryDirectory(prefix='k1b-cut-') as d, tempfile.TemporaryDirectory() as o:
        bound_ledger(d)
        damage(d, 'json')
        out = Path(o) / 'cut.json'
        b = Host(d, seam, out)
        assert status(b).get('code') == 'BootstrapRequired'
        bound = journal(d) and None
        seen = observe(b)
        bound = journal(d)['continuity']['bound']
        verified = notice(b, seen, 'sourceVerified', bound)
        if verified is not None:
            notice(b, verified, 'pendingResolved', bound)
        code, log = b.finish()
        assert out.is_file(), (seam, 'cut not reached', log[-2000:])
        killed = journal(d)
        assert killed['phase'] == phase, (seam, killed['phase'])
        stamp = candidate(d)
        if phase in ('awaiting_pending', 'approving') and stamp.get('recoveryGatePhase') == 'approved':
            assert stamp['recoveryApproval']['approvalNonce'] == killed['approvalNonce'], seam
        c = Host(d)
        try:
            if phase == 'approved':
                opened = status(c)
                assert opened.get('code') not in ('BootstrapRequired', 'Fault') and opened.get('boundDbUuid') == bound, (seam, opened)
            else:
                done = approve(c, bound)
                assert (done.get('state'), done.get('phase')) == ('recovered', 'approved'), (seam, done)
                opened = status(c)
                assert opened.get('boundDbUuid') == bound and opened.get('code') not in ('BootstrapRequired', 'Fault'), (seam, opened)
        finally:
            code, log = c.finish()
            assert code == 0, log
        final = journal(d)
        assert final['phase'] == 'approved' and final['recoveryId'] == killed['recoveryId'] and final['publication'] == killed['publication'], seam
        if killed.get('approvalNonce'):
            assert final['approvalNonce'] == killed['approvalNonce'], (seam, 'approval identity changed')
        stamp = candidate(d)
        assert stamp['recoveryGatePhase'] == 'approved' and stamp['recoveryApproval']['approvalNonce'] == final['approvalNonce'], seam
        result = dict(cut=seam, phaseAtKill=phase, sameOperation=True, approvals=1, result='PASS')
        print(json.dumps(result), flush=True)
        return result


def run_page_damage_end_to_end():
    with tempfile.TemporaryDirectory(prefix='k1b-page-') as d:
        bound_ledger(d)
        damage(d, 'page')
        h = Host(d)
        try:
            assert status(h).get('code') == 'BootstrapRequired'
            done = approve(h, None or _bound_after_observe(h, d))
            assert done.get('phase') == 'approved', done
        finally:
            code, log = h.finish()
            assert code == 0, log
        print(json.dumps(dict(case='page_damage_recovered_end_to_end', result='PASS')), flush=True)


def _bound_after_observe(h, d):
    observe(h)  # creates the plan (idempotent observe; approve() observes again)
    return journal(d)['continuity']['bound']


if __name__ == '__main__':
    import sys
    only = sys.argv[1:]
    records = [run_cut(seam, K1B_SEAMS[seam]) for seam in (only or K1B_SEAMS)]
    if not only:
        run_page_damage_end_to_end()
    print(f'PASS {len(records)} actual K1b process cuts')
