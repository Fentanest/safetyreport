"""D221 K1a: control-only damage → archive → gated candidate → no-clobber publication, killed at
every K1a durable step in an actual host OS process and re-entered by a NEW process.

Only product entry points are driven (channel `status`, `recoverControl observe`); the host gets a
step NAME to halt at (SR_RECOVERY_CUT), never a value or a verdict. Expected facts are read back
from the actual files the product left behind. This is native physical evidence only: no source
verification or approval happens here (that is K1b/D1, and case 46 counts it).
"""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import uuid

from child_jvm_tmp import child_jvm_tmp, java_tmpdir_arg

ROOT = Path(__file__).resolve().parents[3]
HOST = ROOT / '.agent-runs/control-recovery-host/campaign-recovery-host'
FAMILY = ['', '-wal', '-shm', '-journal']
PUBLISH = ['campaign_control_v1.db.publish-stage', 'campaign_control_v1.db.publish-journal',
           'campaign_control_v1.db.publish-journal.tmp', 'campaign_control_v1.db.publish-lock']
# seam -> journal phase the killed process must have left (None: no plan yet)
K1A_SEAMS = {
    'probe_after_read': None,
    'probe_after_copy': None,
    'probe_after_close': None,
    'archive_manifest_committed': 'planned',
    'archive_family_renamed': 'planned',
    'candidate_before_create': 'archived',
    'candidate_opened': 'archived',
    'candidate_after_close': 'archived',
    'file_fsync': 'archived',
    'directory_after_fsync@3': 'archived',
    'candidate_stage_durable': 'archived',
    'candidate_publication_pinned': 'candidate',
    'publish_rename': 'candidate',
    'publish_target_sync': 'candidate',
    'publish_commit_target_durable': 'candidate',
    'publish_commit_published': 'candidate',
    'candidate_published': 'candidate',
}


class Host:
    def __init__(self, directory, cut=None, out=None, *, rename_denied=False):
        env = dict(os.environ)
        env.pop('SR_RECOVERY_CUT', None)
        if rename_denied:
            env['SR_RECOVERY_RENAME_DENIED'] = '1'
        if cut:
            env.update(SR_RECOVERY_CUT=cut, SR_RECOVERY_CUT_OUT=str(out))
        self.jvm_tmp = child_jvm_tmp()
        jvm_arg = java_tmpdir_arg(self.jvm_tmp.__enter__())
        env['JAVA_TOOL_OPTIONS'] = f'{env.get("JAVA_TOOL_OPTIONS", "")} "{jvm_arg}"'.strip()
        self.errors = tempfile.TemporaryFile(mode='w+')
        try:
            self.p = subprocess.Popen([str(HOST), directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=self.errors, text=True, env=env)
        except BaseException:
            self.errors.close()
            self.jvm_tmp.__exit__(None, None, None)
            raise

    def send(self, value):
        assert 'expect' not in value
        self.p.stdin.write(json.dumps(value) + '\n')
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            return None  # None: the process ended (halted at the cut)
        reply = json.loads(line)
        # The host marks a reply it made up after its own wait budget (not the product's answer).
        # pread: the host shares this file's offset; never move it under the host's writes.
        fd = self.errors.fileno()
        timeouts = os.pread(fd, os.fstat(fd).st_size, 0).count(b'HOST_REPLY_TIMEOUT')
        if timeouts > getattr(self, '_timeouts', 0):
            self._timeouts = timeouts
            reply = dict(reply, _hostReplyTimeout=True)
        return reply

    def native(self, method, **payload):
        reply = self.send(dict(op='native_request', args=dict(businessMethod=method, payload=payload)))
        assert reply and reply.get('disposition') == 'AcceptedMine', reply
        return reply['reply']['result']

    def finish(self):
        try:
            self.p.stdin.close()
        except BrokenPipeError:
            pass
        try:
            code = self.p.wait(timeout=120)
            self.errors.seek(0)
            return code, self.errors.read()[-6000:]
        finally:
            if self.p.poll() is None:
                self.p.kill()
                self.p.wait()
            self.errors.close()
            self.jvm_tmp.__exit__(None, None, None)


def status(h):
    return h.send(dict(method='status', args=dict(protocol=2)))


def observe(h):
    return h.send(dict(method='recoverControl', args=dict(protocol=2, action='observe')))


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def bound_ledger(d):
    """Actual product ledger with an original bound DB, then actual process exit."""
    a = Host(d)
    assert status(a)['code'] != 'Fault'
    boot = a.native('beginBootstrap')
    a.native('bootstrapDbVerified', capability=boot['capability'], dbUuid=str(uuid.uuid4()))
    code, log = a.finish()
    assert code == 0, log
    db = Path(d) / 'campaign_control_v1.db'
    c = sqlite3.connect(db, isolation_level=None)  # fold a committed WAL into main before damaging bytes
    c.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    c.close()
    assert sqlite3.connect(db).execute("SELECT count(*) FROM control").fetchone()[0] == 1


def damage(d, kind):
    db = Path(d) / 'campaign_control_v1.db'
    if kind == 'json':
        c = sqlite3.connect(db, isolation_level=None)
        c.execute("INSERT INTO barrier(id,body) VALUES(?,?)", (str(uuid.uuid4()), '{broken'))
        c.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        c.close()
    elif kind == 'page':
        c = sqlite3.connect(db)
        size = c.execute('PRAGMA page_size').fetchone()[0]
        root = c.execute("SELECT rootpage FROM sqlite_master WHERE name='barrier'").fetchone()[0]
        control = c.execute("SELECT rootpage FROM sqlite_master WHERE name='control'").fetchone()[0]
        c.close()
        assert root != control and root > 1
        raw = bytearray(db.read_bytes())
        raw[(root - 1) * size:root * size] = b'\xa5' * size
        db.write_bytes(bytes(raw))
    else:
        raise AssertionError(kind)


def family(d):
    """Byte-pinned original parts. -shm is SQLite's volatile WAL index (rewritten by any reader before
    a plan exists); the plan's own inventory pins it from the moment the plan is recorded."""
    return {s: sha(Path(d) / f'campaign_control_v1.db{s}') for s in FAMILY if s != '-shm' and (Path(d) / f'campaign_control_v1.db{s}').exists()}


def journal(d):
    path = Path(d) / 'campaign_control_recovery_v1.json'
    return json.loads(path.read_text()) if path.exists() else None


def candidate_stamp(d):
    with sqlite3.connect(f"file:{Path(d) / 'campaign_control_v1.db'}?mode=ro", uri=True) as c:
        return json.loads(c.execute("SELECT body FROM control WHERE id='1'").fetchone()[0])


def check_recovered_awaiting_source(d, original, killed_plan, label):
    """A NEW process: ordinary use stays refused, observe re-enters the SAME operation."""
    c = Host(d)
    try:
        refused = status(c)
        assert refused.get('code') == 'BootstrapRequired', (label, refused)
        seen = observe(c)
        assert (seen.get('state'), seen.get('phase'), seen.get('origin')) == ('recovering', 'awaiting_source', 'verified_control_only'), (label, seen)
        plan = journal(d)
        assert plan['format'] == 2 and plan['phase'] == 'awaiting_source', (label, plan)
        if killed_plan is not None:
            for key in ['recoveryId', 'candidateEpoch', 'archiveOperation', 'inventory', 'continuity']:
                assert plan[key] == killed_plan[key], (label, key)
            if killed_plan.get('publication'):
                assert plan['publication'] == killed_plan['publication'], (label, 'pinned publication changed')
        assert seen['recoveryId'] == plan['recoveryId'] and seen['candidateEpoch'] == plan['candidateEpoch']
        # Pinned publication authorization is the ORIGINAL check, not this process's new one.
        if killed_plan is None or not killed_plan.get('publication'):
            pass
        else:
            assert seen['sourceCheckId'] != plan['publication']['sourceCheckId'], label
        op = plan['archiveOperation']
        for s, digest in original.items():
            assert sha(Path(d) / f'campaign_control_v1.db{s}.corrupt.{op}') == digest, (label, 'archive bytes', s)
        for part in plan['inventory']:
            archived = Path(d) / f"campaign_control_v1.db{part['suffix']}.corrupt.{op}"
            assert (sha(archived) if part['present'] else None) == part['sha256'] and archived.exists() == part['present'], (label, 'planned part', part['suffix'])
            assert not (Path(d) / f"campaign_control_v1.db{part['suffix']}").exists() or part['suffix'] == '', (label, 'original sidecar left', part['suffix'])
        stamp = candidate_stamp(d)
        assert stamp['recoveryCandidate']['recoveryId'] == plan['recoveryId'] and stamp['ledgerEpoch'] == plan['candidateEpoch']
        assert stamp['recoveryGatePhase'] == 'awaiting_source' and stamp['boundDbUuid'] == plan['continuity']['bound']
        assert sha(Path(d) / 'campaign_control_v1.db') == plan['publication']['stageSha256'], label
        assert not (Path(d) / 'campaign_control_v1.db.publish-stage').exists(), label
        assert not [p.name for p in Path(d).iterdir() if p.name.startswith('campaign_control_probe-')], (label, 'dead probe copies left')
        published = json.loads((Path(d) / 'campaign_control_v1.db.publish-journal').read_text())
        assert published['strategy'] == 'owner_locked_rename'
        inode = (Path(d) / 'campaign_control_v1.db').stat()
        assert (published['dev'], published['ino'], inode.st_nlink) == (inode.st_dev, inode.st_ino, 1)
        assert published['phase'] == 'PUBLISHED' and published['op'] == op and published['epoch'] == plan['publication']['entryEpoch']
        assert published['programRef'] == dict(recoveryId=plan['recoveryId'], sourceCheckId=plan['publication']['sourceCheckId'],
                                               candidateEpoch=plan['candidateEpoch']), label
        again = status(c)
        assert again.get('code') == 'BootstrapRequired', (label, 'normal grant before approval', again)
        return plan
    finally:
        code, log = c.finish()
        assert code == 0, log


def run_cut(seam, expected_phase, kind='json'):
    with tempfile.TemporaryDirectory(prefix='k1a-cut-') as d, tempfile.TemporaryDirectory() as o:
        bound_ledger(d)
        damage(d, kind)
        original = family(d)
        out = Path(o) / 'cut.json'
        b = Host(d, seam, out)
        reply = status(b)
        if reply is not None:
            assert reply.get('code') == 'BootstrapRequired', (seam, reply)
            reply = observe(b)
        code, log = b.finish()
        assert reply is None and out.is_file(), (seam, 'cut not reached', reply, log[-2000:])
        cut = json.loads(out.read_text())
        assert cut['cutReached'] == seam.split('@')[0] and cut['pid'] == b.p.pid, cut
        killed_plan = journal(d)
        assert (killed_plan or {}).get('phase') == expected_phase, (seam, killed_plan and killed_plan['phase'])
        if expected_phase is None:
            assert family(d) == original, (seam, 'original changed before any plan')
        if seam.startswith('publish_'):
            published = json.loads((Path(d) / 'campaign_control_v1.db.publish-journal').read_text())
            target = Path(d) / 'campaign_control_v1.db'
            phase = {'publish_commit_target_durable': 'TARGET_DURABLE',
                     'publish_commit_published': 'PUBLISHED'}.get(seam, 'PLANNED')
            assert published['phase'] == phase and published['strategy'] == 'owner_locked_rename'
            assert (target.stat().st_dev, target.stat().st_ino) == (published['dev'], published['ino'])
            assert not (Path(d) / 'campaign_control_v1.db.publish-stage').exists()
            assert sha(target) == published['hash']
        plan = check_recovered_awaiting_source(d, original, killed_plan, seam)
        result = dict(cut=seam, damage=kind, killedPid=b.p.pid, phaseAtKill=expected_phase, sameOperation=killed_plan is None or plan['recoveryId'] == killed_plan['recoveryId'],
                      archiveBytesUnchanged=True, normalGrantBeforeApproval=0, result='PASS')
        print(json.dumps(result), flush=True)
        return result


def run_status_first(kind):
    """The app order (status first) routes BOTH damage kinds into recovery; nothing is opened or cleared."""
    with tempfile.TemporaryDirectory(prefix='k1a-route-') as d:
        bound_ledger(d)
        damage(d, kind)
        original = family(d)
        h = Host(d)
        try:
            for _ in range(2):
                refused = status(h)
                assert refused.get('code') == 'BootstrapRequired', (kind, refused)
            assert family(d) == original and journal(d) is None, kind
        finally:
            code, log = h.finish()
            assert code == 0, log
        plan = check_recovered_awaiting_source(d, original, None, f'status-first-{kind}')
        print(json.dumps(dict(case='status_first_routes_to_recovery', damage=kind, plan=plan['phase'], result='PASS')), flush=True)


def run_target_appears():
    """no_clobber_target_appears: a file appears at the canonical name after the pinned authorization;
    publication refuses, the foreign bytes and the archive stay, nothing is opened."""
    with tempfile.TemporaryDirectory(prefix='k1a-clobber-') as d, tempfile.TemporaryDirectory() as o:
        bound_ledger(d)
        damage(d, 'json')
        original = family(d)
        out = Path(o) / 'cut.json'
        b = Host(d, 'candidate_publication_pinned', out)
        status(b)
        observe(b)
        b.finish()
        assert out.is_file()
        foreign = Path(d) / 'campaign_control_v1.db'
        foreign.write_bytes(b'foreign bytes that must never be replaced')
        plan = journal(d)
        c = Host(d)
        try:
            # The retained plan routes before the foreign bytes are read: ordinary use stays refused.
            assert status(c).get('code') == 'BootstrapRequired'
            seen = observe(c)
            assert (seen['state'], seen['reason']) == ('fault', 'canonical_invalid'), seen
        finally:
            code, log = c.finish()
            assert code == 0, log
        assert foreign.read_bytes() == b'foreign bytes that must never be replaced'
        for s, digest in original.items():
            assert sha(Path(d) / f"campaign_control_v1.db{s}.corrupt.{plan['archiveOperation']}") == digest
        assert journal(d)['phase'] == 'candidate'
        print(json.dumps(dict(case='no_clobber_target_appears', result='PASS')), flush=True)


def run_rename_denied():
    with tempfile.TemporaryDirectory(prefix='k1a-rename-denied-') as d:
        bound_ledger(d)
        damage(d, 'json')
        original = family(d)
        h = Host(d, rename_denied=True)
        try:
            seen = observe(h)
            assert (seen['state'], seen['reason']) == ('fault', 'storage_io'), seen
        finally:
            code, log = h.finish()
            assert code == 0, log
        assert not (Path(d) / 'campaign_control_v1.db').exists()
        plan = journal(d)
        assert plan['phase'] == 'candidate', plan
        check_recovered_awaiting_source(d, original, plan, 'rename_denied')
        print(json.dumps(dict(case='rename_denied_storage_io_then_resume', result='PASS')), flush=True)


if __name__ == '__main__':
    import sys
    only = sys.argv[1:]  # debugging subset; the full run (no argument) is the evidence
    if only:
        for seam in only:
            run_target_appears() if seam == 'target_appears' else run_cut(seam, K1A_SEAMS[seam])
        raise SystemExit(0)
    records = []
    for kind in ['json', 'page']:
        run_status_first(kind)
    for seam, phase in K1A_SEAMS.items():
        records.append(run_cut(seam, phase))
    records.append(run_cut('candidate_published', 'candidate', kind='page'))
    run_target_appears()
    run_rename_denied()
    assert all(r['result'] == 'PASS' for r in records) and len(records) == len(K1A_SEAMS) + 1
    print(f'PASS {len(records)} actual K1a process cuts')
