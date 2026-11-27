"""Step executor for shared native cases 48/55/57 (D221 K2). Actual recovery-host OS processes, actual SQLite and
files; the product is driven only through its channel entry points (status, recoverControl, request RPCs).

No expected value is accepted: every reply field is measured from the product's replies and the files it left.
The source notice the actor sends is a schema-valid input standing in for the Dart source (native physical evidence
only, EXECUTORS: native source-notice injection is never proof of original Dart/OWNER verification).
"""
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_recovery_publish_process_cuts import Host, bound_ledger, damage  # noqa: E402

FAMILY = ['', '-wal', '-shm', '-journal']
# Contract case 48 cut -> product step it halts at (D221 plan v2 §7.2 with the K1a corrections).
CUT_SEAMS = {
    'actual_close': 'candidate_after_close',
    'quarantine_manifest': 'archive_manifest_committed',
    'family_rename': 'archive_family_renamed',
    'file_fsync': 'file_fsync',
    'directory_fsync': 'directory_after_fsync@3',
    'candidate_publish': 'publish_rename',
    'candidate_approval_commit': 'approval_candidate_committed',
    'journal_approval_commit': 'approval_journal_committed',
    'probe_read': 'probe_after_read',
    'probe_copy': 'probe_after_copy',
    'probe_close': 'probe_after_close',
    'planned_stage_before_create': 'candidate_before_create',
    'partial_unpublished_stage': 'candidate_opened',
    'completed_stage_before_publish': 'candidate_stage_durable',
    'no_clobber_target_appears': 'candidate_publication_pinned',
    'publish_before_phase_record': 'candidate_published',
    'source_verified_reply_loss': 'source_verified_applied',
}


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def plan(d):
    path = Path(d) / 'campaign_control_recovery_v1.json'
    return json.loads(path.read_text()) if path.exists() else None


def canonical_control(d):
    with sqlite3.connect(f"file:{Path(d) / 'campaign_control_v1.db'}?mode=ro", uri=True) as c:
        return json.loads(c.execute("SELECT body FROM control WHERE id='1'").fetchone()[0])


def originals(d):
    """Byte-pinned original parts (-shm is SQLite's volatile index until a plan pins it)."""
    return {s: sha(Path(d) / f'campaign_control_v1.db{s}') for s in FAMILY if s != '-shm' and (Path(d) / f'campaign_control_v1.db{s}').exists()}


def archive_intact(d, p, before):
    """The original family is either still in place untouched (no move started) or entirely in this plan's
    checked archive with the planned bytes."""
    if p is None:
        return originals(d) == before
    op = p['archiveOperation']
    saved = {part['suffix']: Path(d) / f"campaign_control_v1.db{part['suffix']}.corrupt.{op}" for part in p['inventory']}
    if not any(path.exists() for path in saved.values()):
        return originals(d) == before
    for part in p['inventory']:
        path = saved[part['suffix']]
        if path.exists() != part['present'] or (part['present'] and sha(path) != part['sha256']):
            return False
    return all(saved[suffix].exists() and sha(saved[suffix]) == digest for suffix, digest in before.items())


class Session:
    """One host process; the actor plays the Dart source with schema-valid notices."""

    def __init__(self, d, cut=None, out=None):
        self.d = d
        self.h = Host(d, cut, out)
        self.latest = None
        self.premature = 0
        self.main_session = None
        self.trail = []

    def send(self, value):
        reply = self.h.send(value)
        label = value.get('op') or (value.get('args') or {}).get('action') or value.get('method')
        self.trail.append((label, None if reply is None else {k: reply.get(k) for k in ('code', 'state', 'phase', 'reason', '_hostReplyTimeout') if k in reply}))
        return reply

    def status(self):
        return self.send(dict(method='status', args=dict(protocol=2)))

    def observe(self):
        r = self.send(dict(method='recoverControl', args=dict(protocol=2, action='observe')))
        if r is not None and r.get('kind') == 'controlRecovery':
            self.latest = r
            self.main_session = r['completionSession']['sessionId']
        return r

    def program(self):
        p = plan(self.d)
        return dict(kind='bootstrap_only', dbUuid=p['continuity']['bound'], pendingOperationId=None, targetDigest=None,
                    authGeneration=None, targetDbUuid=None)

    def notice_args(self, action, latest=None, **override):
        latest = latest or self.latest
        args = dict(protocol=2, action=action, sessionId=latest['completionSession']['sessionId'], recoveryId=latest['recoveryId'],
                    challenge=latest['challenge'], candidateEpoch=latest['candidateEpoch'], sourceCheckId=latest['sourceCheckId'],
                    sourceRevision=str(uuid.uuid4()), program=self.program(), sourceEvidence=dict(kind='verified_control_only'))
        args.update(override)
        return args

    def notice(self, args):
        r = self.send(dict(method='recoverControl', args=args))
        if r is not None and r.get('kind') == 'controlRecovery':
            self.latest = r
        return r

    def probe_grant(self):
        """A foreign engine session asks for ordinary use; a success before both approvals is a premature grant."""
        p = plan(self.d)
        created = self.send(dict(op='new_session', kind='engine'))
        if created is None:
            return None
        reply = self.status()
        if reply is None:
            return None
        granted = 'ledgerEpoch' in reply
        if granted and (p is None or p['phase'] != 'approved'):
            self.premature += 1
        if self.main_session:
            self.send(dict(op='use_session', sessionId=self.main_session))
        return granted

    def drive_to_approval(self):
        """status -> observe -> sourceVerified -> pendingResolved, probing ordinary use between the steps.
        Returns the last reply, or None when the process halted at its cut."""
        if self.status() is None:
            return None
        seen = self.observe()
        if seen is None or seen.get('state') != 'recovering':
            return seen
        if self.probe_grant() is None:
            return None
        verified = self.notice(self.notice_args('sourceVerified'))
        if verified is None or verified.get('phase') != 'awaiting_pending':
            return verified
        if self.probe_grant() is None:
            return None
        return self.notice(self.notice_args('pendingResolved'))

    def finish(self):
        code, log = self.h.finish()
        return code, log


class Case48:
    def __init__(self):
        self.runs = []

    def kill_each_cut(self, cuts):
        premature = 0
        for cut in cuts:
            seam = CUT_SEAMS[cut]
            run = dict(cut=cut)
            work = Path(tempfile.mkdtemp(prefix='native-case48-'))
            d = str(work / 'files')
            Path(d).mkdir()
            out = work / 'cut.json'
            bound_ledger(d)
            damage(d, 'json')
            run['before'] = originals(d)
            b = Session(d, seam, out)
            b.drive_to_approval()
            _, killed_log = b.finish()
            premature += b.premature
            if not out.is_file():
                raise AssertionError(f'actual cut not reached: {cut} -> {seam}; replies={b.trail}; host log tail={killed_log[-1500:]}')
            reached = json.loads(out.read_text())
            if reached['cutReached'] != seam.split('@')[0] or reached['pid'] != b.h.p.pid:
                raise AssertionError(f'cut record mismatch: {reached}')
            run['killed'] = plan(d)
            if cut == 'no_clobber_target_appears':
                (Path(d) / 'campaign_control_v1.db').write_bytes(b'foreign bytes at the canonical name')
            c = Session(d)
            final = c.drive_to_approval()
            ordinary = c.status()
            run['ordinaryAfterApproval'] = ordinary is not None and 'ledgerEpoch' in ordinary
            code, log = c.finish()
            if code != 0:
                raise AssertionError(log)
            premature += c.premature
            run['premature'] = b.premature + c.premature
            run.update(final=final, final_plan=plan(d), dir=str(work), d=d, killedPid=b.h.p.pid, restartPid=c.h.p.pid,
                       killedTrail=b.trail, restartTrail=c.trail)
            self.runs.append(run)
        return dict(testedVariantCount=len(self.runs), prematureNormalGrantCount=premature,
                    prematureCuts=[r['cut'] for r in self.runs if r['premature']],
                    actualProcessIds=[[r['killedPid'], r['restartPid']] for r in self.runs])

    def restart_checks(self):
        changed = lost = unchecked = 0
        details = []
        for run in self.runs:
            before = (changed, lost, unchecked)
            d, killed, final_plan = run['d'], run['killed'], run['final_plan']
            if killed is not None and final_plan is not None:
                if any(killed[k] != final_plan[k] for k in ['recoveryId', 'candidateEpoch', 'archiveOperation', 'inventory']):
                    changed += 1
                if killed.get('publication') and final_plan.get('publication') != killed['publication']:
                    changed += 1
                if killed.get('approvalNonce') and final_plan.get('approvalNonce') != killed['approvalNonce']:
                    changed += 1
            if not archive_intact(d, final_plan, run['before']):
                lost += 1
            approved = final_plan is not None and final_plan['phase'] == 'approved'
            if run['cut'] == 'no_clobber_target_appears':
                # preserved fault: the foreign file stays, nothing approved
                if approved or (Path(d) / 'campaign_control_v1.db').read_bytes() != b'foreign bytes at the canonical name':
                    unchecked += 1
                if (run['final'] or {}).get('reason') != 'canonical_invalid':
                    unchecked += 1
            elif approved:
                stamp = canonical_control(d)
                approval = stamp.get('recoveryApproval') or {}
                if stamp.get('recoveryGatePhase') != 'approved' or approval.get('approvalNonce') != final_plan['approvalNonce'] or not run.get('ordinaryAfterApproval'):
                    unchecked += 1
            else:
                unchecked += 1  # every other cut must re-enter and finish the same approval
            if (changed, lost, unchecked) != before:
                details.append(dict(cut=run['cut'], finalPhase=(final_plan or {}).get('phase'), final=run['final'],
                                    killedTrail=run['killedTrail'], restartTrail=run['restartTrail']))
        if details:
            print(json.dumps(dict(case=48, failedRuns=details)), file=sys.stderr, flush=True)
        for run in self.runs:
            shutil.rmtree(run['dir'], ignore_errors=True)
        return dict(operationChangedCount=changed, archiveLostCount=lost, uncheckedApprovalCount=unchecked, failedRuns=details)

    def distinguish(self):
        rebuilt = fresh = 0
        archive_changed = False
        # (1) an UNPUBLISHED partial stage of the planned operation is rebuilt by the same operation
        with tempfile.TemporaryDirectory(prefix='native-case48-stage-') as work:
            d = str(Path(work) / 'files')
            Path(d).mkdir()
            bound_ledger(d)
            damage(d, 'json')
            before = originals(d)
            out = Path(work) / 'cut.json'
            b = Session(d, 'candidate_opened', out)
            b.drive_to_approval()
            b.finish()
            killed = plan(d)
            stage = Path(d) / 'campaign_control_v1.db.publish-stage'
            partial = stage.exists() and not (Path(d) / 'campaign_control_v1.db').exists() and killed['phase'] == 'archived'
            c = Session(d)
            c.status()
            seen = c.observe()
            c.finish()
            after = plan(d)
            if partial and seen.get('phase') == 'awaiting_source' and after['recoveryId'] == killed['recoveryId'] and \
                    canonical_control(d)['recoveryCandidate']['recoveryId'] == killed['recoveryId']:
                rebuilt += 1
            archive_changed |= not archive_intact(d, after, before)
        # (2) a PUBLISHED candidate damaged afterwards is never rebuilt as fresh
        with tempfile.TemporaryDirectory(prefix='native-case48-pub-') as work:
            d = str(Path(work) / 'files')
            Path(d).mkdir()
            bound_ledger(d)
            damage(d, 'json')
            before = originals(d)
            a = Session(d)
            a.status()
            a.observe()
            a.finish()
            published = plan(d)
            canonical = Path(d) / 'campaign_control_v1.db'
            raw = bytearray(canonical.read_bytes())
            raw[len(raw) // 2:len(raw) // 2 + 64] = b'\x5a' * 64
            canonical.write_bytes(bytes(raw))
            damaged = sha(canonical)
            c = Session(d)
            ordinary = c.status()
            seen = c.observe()
            c.finish()
            after = plan(d)
            if (ordinary is not None and 'ledgerEpoch' in ordinary) or after['recoveryId'] != published['recoveryId'] or \
                    sha(canonical) != damaged or (Path(d) / 'campaign_control_v1.db.publish-stage').exists() or seen.get('state') != 'fault':
                fresh += 1
            archive_changed |= not archive_intact(d, after, before)
        return dict(sameOperationUnpublishedRebuildCount=rebuilt, publishedCorruptCandidateFreshCount=fresh,
                    originalArchiveChanged=archive_changed)


class Case55:
    def __init__(self):
        self.work = tempfile.mkdtemp(prefix='native-case55-')
        self.d = str(Path(self.work) / 'files')
        Path(self.d).mkdir()
        bound_ledger(self.d)
        damage(self.d, 'json')
        self.s = Session(self.d)
        self.s.status()
        self.s.observe()

    def wrong_binding(self, fields):
        accepted = 0
        for field in fields:
            before = Path(self.d, 'campaign_control_recovery_v1.json').read_bytes()
            args = self.s.notice_args('sourceVerified', **{field: str(uuid.uuid4())})
            r = self.s.send(dict(method='recoverControl', args=args))
            if r.get('kind') == 'controlRecovery' and r.get('phase') == 'awaiting_pending':
                accepted += 1
            if Path(self.d, 'campaign_control_recovery_v1.json').read_bytes() != before:
                accepted += 1
        return dict(wrongBindingAcceptedCount=accepted, testedFields=len(fields))

    def drop_approval_reply(self):
        verified = self.s.notice(self.s.notice_args('sourceVerified'))
        assert verified['phase'] == 'awaiting_pending', verified
        resolve = self.s.notice_args('pendingResolved')
        lost = self.s.send(dict(method='recoverControl', args=resolve))  # the reply is "lost": not used below
        seen = self.s.send(dict(method='recoverControl', args=dict(protocol=2, action='observe')))
        retried = self.s.send(dict(method='recoverControl', args=resolve))
        p = plan(self.d)
        stamp = canonical_control(self.d)
        nonces = {p.get('approvalNonce'), (stamp.get('recoveryApproval') or {}).get('approvalNonce')}
        approvals = 1 if (p['phase'] == 'approved' and len(nonces) == 1 and None not in nonces and retried == lost and
                          seen.get('state') == 'recovered') else 0
        ordinary = self.s.status()
        new_epoch = int(seen.get('candidateEpoch') != verified['candidateEpoch'] or ordinary.get('ledgerEpoch') != p['candidateEpoch'])
        # A request handle carrying the ORIGINAL (damaged) ledger epoch never executes on the recovered ledger.
        old_epoch = p['continuity']['ledgerEpoch']
        executed = 0
        lane = 'work'  # beginBootstrap's lane (CampaignControlV2Input.kt controlV2BusinessLanes)
        ticket = self.s.send(dict(method='issueIntentTicket', args=dict(protocol=2, ledgerEpoch=ordinary['ledgerEpoch'], processEpoch=ordinary['processEpoch'],
                                  rootId=ordinary['rootId'], producer='dartRoot', producerCapability=ordinary['producerCapability'],
                                  intentOrdinal=ordinary['nextIntentOrdinal'][lane], intentNonce=str(uuid.uuid4()), consumerOwner=str(uuid.uuid4()), lane=lane)))
        if 'ticket' in ticket:
            staged = self.s.send(dict(method='stageRequest', args=dict(ticket=ticket['ticket'], expectedNext=ordinary['lanes'][lane]['nextSeq'],
                                      command=dict(businessMethod='beginBootstrap', payload={}))))
            if 'handle' not in staged:
                raise AssertionError(f'cannot stage a request on the recovered ledger: {staged}')
            forged = dict(staged['handle'], ledgerEpoch=old_epoch)
            run = self.s.send(dict(method='executeRequest', args=dict(handle=forged)))
            if 'reply' in run:
                executed += 1
            # control: the same handle with its real epoch does execute (the forged refusal is about the epoch)
            real = self.s.send(dict(method='executeRequest', args=dict(handle=staged['handle'])))
            if 'reply' not in real:
                raise AssertionError(f'the real handle did not execute either: {real}')
        else:
            raise AssertionError(f'cannot stage a request on the recovered ledger: {ticket}')
        return dict(approvalCount=approvals, newEpochOnRetryCount=new_epoch, oldEpochExecuteCount=executed)

    def source_verified_reply_loss(self):
        code, log = self.s.finish()
        if code != 0:
            raise AssertionError(log)
        shutil.rmtree(self.work, ignore_errors=True)
        with tempfile.TemporaryDirectory(prefix='native-case55-loss-') as work:
            d = str(Path(work) / 'files')
            Path(d).mkdir()
            bound_ledger(d)
            damage(d, 'json')
            s = Session(d)
            s.status()
            s.observe()
            payload = s.notice_args('sourceVerified')
            first = s.send(dict(method='recoverControl', args=payload))  # applied; reply treated as lost
            journal_after_first = Path(d, 'campaign_control_recovery_v1.json').read_bytes()
            replay = s.send(dict(method='recoverControl', args=payload))
            changed = s.send(dict(method='recoverControl', args=dict(payload, sourceRevision=str(uuid.uuid4()))))
            effects = 1 if Path(d, 'campaign_control_recovery_v1.json').read_bytes() == journal_after_first and plan(d)['phase'] == 'awaiting_pending' else 2
            code, log = s.finish()
            if code != 0:
                raise AssertionError(log)
            return dict(sameCheckSamePayloadEffectCount=effects, originalResultReplayed=replay == first and first.get('phase') == 'awaiting_pending',
                        changedPayloadAcceptedCount=0 if changed.get('kind') != 'controlRecovery' else 1)


# Case 57: native-readable unknown continuity/inventory. The four receipt variants are decided from OWNER's SQL meta
# and no-backup creation record, which native recovery never reads (ControlRecoveryInventory sources); the matching
# creation fixtures CS04/CS05/CS08 are dart_native. They are refused here, never imitated with a seed.
NATIVE_57 = {'control_metadata_unreadable', 'unpaired_archive', 'family_part_missing', 'manifest_invalid', 'unsupported_format'}


def case57(faults):
    unsupported = [f for f in faults if f not in NATIVE_57]
    fresh = approvals = 0
    preserved = True
    for fault in [f for f in faults if f in NATIVE_57]:
        with tempfile.TemporaryDirectory(prefix='native-case57-') as work:
            d = str(Path(work) / 'files')
            Path(d).mkdir()
            bound_ledger(d)
            db = Path(d) / 'campaign_control_v1.db'
            if fault == 'control_metadata_unreadable':
                c = sqlite3.connect(db, isolation_level=None)
                c.execute("UPDATE control SET body='{broken' WHERE id='1'")
                c.close()
            elif fault == 'unsupported_format':
                c = sqlite3.connect(db, isolation_level=None)
                body = json.loads(c.execute("SELECT body FROM control WHERE id='1'").fetchone()[0])
                body['schemaVersion'] = 999
                c.execute("UPDATE control SET body=? WHERE id='1'", (json.dumps(body),))
                c.close()
            elif fault == 'unpaired_archive':
                op = str(uuid.uuid4())
                db.rename(Path(d) / f'campaign_control_v1.db.corrupt.{op}')  # an archive without its manifest/plan
            elif fault == 'family_part_missing':
                c = sqlite3.connect(db, isolation_level=None)
                c.execute('PRAGMA journal_mode=WAL')
                c.execute("INSERT INTO barrier(id,body) VALUES(?,?)", (str(uuid.uuid4()), '{"state":"Released"}'))
                c.close()
                c = sqlite3.connect(db, isolation_level=None)
                c.execute('PRAGMA wal_autocheckpoint=0')
                c.execute("INSERT INTO barrier(id,body) VALUES(?,?)", (str(uuid.uuid4()), '{"state":"Released"}'))
                wal = Path(str(db) + '-wal').read_bytes()
                c.close()
                Path(str(db) + '-wal').write_bytes(wal)
                db.unlink()
            elif fault == 'manifest_invalid':
                (Path(d) / f'campaign_control_v1.db.quarantine-{uuid.uuid4()}.manifest.json').write_text('{"format":1}')
            before = {p.name: sha(p) for p in Path(d).iterdir() if p.is_file() and p.name.startswith('campaign_control') and not p.name.endswith('-shm')}
            s = Session(d)
            ordinary = s.status()
            seen = s.observe()
            if seen and seen.get('state') == 'recovering':
                s.notice(s.notice_args('sourceVerified'))
                s.notice(s.notice_args('pendingResolved'))
            again = s.status()
            code, log = s.finish()
            if code != 0:
                raise AssertionError(log)
            if any(r is not None and 'ledgerEpoch' in r for r in (ordinary, again)) or (fault in ('unpaired_archive', 'family_part_missing') and db.exists()):
                fresh += 1
            p = plan(d)
            if p is not None and p['phase'] in ('approving', 'approved'):
                approvals += 1
            after = {p.name: sha(p) for p in Path(d).iterdir() if p.is_file() and p.name in before}
            if after != before:
                preserved = False
            print(json.dumps(dict(case=57, fault=fault, status=(ordinary or {}).get('code'), observe=(seen or {}).get('state'),
                                  reason=(seen or {}).get('reason'))), file=sys.stderr, flush=True)
    if unsupported:
        return dict(error='Unsupported', unsupportedFaults=unsupported, nativeMeasured=dict(freshLedgerCount=fresh, approvalCount=approvals,
                    originalFamilyPreserved=preserved))
    return dict(freshLedgerCount=fresh, approvalCount=approvals, originalFamilyPreserved=preserved)


if __name__ == '__main__':
    case48 = case55 = None
    for line in sys.stdin:
        command = json.loads(line)
        assert set(command) == {'action', 'args'}
        action, args = command['action'], command['args']
        if action == 'recovery_kill_actual_process_at_each_durable_cut':
            case48 = Case48()
            result = case48.kill_each_cut(args['cuts'])
        elif action == 'recovery_restart_and_check_same_operation_or_preserved_fault':
            result = case48.restart_checks()
        elif action == 'recovery_distinguish_unpublished_stage_and_published_candidate':
            result = case48.distinguish()
        elif action == 'recovery_wrong_binding_matrix':
            case55 = Case55()
            result = case55.wrong_binding(args['fields'])
        elif action == 'recovery_drop_approval_reply_and_observe':
            result = case55.drop_approval_reply()
        elif action == 'recovery_source_verified_reply_loss_after_next_challenge':
            result = case55.source_verified_reply_loss()
        elif action == 'recovery_unprovable_control_inventory_matrix':
            result = case57(args['faults'])
        else:
            raise NotImplementedError(action)
        print(json.dumps(result), flush=True)
