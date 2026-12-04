"""Replay V4 through the real Android OWNER channels in independent JVMs."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
from queue import Empty, Queue
import shutil
import signal
import sqlite3
import subprocess
import tempfile
from threading import Event, Thread
import time
import uuid

from child_jvm_tmp import child_jvm_tmp, java_tmpdir_arg

ROOT = Path(__file__).resolve().parents[3]
ARTIFACT = ROOT / ".agent-runs/control-recovery-host"
ANDROID = ROOT / "packages/community_attestation/android"
MAIN = "com.fentanest.community_attestation.SharingRestartV2ProcessMain"
CONTROL = "no_backup/campaign_control_recovery_v1.json"
PIN = "no_backup/native_origin_audit_v1.json"
REQUEST = "no_backup/sharing-restart/request.json"
QUARANTINE = "no_backup/transfer-quarantine"
DB = "databases/community.db"
PERSONAL = "databases/standalone_reports.db"
PREFS = "shared_prefs/UserActionPublication.xml"
FILES = (CONTROL, PIN, DB, DB + "-shm", DB + "-wal", PREFS)
# Captured from the production login/confirmation and connection writers
# with offline Auth and account responses.
SECURE_WRITER_FIXTURE = ROOT / "test/fixtures/sharing_restart_writer_secure.json"
SHARED_SECURE_KEYS = (
    "community_session_v1",
    "community_connection_v1",
    "community_consumed_callback_v1",
)


class CutReached(Exception):
    pass


class AndroidHost:
    def __init__(self, root, *, cut=None, old_cut=None, alias_layout=True):
        self.root, self.cut, self.old_cut = root, cut, old_cut
        self.alias_layout = alias_layout
        self.stack = ExitStack()
        self.process = None
        self.killed = False

    def __enter__(self):
        tmp = self.stack.enter_context(child_jvm_tmp())
        self.marker = tmp / "cut"
        stderr = self.stack.enter_context((tmp / "stderr").open("w+"))
        self.stderr = stderr
        env = dict(os.environ)
        for variable in ("JAVA_TOOL_OPTIONS", "SR_RECOVERY_DATA_ROOT", "SR_RECOVERY_CUT",
                         "SR_RECOVERY_CUT_OUT", "SR_V4_CUT", "SR_V4_CUT_OUT"):
            env.pop(variable, None)
        if self.cut:
            env.update(SR_V4_CUT=self.cut, SR_V4_CUT_OUT=str(self.marker))
        if self.old_cut:
            env.update(SR_RECOVERY_CUT=self.old_cut, SR_RECOVERY_CUT_OUT=str(self.marker))
        directory = self.root
        if not self.alias_layout:
            directory = self.root / "no_backup"
            directory.mkdir(parents=True, exist_ok=True)
            env["SR_RECOVERY_DATA_ROOT"] = str(self.root)
        classpath = os.pathsep.join([
            str(ARTIFACT / "control-v2-host.jar"), (ARTIFACT / "runtime-classpath.txt").read_text().strip(),
        ])
        args = [str(Path(env["JAVA_HOME"]) / "bin/java"), java_tmpdir_arg(tmp),
                "--add-opens=java.base/java.io=ALL-UNNAMED", "-XX:ActiveProcessorCount=2",
                "-XX:TieredStopAtLevel=1", "-Xmx768m", "-cp", classpath, MAIN, str(directory), str(ARTIFACT)]
        self.process = subprocess.Popen(args, cwd=ANDROID, env=env, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr)
        self.replies = Queue()
        self.reader = Thread(target=self.read_replies, daemon=True)
        self.reader.start()
        try:
            if self.alias_layout:
                self.call(op="d370_alias_layout")
            assert self.call(op="attestation_attach")["restartPort"]
            assert self.call(op="storage_attach")["attached"]
        except BaseException:
            self.kill()
            self.reader.join(2)
            self.process.stdout.close()
            self.process.stdin.close()
            self.stack.close()
            raise
        return self

    def call(self, **command):
        self.process.stdin.write(json.dumps(command) + "\n")
        self.process.stdin.flush()
        try:
            value = self.replies.get(timeout=45)
        except Empty as error:
            raise AssertionError(("Android host reply timed out", command.get("method") or command.get("op"))) from error
        if isinstance(value, Exception):
            raise value
        if value is not None:
            return value.get("value", value)
        code = self.process.wait(20)
        if self.marker.is_file():
            marker = self.marker.read_text()
            if self.cut:
                assert code == 82 and marker.splitlines() == [self.cut, str(self.process.pid)]
            else:
                record = json.loads(marker)
                assert code == 0 and record["cutReached"] == self.old_cut.split("@")[0]
                assert record["pid"] == self.process.pid
            raise CutReached
        self.stderr.seek(0)
        raise AssertionError((command.get("method") or command.get("op"), code, self.stderr.read()[-3500:]))

    def read_replies(self):
        try:
            self.route_lines()
        except Exception as error:
            self.replies.put(error)
        finally:
            self.replies.put(None)

    def route_lines(self):
        for line in self.process.stdout:
            if not line.startswith("{"):
                continue
            value = json.loads(line)
            if "testOp" not in value:
                self.replies.put(value)

    def storage(self, method, **args):
        return self.call(op="storage_call", method=method, args=args)

    def ok(self, method, **args):
        value = self.storage(method, **args)
        assert not isinstance(value, dict) or "storageError" not in value, (method, value)
        return value

    def capture(self):
        reply = self.ok("transferRestartInspectHistory")
        assert reply["status"] == "absent_family", reply["status"]
        return reply

    def confirm(self):
        read = self.capture()
        request = dict(formatVersion=2, restartId=str(uuid.uuid4()), state="requested",
                       eligibility="shared_control_history_blocked", sourceRef=read["sourceRef"], requestedAtSec=1,
                       failedStarts=0, quarantineId=None, outcome=None)
        assert self.ok("transferRestartConfirmHistory", captureId=read["captureId"], request=json.dumps(request))
        return request

    def fences(self):
        self.ok("transferFenceCommunity")
        lease = str(uuid.uuid4())
        assert self.call(op="d370_auth_acquire", lease=lease)
        drain = self.ok("dbDrain", path=str(self.root / PERSONAL))
        exchange = self.ok("dbExchange", token=drain)
        scope = self.root / "no_backup/creation-scope"
        scope.mkdir(exist_ok=True)
        target = str(self.root / DB)
        guard = scope / (hashlib.sha256(target.encode()).hexdigest() + ".creation-record.json.lock")
        hold = self.ok("holdExclusiveLock", path=str(guard))
        self.ok("transferRestartClaim")
        return lease, drain, exchange, hold

    def release(self, leases):
        lease, drain, exchange, hold = leases
        self.ok("releaseExclusiveLock", id=hold)
        self.ok("dbRelease", token=exchange)
        self.ok("dbRelease", token=drain)
        self.call(op="d370_auth_release", lease=lease)
        self.ok("transferReleaseCommunityFence", allowSharedWork=False)

    def apply(self):
        request = load(self.root / REQUEST)
        ident = request["restartId"]
        leases = self.fences()
        manifest = self.root / QUARANTINE / ident / "manifest.json"
        if not manifest.exists():
            read = self.capture()
            assert read["sourceRef"] == request["sourceRef"]
            assert self.ok("transferRestartBeginHistory", id=ident, captureId=read["captureId"]) == "started"
        phase = self.ok("transferRestartResumeHistory", id=ident)
        if phase == "moving":
            self.ok("transferQuarantineMove", id=ident)
            self.ok("transferQuarantineRecordKeys", id=ident,
                    keys=list(b'{"formatVersion":2,"prefs":{},"secure":{}}'))
            phase = "keysRecorded"
        if phase == "keysRecorded":
            self.ok("transferQuarantineComplete", id=ident)
        request.update(state="applied", outcome="applied", quarantineId=ident)
        self.ok("transferRestartUpdateHistory", request=json.dumps(request))
        self.release(leases)

    def kill(self):
        self.killed = True
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(20)

    def __exit__(self, kind, _, __):
        try:
            if self.process.poll() is None:
                self.process.stdin.close()
            expected = -9 if self.killed else 82 if kind is CutReached and self.cut else 0
            try:
                code = self.process.wait(25)
            except subprocess.TimeoutExpired:
                self.kill()
                raise
            if kind in (None, CutReached):
                assert code == expected
        finally:
            self.reader.join(2)
            self.process.stdout.close()
            if not self.process.stdin.closed:
                self.process.stdin.close()
            self.stack.close()
        return kind is CutReached


def load(path):
    return json.loads(path.read_text())


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def seed(root, cut=False):
    root.mkdir()
    with AndroidHost(root, alias_layout=False) as host:
        assert host.call(op="allocate_sequence", scopeHash="b" * 64)["current"] == 1
    with AndroidHost(root, old_cut="pin_directory_synced" if cut else None) as host:
        host.call(method="recoverControl", args={"protocol": 2, "action": "observe"})
    assert (root / PIN).is_file()
    assert (root / CONTROL).is_file() != cut
    # The shared family came from a writer using WAL. Keep the flushed original family before closing.
    target = root / DB
    with tempfile.TemporaryDirectory(prefix="sqlite-writer-", dir=root) as tmp:
        wal = Path(tmp) / target.name
        db = sqlite3.connect(wal)
        try:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("CREATE TABLE meta (key TEXT PRIMARY KEY,value TEXT NOT NULL)")
            db.execute("INSERT INTO meta VALUES (?,?)", ("db_incarnation", str(uuid.uuid4())))
            db.commit()
            for suffix in ("", "-wal", "-shm"):
                shutil.copyfile(str(wal) + suffix, str(target) + suffix)
        finally:
            db.close()
    pref = root / PREFS
    pref.parent.mkdir()
    pref.write_text('<map><string name="fixture">preserve me</string></map>')
    with sqlite3.connect(root / PERSONAL) as db:
        db.execute("CREATE TABLE reports (name TEXT)")
        db.execute("INSERT INTO reports VALUES ('personal')")
    work = root / "no_backup/work_logs/writer.lock"
    work.parent.mkdir()
    work.write_bytes(b"")
    return root


def assert_original_or_archived(root, before, ident=None, allow_genesis_pin=False):
    archive = root / QUARANTINE / (ident or "") / "files"
    for name, expected in before.items():
        source = root / name
        moved = archive / name
        if name == PIN and allow_genesis_pin:
            assert moved.is_file() and sha(moved) == expected
            if source.exists():
                assert load(source)["audit"]
            continue
        assert source.is_file() != moved.is_file(), name
        assert sha(source if source.is_file() else moved) == expected, name


def verify(root, pid, before, personal, *, allow_genesis_pin=False):
    request = load(root / REQUEST)
    assert request["state"] == "applied"
    ident = request["restartId"]
    parent = root / QUARANTINE
    manifest = load(parent / ident / "manifest.json")
    assert (manifest["reason"], manifest["sourceRef"], manifest["state"]) == (
        "user_confirmed_shared_control_history_restart", request["sourceRef"], "complete")
    assert {p.name for p in parent.iterdir() if not p.name.startswith(".")} == {ident}
    assert_original_or_archived(root, before, ident, allow_genesis_pin=allow_genesis_pin)
    assert all(not (root / name).exists() for name in before if name != PIN or not allow_genesis_pin)
    for name, expected in personal.items():
        assert sha(root / name) == expected
    epoch = genesis(root, ident, pid)
    with AndroidHost(root) as host:
        assert host.process.pid != pid
        host.call(op="status")
        assert host.call(op="snapshot")["ledger"]["ledgerEpoch"] == epoch


def genesis(root, ident, previous_pid):
    with AndroidHost(root) as host:
        assert host.process.pid != previous_pid
        host.call(op="status")
        epoch = host.call(op="snapshot")["ledger"]["ledgerEpoch"]
    assert load(root / QUARANTINE / ident / "genesis.json")["state"] == "consumed"
    return epoch


def clone_fixture(base, root):
    # The host recreates its app-root alias in each separate clone.
    shutil.copytree(base, root, symlinks=True, ignore=shutil.ignore_patterns("os-spelling-no-backup"))


def replay(label, base, scratch, *, cut=None, old_cut=None, phase="apply"):
    with tempfile.TemporaryDirectory(prefix="v4-case-", dir=scratch) as item:
        root = Path(item) / "data"
        clone_fixture(base, root)
        before = {name: sha(root / name) for name in FILES if (root / name).is_file()}
        personal = {name: sha(root / name) for name in (PERSONAL, "no_backup/work_logs/writer.lock")}
        if phase != "request":
            with AndroidHost(root) as host:
                host.confirm()
        if phase == "genesis":
            with AndroidHost(root) as host:
                host.apply()
        with AndroidHost(root, cut=cut, old_cut=old_cut) as interrupted:
            if phase == "request":
                interrupted.confirm()
            elif phase == "genesis":
                interrupted.call(op="status")
            else:
                interrupted.apply()
            if cut or old_cut:
                raise AssertionError(("cut was not reached", label))
        request = load(root / REQUEST) if (root / REQUEST).exists() else None
        assert_original_or_archived(root, before, request["restartId"] if request else None,
                                    allow_genesis_pin=phase == "genesis")
        if request is None:
            # A confirmation in this process cannot use its own cold-start claim.
            with AndroidHost(root) as confirmer:
                request = confirmer.confirm()
        with AndroidHost(root) as resumed:
            assert resumed.process.pid != interrupted.process.pid
            if request["state"] == "requested":
                assert resumed.call(op="status")["code"] == "StorageWait"
                resumed.apply()
        verify(root, interrupted.process.pid, before, personal, allow_genesis_pin=phase == "genesis")
        if cut == "genesis_consumed":
            ident = load(root / REQUEST)["restartId"]
            (root / REQUEST).unlink()
            for suffix in ("", "-wal", "-shm", "-journal"):
                (root / f"no_backup/campaign_control_v1.db{suffix}").unlink(missing_ok=True)
            (root / PIN).unlink()
            with AndroidHost(root) as after_loss:
                after_loss.call(op="status")
                assert not after_loss.call(op="snapshot")["initialized"]
                assert load(root / QUARANTINE / ident / "genesis.json")["state"] == "consumed"
                assert not (root / "no_backup/campaign_control_v1.db").exists()
        print("PASS", label, flush=True)


def pending_and_engine_reentry(base, scratch):
    with tempfile.TemporaryDirectory(prefix="v4-pending-", dir=scratch) as item:
        root = Path(item) / "data"
        clone_fixture(base, root)
        before = {name: sha(root / name) for name in FILES}
        personal = {name: sha(root / name) for name in (PERSONAL, "no_backup/work_logs/writer.lock")}
        with AndroidHost(root) as live:
            request = live.confirm()
            for operation in (
                {"op": "status"},
                {"method": "recoverControl", "args": {"protocol": 2, "action": "observe"}},
            ):
                assert live.call(**operation)["code"] == "StorageWait"
            live.call(op="storage_detach")
            live.call(op="new_session", kind="worker", task="community-upload-periodic")
            assert live.call(op="transfer_admit_worker")["admitted"]
            assert live.call(op="status")["code"] == "StorageWait"
            live.kill()
        with AndroidHost(root) as next_process:
            (root / REQUEST).write_text("{")
            assert next_process.call(op="status")["code"] == "StorageWait"
            assert not (root / QUARANTINE / request["restartId"]).exists()
            # Restore the valid synthetic fixture to exercise startup on the same original files.
            (root / REQUEST).write_text(json.dumps(request))
            assert next_process.call(op="status")["code"] == "StorageWait"
            next_process.apply()
        verify(root, live.process.pid, before, personal)
        print("PASS pending background get and observe, engine reentry, damaged request", flush=True)


def stale_source_and_reentry(base, scratch):
    with tempfile.TemporaryDirectory(prefix="v4-stale-", dir=scratch) as item:
        root = Path(item) / "data"
        clone_fixture(base, root)
        with AndroidHost(root) as confirm:
            request = confirm.confirm()
        ident = request["restartId"]
        with AndroidHost(root) as local:
            local.fences()
            capture = local.capture()
            pref = root / PREFS
            saved = pref.read_bytes()
            pref.write_text('<map><string name="fixture">new content</string></map>')
            assert local.ok("transferRestartBeginHistory", id=ident, captureId=capture["captureId"]) == "source_changed"
            assert not (root / QUARANTINE / ident).exists()
            pref.write_bytes(saved)
            capture = local.capture()
            existing = root / REQUEST
            replacement = existing.with_name("fixture-replacement")
            replacement.write_text(json.dumps({**request, "restartId": str(uuid.uuid4())}))
            replacement.replace(existing)
            assert local.storage("transferRestartBeginHistory", id=ident, captureId=capture["captureId"]).get("storageError")
            assert not (root / QUARANTINE / ident).exists()
            existing.write_text(json.dumps(request))
            local.call(op="new_session", kind="worker", task="community-upload-periodic")
            assert not local.call(op="transfer_admit_worker")["admitted"]
            local.call(op="storage_attach")
            assert local.storage("transferRestartBeginHistory", id=ident, captureId=capture["captureId"]).get("storageError")
            local.kill()
        with AndroidHost(root) as fresh:
            fresh.apply()
        assert load(root / REQUEST)["restartId"] == ident
        print("PASS source and request replacement, blocked writer reentry, new-process retry", flush=True)


def move_conflict(base, scratch):
    with tempfile.TemporaryDirectory(prefix="v4-conflict-", dir=scratch) as item:
        root = Path(item) / "data"
        clone_fixture(base, root)
        with AndroidHost(root) as confirm:
            request = confirm.confirm()
        ident = request["restartId"]
        with AndroidHost(root, old_cut="restart_move_unit") as cut:
            cut.apply()
            raise AssertionError("move cut not reached")
        archived = root / QUARANTINE / ident / "files" / CONTROL
        digest = sha(archived)
        original = root / CONTROL
        original.write_text("synthetic collision")
        with AndroidHost(root) as resume:
            leases = resume.fences()
            assert resume.storage("transferQuarantineMove", id=ident).get("storageError")
            assert original.read_text() == "synthetic collision" and sha(archived) == digest
            resume.release(leases)
        print("PASS file collision preserves both sides after a process cut", flush=True)


DART_CUTS = (
    "secure_copy", "prefs_key_reset", "secure_key_reset",
    "activation_pin", "activation_sql", "activation_record", "bind_reply_lost",
)
DART_ACTOR = "dart_sharing_restart_v2_process_actor.dart"
COLLECTION_ACTOR = "dart_sharing_restart_v4_collection_actor.dart"
DART_TEST_NAME = "actual restart startup and activation actor"
DART_TIMEOUT = 240


def dart_environment(scratch=None):
    env = dict(os.environ)
    for key in ("JAVA_TOOL_OPTIONS", "SR_RECOVERY_DATA_ROOT", "SR_V4_DART_CUT",
                "SR_V4_DART_ROOT", "SR_V4_HISTORICAL_SCREEN"):
        env.pop(key, None)
    # Flutter's native asset hooks track TMPDIR. Keep the caller's temporary
    # directory, including on CI, and use SR_V4_DART_ROOT only for app data.
    env["SR_CONTROL_RECOVERY_HOST"] = str(ARTIFACT / "campaign-recovery-host")
    if scratch is not None:
        home = Path(env.get("HOME", ".")).resolve()
        if (home / ".flutter_settings").is_file():
            # Flutter gives the old home file priority over XDG_CONFIG_HOME.
            env.setdefault("PUB_CACHE", str(home / ".pub-cache"))
            isolated_home = scratch / "flutter-home"
            isolated_home.mkdir()
            env["HOME"] = str(isolated_home)
    return env


def dart_asset_environment(env, parent):
    assets = Path(tempfile.mkdtemp(prefix="flutter-assets-", dir=parent))
    (assets / "settings").write_text(json.dumps({"build-dir": str(assets.relative_to(ROOT) / "build")}))
    return {**env, "XDG_CONFIG_HOME": str(assets)}


@contextmanager
def dart_startup_lock():
    with (ROOT / ".agent-runs/v4-flutter-startup.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def dart_command(flutter, actor, *reporter):
    return [flutter, "test", "--no-pub", *reporter,
            str(ROOT / "test/native/android_campaign_host" / actor)]


def prepare_dart(flutter, env, scratch):
    # Without an app data root, the actor is skipped after Flutter has built
    # the bundle and native assets. Do this before submitting any replay.
    started = time.monotonic()
    with dart_startup_lock():
        run = subprocess.run(dart_command(flutter, DART_ACTOR, "--reporter", "expanded"), cwd=ROOT,
                             env=dart_asset_environment(env, scratch), text=True, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=DART_TIMEOUT)
    if run.returncode:
        raise RuntimeError(f"Flutter asset preflight failed\n{run.stdout[-4500:]}")
    print(f"Flutter asset preflight: {time.monotonic() - started:.1f}s", flush=True)


def run_dart_cut(flutter, env):
    command = dart_command(flutter, DART_ACTOR, "--machine")
    ready = Event()
    output = []

    def read_events(stream):
        try:
            for line in stream:
                output.append(line)
                if not ready.is_set() and '"testStart"' in line and DART_TEST_NAME in line:
                    ready.set()
        finally:
            ready.set()

    with ExitStack() as stack:
        # Flutter writes a shared unit-test manifest even with private native
        # bundles. Wait until the isolate has loaded its manifest before the
        # peer prepares its own. The active actors use distinct libraries.
        stack.enter_context(dart_startup_lock())
        deadline = time.monotonic() + DART_TIMEOUT
        process = subprocess.Popen(command, cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        reader = Thread(target=read_events, args=(process.stdout,), daemon=True)
        reader.start()
        try:
            if not ready.wait(max(0, deadline - time.monotonic())):
                raise subprocess.TimeoutExpired(command, DART_TIMEOUT)
            stack.close()
            process.wait(timeout=max(0, deadline - time.monotonic()))
        except BaseException:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            raise
        finally:
            reader.join()
            process.stdout.close()
    return subprocess.CompletedProcess(command, process.returncode, "".join(output))


def dart_phase(root, cut, flutter, environment, *, collect=False):
    env = dict(environment)
    if cut:
        env["SR_V4_DART_CUT"] = cut
    env["SR_V4_DART_ROOT"] = str(root)
    if collect:
        with dart_startup_lock():
            run = subprocess.run(dart_command(flutter, COLLECTION_ACTOR, "--reporter", "expanded"),
                                 cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, timeout=DART_TIMEOUT)
    else:
        run = run_dart_cut(flutter, dart_asset_environment(env, root.parent))
    if not cut:
        assert run.returncode == 0, run.stdout[-4500:]
        if collect:
            observations = [line for line in run.stdout.splitlines() if line.startswith("V4_COLLECTOR:")]
            assert len(observations) == 1
            print(observations[0], flush=True)
        return load(root / "dart-result.json")
    marker = root / "dart-cut.json"
    assert run.returncode != 0 and marker.is_file(), run.stdout[-4500:]
    result = load(marker)
    assert result["point"] == cut and not Path(f"/proc/{result['pid']}").exists()
    native = Path(f"/proc/{result['nativePid']}/stat")
    until = time.monotonic() + 25
    while native.exists():
        try:
            if native.read_text().split(") ", 1)[1].startswith("Z "):
                break
        except FileNotFoundError:
            break
        assert time.monotonic() < until, "old native host still alive after Flutter died"
        time.sleep(0.05)
    assert not (root / "dart-result.json").exists()
    return result


def dart_fixture(base, root):
    clone_fixture(base, root)
    for name in (DB, DB + "-shm", DB + "-wal"):
        (root / name).unlink(missing_ok=True)
    with sqlite3.connect(root / PERSONAL) as personal:
        personal.execute("CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    (root / "fixture-prefs.json").write_text('{"flutter.sharing_selected_v1":true,"flutter.fixture_private":"personal"}')
    writer_values = load(SECURE_WRITER_FIXTURE)
    assert writer_values.keys() == set(SHARED_SECURE_KEYS)
    (root / "fixture-secure.json").write_text(json.dumps({
        **writer_values, "private-fixture": "personal",
    }))


def dart_replay(cut, base, scratch, flutter, environment):
    with tempfile.TemporaryDirectory(prefix="v4-dart-cut-", dir=scratch) as item:
        root = Path(item) / "data"
        dart_fixture(base, root)
        personal_digest = sha(root / PERSONAL)
        prefs = root / "fixture-prefs.json"
        secure = root / "fixture-secure.json"
        original_secure = load(secure)
        before = {name: sha(root / name) for name in (CONTROL, PIN, PREFS)}
        with AndroidHost(root) as setup:
            request = setup.confirm()
        result = dart_phase(root, cut, flutter, environment)
        try:
            applied = dart_phase(root, None, flutter, environment)
        except AssertionError as error:
            raise AssertionError(f"{cut}: failed on the first cold start\n{error}") from error
        assert applied["pid"] != result["pid"]
        for name in ("creationOperationId", "dbUuid", "ledgerEpoch"):
            if result.get(name) is not None:
                assert applied[name] == result[name]
        again = dart_phase(root, None, flutter, environment)
        assert applied["pid"] != again["pid"]
        for name in ("ledgerEpoch", "creationOperationId", "dbUuid"):
            assert applied[name] == again[name]
        ident = request["restartId"]
        assert load(root / REQUEST)["restartId"] == ident
        assert load(root / QUARANTINE / ident / "genesis.json")["state"] == "consumed"
        assert_original_or_archived(root, before, ident, allow_genesis_pin=True)
        assert sha(root / PERSONAL) == personal_digest
        assert load(prefs) == {"flutter.fixture_private": "personal"}
        assert load(secure) == {
            "private-fixture": "personal",
            **{
                f"sr_transfer_quarantine_v1:{ident}:{key}": original_secure[key]
                for key in SHARED_SECURE_KEYS
            },
        }
        print("PASS", cut, flush=True)


def collect_after_restart(base, scratch, flutter, environment):
    root = scratch / "restarted-collector"
    dart_fixture(base, root)
    before = sha(root / PERSONAL)
    with AndroidHost(root) as setup:
        request = setup.confirm()
    dart_phase(root, None, flutter, environment, collect=True)
    marker = load(root / REQUEST)
    ident = marker["restartId"]
    assert ident == request["restartId"] and marker["state"] == "applied"
    assert load(root / QUARANTINE / ident / "genesis.json")["state"] == "consumed"
    assert sha(root / PERSONAL) == before


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--match", default="", help="Only run cases whose name contains this text")
    parser.add_argument("--lane", choices=("native", "dart", "all"), default="native")
    parser.add_argument("--flutter", default="flutter")
    parser.add_argument("--collection", action="store_true", help="Collect after a real V4 restart and first bind")
    options = parser.parse_args()
    home = ROOT / ".agent-runs"
    home.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="v4-process-cuts-", dir=home) as temp:
        scratch = Path(temp)
        baseline = seed(scratch / "old-planned")
        if options.collection:
            collect_after_restart(baseline, scratch, options.flutter, dart_environment())
            return
        dart_cuts = [point for point in DART_CUTS
                     if options.lane != "native" and options.match in point]
        if dart_cuts:
            environment = dart_environment(scratch)
            prepare_dart(options.flutter, environment, scratch)
        before_plan = seed(scratch / "old-pin", cut=True) if options.lane != "dart" else baseline
        scenarios = [
            ("old pin before plan", before_plan, {}),
            *[(point, baseline, {"cut": point, "phase": "request"}) for point in (
                "request_written", "request_file_synced", "request_moved", "request_directory_synced",
            )],
            ("confirmation reply lost", baseline, {"old_cut": "restart_after_transferRestartConfirmHistory", "phase": "request"}),
            *[(point, baseline, {"old_cut": f"restart_begin_{point}"}) for point in ("hashed", "staged", "manifestWritten", "committed")],
            ("manifest directory synced", baseline, {"cut": "manifest_directory_synced"}),
            *[(f"move {name}", baseline, {"old_cut": f"restart_move_unit@{index}"})
                for index, name in enumerate(FILES, 1)],
            *[(point, baseline, {"cut": point}) for point in (
                "keys_file_synced", "keys_renamed", "keys_directory_synced", "keys_recorded",
            )],
            ("complete before applied", baseline, {"old_cut": "restart_after_transferQuarantineComplete"}),
            ("genesis started", baseline, {"cut": "genesis_started", "phase": "genesis"}),
            ("partial SQLite genesis", baseline, {"old_cut": "table_control", "phase": "genesis"}),
            ("genesis pin", baseline, {"old_cut": "pin_directory_synced", "phase": "genesis"}),
            ("genesis consumed", baseline, {"cut": "genesis_consumed", "phase": "genesis"}),
        ]
        with ThreadPoolExecutor(max_workers=4 if options.lane == "native" else 2) as pool:
            pending = [pool.submit(replay, label, source, scratch, **args) for label, source, args in scenarios
                       if options.lane != "dart" and options.match in label]
            pending += [pool.submit(case, baseline, scratch)
                        for case in (pending_and_engine_reentry, stale_source_and_reentry, move_conflict)
                        if options.lane != "dart" and options.match in case.__name__]
            pending += [pool.submit(dart_replay, point, baseline, scratch, options.flutter, environment)
                        for point in dart_cuts]
            assert pending
            for result in pending:
                result.result()


if __name__ == "__main__":
    main()
