"""Compare a pinned baseline and the V4 candidate on copies of one writer snapshot."""

import argparse
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile

from test_sharing_restart_v2_process_cuts import PERSONAL, QUARANTINE, REQUEST, ROOT, clone_fixture, load, sha

ACTOR = Path("test/native/android_campaign_host/dart_sharing_restart_v2_process_actor.dart")
HOST = Path(".agent-runs/control-recovery-host/campaign-recovery-host")


def inventory(root):
    return {p.relative_to(root): sha(p) for p in root.rglob("*") if not p.is_symlink() and p.is_file()}


def run(repo, data, flutter, screen, *, expect_obligation_refused=False):
    env = os.environ.copy()
    for key in ("JAVA_TOOL_OPTIONS", "SR_V4_HISTORICAL_SCREEN", "SR_V4_DART_CUT"):
        env.pop(key, None)
    # The Linux Flutter engine reaches the desktop system temporary path.
    # Its files must still live within the Android OWNER host's private roots.
    cache = data / "no_backup/dart-cache"
    cache.mkdir(exist_ok=True)
    env.update(SR_CONTROL_RECOVERY_HOST=str(repo / HOST), SR_V4_DART_ROOT=str(data), TMPDIR=str(cache))
    if screen:
        env["SR_V4_HISTORICAL_SCREEN"] = screen
    result = subprocess.run([flutter, "test", "--no-pub", "--reporter", "expanded", str(ACTOR)],
                            cwd=repo, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            timeout=360)
    if expect_obligation_refused:
        assert result.returncode != 0 and all(marker in result.stdout for marker in (
            "SharingRestartStepFailure(sharing_restart_step_failed)",
            "shared_history_restart",
            "transferRestartInspectHistory",
            "transferRestartUpdateHistory",
        )), result.stdout[-6000:]
        assert "transferRestartBeginHistory" not in result.stdout
        return
    assert result.returncode == 0, f"{screen or 'cold open'}\n{result.stdout[-6000:]}"
    return load(data / ("historical-screen.json" if screen else "dart-result.json"))


def secure_fixture():
    session = {
        "v": 1, "user_id": "0f8fad5b-d9cb-469f-a165-70867728950e",
        "login_instance": "331b1331-7604-4b8b-bb43-d3a211dd3204",
        "access_token": "fixture-access", "refresh_token": "fixture-refresh",
        "expires_at": 1893456000, "display_name": "fixture", "has_email": False,
        "connected_at": "2026-11-01T00:00:00.000Z", "state": "active",
    }
    connection = {
        "v": 1, "connection_id": "c64ef7f1-9ad3-4cb4-9c34-ff92339aa629",
        "dataset_key": "d" * 64, "connection_secret": "fixture-connection",
        "project_namespace": "c" * 16, "writer_epoch": 7,
    }
    return {
        "private-fixture": "personal", "community_session_v1": json.dumps(session),
        "community_connection_v1": json.dumps(connection),
        "community_consumed_callback_v1": "e" * 64,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--snapshot", required=True, type=Path)
    parser.add_argument("--baseline", required=True, type=Path)
    parser.add_argument("--flutter", required=True)
    options = parser.parse_args()
    baseline = options.baseline.resolve(strict=True)
    original = options.snapshot.resolve(strict=True)
    _sha = "afac3a16c1be17323a81c808e38f98e18582b5c6"
    assert subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=baseline, text=True).strip() == _sha
    expected = inventory(original)
    assert expected
    actor = baseline / ACTOR
    assert not actor.exists(), "baseline actor path already exists"
    shutil.copyfile(ROOT / ACTOR, actor)
    try:
        with tempfile.TemporaryDirectory(prefix="d251-historical-screen-", dir=ROOT / ".agent-runs") as temp:
            clones = {name: Path(temp) / name for name in ("baseline", "candidate")}
            for clone in clones.values():
                clone_fixture(original, clone)
                assert inventory(clone) == expected
                # The writer harness archives the native writer's data. Give
                # both builds the same empty personal and Flutter key stores.
                personal = clone / PERSONAL
                personal.parent.mkdir(exist_ok=True)
                assert not personal.exists()
                with sqlite3.connect(personal) as db:
                    db.execute("CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                (clone / "fixture-prefs.json").write_text('{"flutter.fixture_private":"personal"}')
                (clone / "fixture-secure.json").write_text(json.dumps(secure_fixture()))
            print("baseline", json.dumps(run(baseline, clones["baseline"], options.flutter, "baseline")), flush=True)
            data = clones["candidate"]
            print("candidate", json.dumps(run(ROOT, data, options.flutter, "candidate")), flush=True)
            request = load(data / REQUEST)
            assert request["formatVersion"] == 2
            secure_file = data / "fixture-secure.json"
            good_secure = secure_file.read_bytes()
            secure = secure_fixture()
            secure["community_connection_v1"] = '{"v":1}'
            secure_file.write_text(json.dumps(secure))
            run(ROOT, data, options.flutter, None, expect_obligation_refused=True)
            assert load(data / REQUEST)["restartId"] == request["restartId"]
            assert load(data / REQUEST)["state"] == "requested"
            assert load(data / REQUEST)["failedStarts"] == 1
            assert not (data / QUARANTINE / request["restartId"]).exists()
            assert load(secure_file) == secure
            print("malformed connection: same requested ID, no move, secure bytes retained", flush=True)
            secure_file.write_bytes(good_secure)
            first = run(ROOT, data, options.flutter, None)
            second = run(ROOT, data, options.flutter, None)
            for field in ("ledgerEpoch", "dbUuid", "creationOperationId"):
                assert first[field] == second[field]
            assert first["pid"] != second["pid"]
            assert load(data / REQUEST)["state"] == "applied"
            assert load(data / QUARANTINE / request["restartId"] / "genesis.json")["state"] == "consumed"
            assert inventory(original) == expected
            print("candidate cold first bind and reopen: Ready, identical binding, original unchanged", flush=True)
    finally:
        actor.unlink()


if __name__ == "__main__":
    main()
