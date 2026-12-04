"""K2+K host test: real Android channel/store in a real host process.

Fresh both orders unblocked with identical intake, D244 observe routes to the
legacy plan, and the empty-file route completes sourceVerified/pendingResolved
with typed notices through approval. No expected values are accepted from the
product: digests are recomputed here from the frozen canonical JSON rules.
"""
from contextlib import ExitStack
import hashlib
import json
import os
import sqlite3
import subprocess
import tempfile
import time
from pathlib import Path

from child_jvm_tmp import child_jvm_tmp, java_tmpdir_arg

ROOT = Path(__file__).resolve().parents[3]


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


class HostProtocolFailure(AssertionError):
    def __init__(self, reply, diagnostic):
        super().__init__(diagnostic)
        self.reply = reply


class Host:
    def __init__(self, directory):
        env = dict(os.environ)
        with ExitStack() as resources:
            jvm_arg = java_tmpdir_arg(resources.enter_context(child_jvm_tmp()))
            env["JAVA_TOOL_OPTIONS"] = f'{env.get("JAVA_TOOL_OPTIONS", "")} "{jvm_arg}"'.strip()
            self.errors = resources.enter_context(tempfile.TemporaryFile())
            self.p = subprocess.Popen(
                [str(ROOT / ".agent-runs/control-recovery-host/campaign-recovery-host"), directory],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors, text=True, env=env,
            )
            resources.callback(self.p.stdout.close)
            self.resources = resources.pop_all()
        self.closed = False
        self.last_call = "startup"
        self.elapsed_ms = 0

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, traceback):
        try:
            self.close()
        except (AssertionError, OSError) as close_error:
            if exc is None:
                raise
            exc.add_note(f"Host cleanup: {close_error}")

    def diagnostic(self, reply=None):
        fd = self.errors.fileno()
        size = os.fstat(fd).st_size
        stderr = os.pread(fd, 5000, max(0, size - 5000)).decode(errors="replace")
        return (f"method={self.last_call} elapsedMs={self.elapsed_ms:.1f} reply={reply!r}"
                f" exit={self.p.poll()}\nstderr tail:\n{stderr}")

    def send(self, value):
        assert "expect" not in value
        self.last_call = value.get("method") or value["op"]
        action = value.get("args", {}).get("action")
        if action is not None:
            self.last_call += f"/{action}"
        started = time.monotonic()
        try:
            self.p.stdin.write(json.dumps(value) + "\n")
            self.p.stdin.flush()
            line = self.p.stdout.readline()
        except (OSError, UnicodeError) as e:
            self.elapsed_ms = (time.monotonic() - started) * 1000
            raise AssertionError(self.diagnostic()) from e
        self.elapsed_ms = (time.monotonic() - started) * 1000
        assert line, self.diagnostic()
        try:
            reply = json.loads(line)
        except json.JSONDecodeError as e:
            raise AssertionError(self.diagnostic(line)) from e
        assert isinstance(reply, dict), self.diagnostic(reply)
        if "harnessError" in reply:
            raise HostProtocolFailure(reply, self.diagnostic(reply))
        return reply

    def observe(self):
        return self.send(dict(method="recoverControl", args=dict(protocol=2, action="observe")))

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            try:
                self.p.stdin.close()
            except BrokenPipeError:
                pass
            code = self.p.wait(timeout=30)
            assert code == 0, self.diagnostic()
        except subprocess.TimeoutExpired as e:
            raise AssertionError(self.diagnostic()) from e
        finally:
            try:
                if self.p.poll() is None:
                    self.p.kill()
                    self.p.wait()
            finally:
                self.resources.close()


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


def check_host_reply_timeout():
    with tempfile.TemporaryDirectory(prefix="legacy-adopt-timeout-") as directory, Host(directory) as host:
        gate = host.send(dict(op="serial_hold"))["gateId"]
        try:
            try:
                reply = host.send(dict(method="status", args=dict(protocol=2)))
            except HostProtocolFailure as error:
                assert error.reply == dict(
                    harnessError="HOST_REPLY_TIMEOUT", stage="awaitChannelReply",
                    channel="com.fentanest.mysafetyreport/campaign_control_v2", method="status", waitMs=20_000,
                ), error
            else:
                raise AssertionError(f"Unanswered status returned a product reply: {reply!r}")
        finally:
            released = host.send(dict(op="serial_release", gateId=gate))
            assert released["released"] is True, released
    print("PASS unanswered Android channel call fails with host wait diagnostics", flush=True)


def check_product_storage_wait():
    with tempfile.TemporaryDirectory(prefix="legacy-adopt-storage-wait-") as directory, Host(directory) as host:
        # A file at the staging path blocks the real channel's origin-pin write.
        (Path(directory) / "control-recovery-tmp").touch()
        reply = host.send(dict(method="status", args=dict(protocol=2)))
        assert reply == dict(code="StorageWait", accepted=False, retryable=True), reply
    print("PASS Android StorageWait envelope remains a product reply", flush=True)


check_host_reply_timeout()
check_product_storage_wait()


with tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as fresh, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as fresh2, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as d244, \
     tempfile.TemporaryDirectory(prefix="legacy-adopt-host-") as empty:
    with ExitStack() as hosts:
        # K: fresh observe-first is idle with the original intake, and stays identical.
        a = hosts.enter_context(Host(fresh))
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
        b = hosts.enter_context(Host(fresh2))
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
        c = hosts.enter_context(Host(d244))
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
        resolved = c.send(notice(c, "pendingResolved", verified, dict(ev, phase="published"), program(db)))
        assert resolved["state"] == "recovered" and resolved["phase"] == "approved", resolved
        assert (Path(d244) / "campaign_control_v1.db").is_file()
        assert not list(Path(d244).glob("campaign_control_v1.db.corrupt.*"))
        c.close()
        # K2: empty file completes the typed port; originals are preserved, then a fresh ledger opens.
        (Path(empty) / "campaign_control_v1.db").write_text("")
        e = hosts.enter_context(Host(empty))
        early = e.send(dict(method="status", args=dict(protocol=2)))
        assert early.get("code") == "BootstrapRequired", early
        seen = e.observe()
        assert seen["state"] == "recovering" and seen["origin"] == "none", seen
        db = uuid4ish("db2")
        ev = evidence(seen["recoveryId"], seen["candidateEpoch"], db, "eligible_input")
        verified = e.send(notice(e, "sourceVerified", seen, ev, program(db)))
        assert verified["phase"] == "awaiting_pending", verified
        resolved = e.send(notice(e, "pendingResolved", verified, dict(ev, phase="published"), program(db)))
        assert resolved["state"] == "recovered", resolved
        assert not (Path(empty) / "campaign_control_v1.db").exists()
        assert list(Path(empty).glob("campaign_control_v1.db.corrupt.*"))
        late = e.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in late, late
        e.close()
        # Crash reentry: a new process observes the approved recovery, then the ordinary ledger opens.
        f = hosts.enter_context(Host(empty))
        cold = f.observe()
        assert cold["state"] == "recovered" and cold["phase"] == "approved", cold
        assert cold["origin"] == "legacy_empty_exception_D228", cold
        assert canonical(cold["nativeIntake"]) == canonical(resolved["nativeIntake"]), (cold, resolved)
        opened = f.send(dict(method="status", args=dict(protocol=2)))
        assert "ledgerEpoch" in opened, f.diagnostic(opened)
        f.close()
        print("PASS legacy adoption host: fresh both orders idle with identical intake; D244 keep-row adoption; empty-file typed port to approval with preservation; crash reentry stays recovered")
