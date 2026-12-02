#!/usr/bin/env python3
"""Replay historical Android/Dart persistence against a pinned target checkout."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
from threading import Lock
import tarfile
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
BASELINE = "afac3a16c1be17323a81c808e38f98e18582b5c6"
KOTLIN_TEST = Path("packages/community_attestation/android/src/test/kotlin/com/fentanest/community_attestation")
ANDROID = Path("packages/community_attestation/android")
MAIN_CLASS = "com.fentanest.community_attestation.D251Main"

# The historical source tags precede the corresponding production VERSION commits.
WRITERS = {
    "v2.7.6": ("53a416b532659391fd31bcd8b17710563625a243", "2.7.6", 233),
    "v2.7.7": ("955c87c6ace40add42081085aa6f7479eddc1f80", "2.7.7", 237),
    "v2.7.8": ("8cde1fc922f759eb8ac0b7b988c49408a7430ec3", "2.7.8", 239),
    "v2.7.9": ("5e758c47a03eb8ba5b04e68cb70bcff76e7fd64a", "2.7.9", 264),
    "v2.7.10": ("f5e2296f4dbff9eb5e7e827f7e7416988e889651", "2.7.10", 286),
    "vc284": ("3b1faf8f3c2be4c5cb3b55224689a08ab1d2dde3", "2.7.9", 284),
    "v2.7.11": ("f734c9223c9bca6dd469c2a88903e08efd8f1dca", "2.7.11", 290),
    "v2.7.12": ("e583dfffc024dfe556aefb250e4f2d5d9183a203", "2.7.12", 297),
    "v2.7.13": ("c31396e17841b3a9f2a763e4e5fdfac0ea5ecf88", "2.7.13", 301),
}
PIN_HASHES = {
    "v2.7.9": "755eb70d",
    "v2.7.10": "1d15cdbb",
    "vc284": "36664680",
}
CASES = {
    "v279-loss-before": [("v2.7.9", "register"), ("v2.7.9", "lose-unbound"), ("v2.7.9", "observe")],
    "v279-loss-after": [("v2.7.9", "register"), ("v2.7.9", "login-after"),
                        ("v2.7.9", "lose-unbound"), ("v2.7.9", "observe")],
    "v279-loss-exception": [("v2.7.9", "register"), ("v2.7.9", "login-exception"),
                            ("v2.7.9", "lose-unbound"), ("v2.7.9", "observe")],
    "v279-before": [("v2.7.9", "register"), ("v2.7.9", "observe")],
    "v279-after": [("v2.7.9", "register"), ("v2.7.9", "login-after"), ("v2.7.9", "observe")],
    "v279-exception-observe": [("v2.7.9", "register"), ("v2.7.9", "login-exception"), ("v2.7.9", "observe")],
    "v2710-shared-collect": [("v2.7.10", "dart:shared-collect")],
    "v2710-shared-rebuild": [("v2.7.10", "dart:rebuild")],
    "v2710-personal-sync": [("v2.7.10", "dart:sync")],
    "v2710-schedule": [("v2.7.10", "dart:schedule")],
    "v2710-d370-gap": [("v2.7.10", "dart:rating"), ("v2.7.10", "age14"),
                       ("v2.7.10", "inventory"), ("v2.7.10", "get")],
    "v2710-crash": [("v2.7.10", "crash-before-pin")],
    "v2710-before": [("v2.7.10", "register-app"), ("v2.7.10", "get-observe")],
    "v2710-after": [("v2.7.10", "register-app"), ("v2.7.10", "dart:login"), ("v2.7.10", "get-observe")],
    "v2710-exception": [("v2.7.10", "register-app"), ("v2.7.10", "login-exception"), ("v2.7.10", "get-observe")],
    "vc284-gap-pin": [("vc284", "register"), ("vc284", "dart:schedule"),
                       ("vc284", "age14"), ("vc284", "observe")],
    "vc284-pin": [("vc284", "register"), ("vc284", "dart:schedule"), ("vc284", "get-observe")],
    "v2711-unpinned": [("v2.7.10", "dart:sync"), ("v2.7.11", "dart:sync-rating")],
    "v2711-retained-pin": [("v2.7.10", "register-app"), ("v2.7.10", "dart:login"),
                            ("v2.7.10", "get-observe"), ("v2.7.11", "dart:sync-rating")],
    "v2712-unreceipted-gap": [("v2.7.12", "dart:rating"), ("v2.7.12", "age14")],
    "v2713-age13": [("v2.7.11", "dart:sync-rating"), ("v2.7.13", "age13")],

    "v2713-personal-skip": [("v2.7.13", "dart:personal-skip")],
}
for label in WRITERS:
    if label == "vc284" or label == "v2.7.13":
        continue
    CASES[f"{label}-rating"] = [(label, "dart:rating")]
    CASES[f"{label}-rating-cleanup"] = [(label, "dart:rating"), ("v2.7.13", "age14")]

ORDERS = ("get-first", "observe-first", "port-first", "product-auth", "product-gateway")


def command(args, cwd, env=None, timeout=900, expected_exit=0):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    if result.returncode != expected_exit:
        display = args
        if "-cp" in args:
            i = args.index("-cp")
            display = [*args[:i], *args[i + 2:]]
        raise RuntimeError(f"{shlex.join(map(str, display))} exited {result.returncode}\n"
                           + result.stdout[-12_000:] + result.stderr[-12_000:])
    return result.stdout


def digest(file):
    with file.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def read_json(path):
    return json.loads(path.read_text()) if path.is_file() else None


def metadata(install):
    root = install / "no_backup"
    pin = read_json(root / "native_origin_audit_v1.json")
    plan = read_json(root / "campaign_control_recovery_v1.json")
    state = read_json(root / "work_logs/state.json")
    records = sorted((root / "work_logs").glob("*.jsonl"))
    log_rows = Counter()
    for path in records:
        with path.open() as data:
            for line in data:
                row = json.loads(line)
                wire = row["row"]
                log_rows[(row["record_version"], row["owner"], wire["category"],
                          wire["stage"], wire["result_code"], wire["app_version"])] += 1
    records = {}
    scope = root / "creation-scope"
    for path in sorted(scope.glob("*.json")):
        value = read_json(path)
        records[path.name] = {key: value.get(key) for key in
                              ("creationOperationId", "dbUuid", "phase", "creationKind")}
    return {
        "install_id": (root / "community_install.id").read_text()
        if (root / "community_install.id").is_file() else None,
        "pin": pin,
        "plan": plan,
        "catalogSha256": pin["audit"]["catalogSha256"] if pin else None,
        "store_generation": state["store_generation"] if state else None,
        "stream_gaps": {key: stream.get("gaps") for key, stream in state["streams"].items()} if state else {},
        "cleanup_provenance": state.get("cleanup_provenance") if state else None,
        "creation_scope": records,
        "worklog_rows": [
            {"record_version": record_version, "owner": owner, "category": category,
             "stage": stage, "result": result, "version": version, "count": count}
            for (record_version, owner, category, stage, result, version), count in sorted(log_rows.items())
        ],
    }


def inventory(install):
    return [{"path": path.relative_to(install).as_posix(), "bytes": path.stat().st_size,
             "sha256": digest(path)}
            for path in sorted(install.rglob("*")) if path.is_file()]


class Harness:
    def __init__(self, args, scratch):
        self.args = args
        self.scratch = scratch
        self.java = args.java_home / "bin/java"
        self.flutter = args.flutter_sdk / "bin/flutter"
        self.dart_locks = {label: Lock() for label in (*WRITERS, "target")}
        self.env = os.environ | {"JAVA_HOME": str(args.java_home), "TZ": "UTC"}
        for key in ("JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS"):
            self.env.pop(key, None)

    def build(self, label, repository, version, app_work=False):
        checkout = self.scratch / label
        checkout.mkdir()
        sha, name, code = version
        print(f"Build {label} {sha}", file=sys.stderr, flush=True)
        with subprocess.Popen(["git", "archive", sha], cwd=repository, stdout=subprocess.PIPE) as archive:
            with tarfile.open(fileobj=archive.stdout, mode="r|") as tree:
                tree.extractall(checkout, filter="data")
            if archive.wait() != 0:
                raise RuntimeError(f"git archive failed for {label}")
        test_path = checkout / KOTLIN_TEST / "D251Host.kt"
        if test_path.exists():
            raise RuntimeError(f"Host source already exists in {label}")
        shutil.copy2(HERE / "D251Host.kt", test_path)
        for source_name, dest_name in (
            ("producer_driver.dart", "d251_producer_test.dart"),
            ("rating_driver.dart", "d251_rating_test.dart"),
        ):
            shutil.copy2(HERE / source_name, checkout / "test" / dest_name)
        if label in {"target", "v2.7.10"}:
            shutil.copy2(HERE / "D251Target.kt", test_path.with_name("D251Target.kt"))
        if label == "target":
            shutil.copy2(HERE / "product_driver.dart", checkout / "test/d251_product_test.dart")
        temp = checkout / "jvm"
        temp.mkdir()
        env = self.env | {"TMPDIR": str(temp), "JAVA_TOOL_OPTIONS": f"-Djava.io.tmpdir={temp}"}
        command([self.flutter, "pub", "get", "--offline", "--enforce-lockfile"], checkout, env)
        android = checkout / "android"
        with (android / "local.properties").open("a") as properties:
            properties.write(f"\nsdk.dir={self.args.android_sdk}\nflutter.sdk={self.args.flutter_sdk}\n"
                             f"flutter.versionName={name}\nflutter.versionCode={code}\n")
        for path in ("gradlew", "gradle/wrapper/gradle-wrapper.jar"):
            if not (android / path).is_file():
                shutil.copy2(self.args.flutter_sdk / "bin/cache/artifacts/gradle_wrapper" / path, android / path)
        classpath = checkout / "classpath"
        gradle = ["bash", android / "gradlew", "-p", android, "-I", HERE / "export.gradle",
                  "--offline", "--no-daemon", "--console=plain", "--max-workers=2", "--build-cache",
                  "-Pkotlin.compiler.execution.strategy=in-process",
                  f"-Dorg.gradle.jvmargs=-Xmx3g -Djava.io.tmpdir={temp}"]
        tasks = [f"-Dd251.classpath={classpath}", ":community_attestation:exportD251Classpath"]
        if app_work:
            app_test = android / "app/src/test/kotlin/com/fentanest/mysafetyreport/D251AppWork.kt"
            shutil.copy2(HERE / "D251AppWork.kt", app_test)
            tasks.extend([f"-Dd251.appClasspath={checkout / 'app-classpath'}", ":app:exportD251Classpath",
                          "-x", ":app:compileFlutterBuildDebug", "-x", ":app:mergeDebugAssets"])
        command(gradle + tasks, checkout, env)
        print(f"Built {label}", file=sys.stderr, flush=True)
        # Gradle's test worker receives these modules as additional runtime
        # classes. A direct JVM launch needs the class directories explicitly.
        classes = [
            checkout / "build" / module / path
            for module in ("community_attestation", "app_file_storage")
            for path in ("tmp/kotlin-classes/debug", "intermediates/javac/debug/compileDebugJavaWithJavac/classes")
        ]
        runtime = os.pathsep.join([*(str(path) for path in classes), classpath.read_text()])
        return checkout, runtime, name, str(code)

    def launch(self, build, install, mode, tmp):
        checkout, classpath, version, code = build
        args = [str(self.java), f"-Djava.io.tmpdir={tmp}", "-Duser.timezone=UTC",
                "--add-opens=java.base/java.io=ALL-UNNAMED", "-XX:ActiveProcessorCount=2",
                "-XX:TieredStopAtLevel=1", "-Xmx768m"]
        return args + ["-cp", classpath, MAIN_CLASS, str(install), mode, version, code], checkout / ANDROID

    def native(self, build, install, mode):
        with tempfile.TemporaryDirectory(prefix="native-", dir=self.scratch) as tmp:
            args, cwd = self.launch(build, install, mode, tmp)
            if mode == "register-app":
                checkout = build[0]
                app_classes = [
                    checkout / "build/app" / path
                    for path in ("tmp/kotlin-classes/debug", "tmp/kotlin-classes/debugUnitTest",
                                 "intermediates/javac/debug/compileDebugJavaWithJavac/classes")
                ]
                # Use the library test APK resources, including WorkManager's
                # booleans, with the same dependency classes used by the writer.
                classpath = os.pathsep.join([*(str(path) for path in app_classes), build[1],
                                             (checkout / "app-classpath").read_text()])
                args = [*args[:args.index("-cp") + 1], classpath,
                        "com.fentanest.mysafetyreport.D251AppWorkMain", str(install)]
            output = command(args, cwd, self.env | {"TMPDIR": tmp}, timeout=90,
                             expected_exit=86 if mode == "crash-before-pin" else 0)
            return json.loads(output)

    def dart(self, build, install, mode):
        with tempfile.TemporaryDirectory(prefix="dart-", dir=self.scratch) as tmp:
            product = mode in {"product-auth", "product-gateway"}
            bridge, cwd = self.launch(build, install, "product-bridge" if product else "bridge", tmp)
            env = self.env | {"TMPDIR": str(build[0] / "jvm"), "D251_NATIVE_CWD": str(cwd),
                              "D251_BRIDGE": json.dumps(bridge), "D251_INSTALL": str(install),
                              "D251_PRODUCER": mode}
            test_name = "product" if product else "rating" if mode == "rating" else "producer"
            test = f"test/d251_{test_name}_test.dart"
            output = command([self.flutter, "test", "--no-pub", "--reporter=expanded", test],
                             build[0], env, timeout=300)
            if product:
                records = [line.split("D251_RESULT:", 1)[1] for line in output.splitlines()
                           if line.startswith(("D251_RESULT:", "Shell: D251_RESULT:"))]
                if len(records) != 1:
                    raise RuntimeError(f"Expected one product result from {mode}: {output}")
                return json.loads(records[0])
            return {"producer": mode}

    def scenario(self, name, sequence, builds):
        print(f"Replay {name}", file=sys.stderr, flush=True)
        folder = self.scratch / name
        folder.mkdir()
        original = folder / "original"
        original.mkdir()
        writers = []
        for label, action in sequence:
            if action.startswith("dart:"):
                with self.dart_locks[label]:
                    reply = self.dart(builds[label], original, action.split(":")[1])
            else:
                reply = self.native(builds[label], original, action)
            if action == "lose-unbound":
                family = original / "no_backup"
                lost = [path for path in family.glob("campaign_control_v1.db*") if path.is_file()]
                assert any(path.name == "campaign_control_v1.db" for path in lost)
                reply["lostFamily"] = [{"path": path.name, "bytes": path.stat().st_size,
                                        "sha256": digest(path)} for path in sorted(lost)]
                for path in lost:
                    path.unlink()
            current = metadata(original)
            if action in ("observe", "get-observe") and label in PIN_HASHES:
                assert (current["catalogSha256"] or "").startswith(PIN_HASHES[label]), (name, reply, current)
                assert current["plan"]["origin"] == "none" and current["plan"]["phase"] == "planned", (name, current)
            written = inventory(original)
            if label == "v2.7.13" and action == "age14":
                previous = writers[-1]
                assert current["install_id"] == previous["metadata"]["install_id"]
                assert current["store_generation"] == previous["metadata"]["store_generation"]
                receipts = current["cleanup_provenance"]
                assert receipts
                files_by_name = {item["path"]: item for item in previous["files"]}
                for receipt in receipts:
                    removed = files_by_name[f"no_backup/work_logs/{receipt['file_name']}"]
                    assert receipt["sha256"] == removed["sha256"]
                    assert receipt["byte_length"] == removed["bytes"]
            writers.append({"writer": label, "action": action, "reply": reply,
                            "metadata": current, "files": written})
        files = inventory(original)
        snapshot = folder / "snapshot"
        original.rename(snapshot)

        def restore():
            if original.exists():
                shutil.rmtree(original)
            shutil.copytree(snapshot, original)
            assert inventory(original) == files

        restore()
        reads = self.native(builds["target"], original, "inventory")
        measured = {}
        for order in ORDERS:
            restore()
            try:
                if order.startswith("product-"):
                    with self.dart_locks["target"]:
                        entry = self.dart(builds["target"], original, order)
                else:
                    entry = self.native(builds["target"], original, order)
                trial = {"firstProcess": entry, "afterFirstProcess": metadata(original)}
                if order == "observe-first":
                    trial["postObserveGet"] = self.native(builds["target"], original, "get-first")
                    trial["afterPostObserveGet"] = metadata(original)
                trial["restartedProcess"] = self.native(builds["target"], original, "restart")
                trial["afterRestart"] = metadata(original)
                measured[order] = trial
            except (RuntimeError, subprocess.TimeoutExpired) as failure:
                print(f"Failed {name}/{order}: {failure}", file=sys.stderr, flush=True)
                measured[order] = {"error": str(failure)}
        assert inventory(snapshot) == files
        first_get = measured["get-first"].get("firstProcess", {}).get("steps", [])
        # The existing product readers reproduce the preconditions in a separate
        # process. On the baseline, a successful open of an absent family after
        # freshGenesis=false is only reachable through the D370 fallback.
        reads["baselineD370OpenInferred"] = (
            reads["probe"] == "NEEDS_SOURCE" and not reads["freshGenesis"]
            and not any(row["path"].startswith("no_backup/campaign_control_v1.db") for row in files)
            and bool(first_get) and first_get[0]["result"].get("code") == "HEALTHY"
        ) if getattr(self.args, "target_sha", BASELINE) == BASELINE else None
        return {"scenario": name, "writers": writers, "originalFiles": files,
                "originalMetadata": metadata(snapshot), "initialReads": reads, "orders": measured}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target-repo", type=Path, default=ROOT)
    parser.add_argument("--target-ref", default=BASELINE)
    parser.add_argument("--output", type=Path, help="write JSON to this path (default stdout)")
    parser.add_argument("--only", action="append", choices=CASES, help="run a selected scenario; repeatable")
    parser.add_argument("--flutter-sdk", type=Path,
                        default=Path(os.getenv("FLUTTER_ROOT") or
                                     Path(shutil.which("flutter") or "/bin/flutter").resolve().parents[1]))
    parser.add_argument("--android-sdk", type=Path,
                        default=Path(os.getenv("ANDROID_HOME", os.getenv("ANDROID_SDK_ROOT", Path.home() / "Android/Sdk"))))
    parser.add_argument("--java-home", type=Path,
                        default=Path(os.getenv("JAVA_HOME", Path(shutil.which("java") or "/bin/java").resolve().parents[1])))
    args = parser.parse_args()
    args.target_repo = args.target_repo.resolve()
    target = command(["git", "rev-parse", "--verify", args.target_ref + "^{commit}"],
                     args.target_repo).strip()
    args.target_sha = target
    version = command(["git", "show", f"{target}:VERSION"], args.target_repo).strip()
    name, code = version.split("+")
    cases = {name: CASES[name] for name in (args.only or CASES)}
    selected = {label for sequence in cases.values() for label, _ in sequence}
    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix=".d251-", dir=ROOT) as workspace:
        harness = Harness(args, Path(workspace))
        builds = {"target": harness.build("target", args.target_repo, (target, name, int(code)))}
        build_errors = {}
        for label, writer in WRITERS.items():
            if label not in selected:
                continue
            try:
                app_work = any((label, "register-app") in steps for steps in cases.values())
                builds[label] = harness.build(label, ROOT, writer, app_work=app_work)
            except (RuntimeError, subprocess.TimeoutExpired) as failure:
                print(f"Failed build {label}: {failure}", file=sys.stderr, flush=True)
                build_errors[label] = str(failure)
        with ThreadPoolExecutor(max_workers=2) as executor:
            futures = {name: executor.submit(harness.scenario, name, sequence, builds)
                       for name, sequence in cases.items()
                       if all(label in builds for label, _ in sequence)}
            results = []
            for name, sequence in cases.items():
                if name not in futures:
                    missing = sorted({label for label, _ in sequence if label not in builds})
                    results.append({"scenario": name, "error": f"writer build failed: {', '.join(missing)}"})
                    continue
                try:
                    results.append(futures[name].result())
                except (AssertionError, RuntimeError, subprocess.TimeoutExpired) as failure:
                    print(f"Failed {name}: {failure}", file=sys.stderr, flush=True)
                    results.append({"scenario": name, "error": str(failure)})
    result = json.dumps({"target": target, "writers": WRITERS, "elapsedSeconds": round(time.monotonic() - start, 2),
                         "buildErrors": build_errors, "scenarios": results}, ensure_ascii=False, indent=2) + "\n"
    if args.output:
        args.output.write_text(result)
    else:
        sys.stdout.write(result)
    return int(any("error" in scenario or any("error" in order for order in scenario.get("orders", {}).values())
                   for scenario in results))


if __name__ == "__main__":
    sys.exit(main())
