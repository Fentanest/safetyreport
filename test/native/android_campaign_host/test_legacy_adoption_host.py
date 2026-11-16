"""K2+K host test: real Android channel/store in a real host process.

Fresh both orders unblocked with identical intake, D244 observe routes to the
legacy plan, and the empty-file route completes sourceVerified/pendingResolved
with typed notices through approval. No expected values are accepted from the
product: digests are recomputed here from the frozen canonical JSON rules.
"""
import hashlib
import json
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


class Host:
    def __init__(self, directory):
        self.p = subprocess.Popen(
            [str(ROOT / ".agent-runs/control-recovery-host/campaign-recovery-host"), directory],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    def send(self, value):
        assert "expect" not in value
        self.p.stdin.write(json.dumps(value) + "\n"); self.p.stdin.flush()
        line = self.p.stdout.readline(); assert line, "native owner host exited"
        return json.loads(line)
    def observe(self):
        return self.send(dict(method="recoverControl", args=dict(protocol=2, action="observe")))
    def close(self):
        if self.p.poll() is None:
            self.p.stdin.close(); code = self.p.wait(timeout=30)
            if code: raise AssertionError(self.p.stderr.read()[-5000:])
        self.p.stdout.close(); self.p.stderr.close()


READ_KEYS = ["canonicalUuid", "personalAccountChangePhase", "personalAccountChangePending",
    "sharedJournal", "sharedReceipt", "sharedContext", "sharedAuthAuthority", "sharedAccessEvidence",
    "exchangeHistory", "recoveryHistory", "creatorReceipt", "activationTrace",
    "currentGenerationTrace", "nativeValidControlRow"]


def evidence(recovery_id, epoch, db, phase):
    read_set = {"version": 1, "reads": {k: "absent" for k in READ_KEYS}}
    value = {"kind": "legacy_empty_exception_D228", "legacyIntakeId": uuid4ish("intake"),
        "adoptionOperationId": uuid4ish("adopt"), "creationScopeId": uuid4ish("scope"),
        "dbUuid": db, "phase": phase, "intakeReadSet": read_set}
    record = {"formatVersion": 1, "recoveryId": recovery_id, "candidateEpoch": epoch,
        "intakeReadSet": read_set}
    for key in ["legacyIntakeId", "adoptionOperationId", "creationScopeId", "dbUuid"]:
        record[key] = value[key]
    value["intakeRecordSha256"] = hashlib.sha256(canonical(record).encode()).hexdigest()
    return value


_counter = [0]
def uuid4ish(tag):
    _counter[0] += 1
    import uuid
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "%s-%d" % (tag, _counter[0])))


def program(db):
    return {"kind": "bootstrap_only", "dbUuid": db, "pendingOperationId": None,
        "targetDigest": None, "authGeneration": None, "targetDbUuid": None}


def notice(session, action, observed, ev, prog):
    return dict(method="recoverControl", args=dict(
        protocol=2, action=action, sessionId=observed["completionSession"]["sessionId"],
        recoveryId=observed["recoveryId"], challenge=observed["challenge"],
        candidateEpoch=observed["candidateEpoch"], sourceCheckId=observed["sourceCheckId"],
        sourceRevision=uuid4ish("rev"), program=prog, sourceEvidence=ev))


def seed_d244(path):
    row = {"schemaVersion": 1, "ledgerEpoch": uuid4ish("epoch"), "nextSeq": 1, "barrierGeneration": 0,
        "evaluationReqSeq": 0, "evaluationDoneSeq": 0, "controlRetryCount": 0,
        "resetState": "Ready", "processEpoch": uuid4ish("proc"), "health": "Ready",
        "lastRecovery": {"participants": 0, "permits": 0, "barriers": 0}}
    with sqlite3.connect(path) as db:
        db.execute("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
        db.execute("INSERT INTO control(id,body) VALUES(?,?)", ("1", json.dumps(row)))


with tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as fresh, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as fresh2, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as d244, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as empty:
    hosts = []
    try:
        # K: fresh observe-first is idle with the original intake, and stays identical.
        a = Host(fresh); hosts.append(a)
        first = a.observe()
        assert first["state"] == "idle", first
        assert all(v == "absent" for v in first["nativeIntake"]["reads"].values()), first
        assert (Path(fresh) / "native_origin_audit_v1.json").is_file()
        status = a.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in status and "completionSession" in status, status
        again = a.observe()
        assert again["state"] == "idle", again
        assert canonical(again["nativeIntake"]) == canonical(first["nativeIntake"]), (again, first)
        a.close()
        # K: fresh status-first is also unblocked with the same intake.
        b = Host(fresh2); hosts.append(b)
        created = b.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in created, created
        after = b.observe()
        assert after["state"] == "idle", after
        assert canonical(after["nativeIntake"]) == canonical(first["nativeIntake"]), (after, first)
        b.close()
        # K1+K2: D244 row routes to the legacy plan; ordinary status is held.
        # K1 (a): the first open mints the fingerprint, then ordinary use waits for
        # adoption. The gateway must status-first (mint), then observe.
        seed_d244(str(Path(d244) / "campaign_control_v1.db"))
        c = Host(d244); hosts.append(c)
        held = c.send(dict(method="status", args=dict(protocol=2)))
        assert held.get("code") == "BootstrapRequired", held
        seen = c.observe()
        assert seen["state"] == "recovering" and seen["phase"] == "awaiting_source", seen
        assert seen["origin"] == "legacy_empty_exception_D228", seen
        assert seen["nativeIntake"]["reads"]["nativeValidControlRow"] == "absent", seen
        db = uuid4ish("db")
        ev = evidence(seen["recoveryId"], seen["candidateEpoch"], db, "eligible_input")
        verified = c.send(notice(c, "sourceVerified", seen, ev, program(db)))
        assert verified["phase"] == "awaiting_pending", verified
        assert verified["origin"] == "legacy_empty_exception_D228", verified
        resolved = c.send(notice(c, "pendingResolved", verified, dict(ev, phase="activated"), program(db)))
        assert resolved["state"] == "recovered" and resolved["phase"] == "approved", resolved
        assert (Path(d244) / "campaign_control_v1.db").is_file()
        assert not list(Path(d244).glob("campaign_control_v1.db.corrupt.*"))
        c.close()
        # K2: empty file completes the typed port; originals are preserved, then a fresh ledger opens.
        (Path(empty) / "campaign_control_v1.db").write_text("")
        e = Host(empty); hosts.append(e)
        early = e.send(dict(method="status", args=dict(protocol=2)))
        assert early.get("code") == "BootstrapRequired", early
        seen = e.observe()
        assert seen["state"] == "recovering" and seen["origin"] == "none", seen
        db = uuid4ish("db2")
        ev = evidence(seen["recoveryId"], seen["candidateEpoch"], db, "eligible_input")
        verified = e.send(notice(e, "sourceVerified", seen, ev, program(db)))
        assert verified["phase"] == "awaiting_pending", verified
        resolved = e.send(notice(e, "pendingResolved", verified, dict(ev, phase="activated"), program(db)))
        assert resolved["state"] == "recovered", resolved
        assert not (Path(empty) / "campaign_control_v1.db").exists()
        assert list(Path(empty).glob("campaign_control_v1.db.corrupt.*"))
        late = e.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in late, late
        e.close()
        # Crash reentry: a new process observes the approved recovery, then the ordinary ledger opens.
        f = Host(empty); hosts.append(f)
        cold = f.observe()
        assert cold["state"] == "recovered" and cold["phase"] == "approved", cold
        assert cold["origin"] == "legacy_empty_exception_D228", cold
        assert canonical(cold["nativeIntake"]) == canonical(resolved["nativeIntake"]), (cold, resolved)
        opened = f.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in opened, opened
        f.close()
        print("PASS legacy adoption host: fresh both orders idle with identical intake; D244 keep-row adoption; empty-file typed port to approval with preservation; crash reentry stays recovered")
    finally:
        for h in hosts:
            h.close()
