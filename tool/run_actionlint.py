#!/usr/bin/env python3
"""Install and run the pinned actionlint without changing system-wide tools.

The binary is downloaded once into `.agent-runs/actionlint/` (ignored by Git),
after its release archive matches the SHA-256 recorded in
`tool/config/actionlint.json`. Every run verifies that digest before reusing
the cached copy, so a tampered or half-written download is never executed.
"""

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONFIG_PATH = ROOT / "tool/config/actionlint.json"
CACHE_ROOT = ROOT / ".agent-runs/actionlint"
CONFIG_CACHE = CACHE_ROOT / "config"
WORKFLOW_DIR = ROOT / ".github/workflows"
RELEASE_URL = "https://github.com/rhysd/actionlint/releases/download"


class ActionlintError(Exception):
    """A pinned actionlint install or invocation problem."""


def load_config(path=CONFIG_PATH):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def platform_key():
    operating_system = {"linux": "linux", "darwin": "darwin"}.get(sys.platform)
    machine = platform.machine().lower()
    architecture = {
        "x86_64": "amd64",
        "amd64": "amd64",
        "aarch64": "arm64",
        "arm64": "arm64",
    }.get(machine)
    if not operating_system or not architecture:
        raise ActionlintError(
            f"Unsupported platform for the pinned actionlint: "
            f"{sys.platform}/{platform.machine()}"
        )
    return f"{operating_system}_{architecture}"


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def download(url, destination):
    request = urllib.request.Request(
        url, headers={"User-Agent": "safetyreport-pinned-actionlint"}
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        with open(destination, "wb") as handle:
            shutil.copyfileobj(response, handle)


def archive_name(config, key):
    return f"actionlint_{config['version']}_{key}.tar.gz"


def release_url(config, key):
    return f"{RELEASE_URL}/v{config['version']}/{archive_name(config, key)}"


def extract_binary(archive, destination):
    with tarfile.open(archive, "r:gz") as bundle:
        try:
            member = bundle.getmember("actionlint")
        except KeyError:
            raise ActionlintError(
                f"{archive.name} does not contain an actionlint binary."
            ) from None
        if not member.isfile():
            raise ActionlintError(f"{archive.name} entry actionlint is not a file.")
        source = bundle.extractfile(member)
        if source is None:
            raise ActionlintError(f"Cannot read actionlint from {archive.name}.")
        temporary = destination.with_name(destination.name + ".extracting")
        try:
            with source, open(temporary, "wb") as handle:
                shutil.copyfileobj(source, handle)
            temporary.chmod(0o755)
            os.replace(temporary, destination)
        finally:
            temporary.unlink(missing_ok=True)


def install(config, key=None, cache_root=CACHE_ROOT, fetch=download):
    """Return the path of the verified pinned binary, downloading it if needed."""
    version = config["version"]
    key = key or platform_key()
    expected = (config.get("checksums") or {}).get(key)
    if not expected:
        raise ActionlintError(f"No pinned SHA-256 for actionlint {version} on {key}.")
    directory = Path(cache_root) / version / key
    directory.mkdir(parents=True, exist_ok=True)
    archive = directory / archive_name(config, key)
    binary = directory / "actionlint"

    cached = archive.is_file() and sha256_file(archive) == expected
    if not cached:
        # A stale or corrupted cache entry is never trusted: delete it, download a
        # fresh archive to a temporary file and only accept a matching digest.
        archive.unlink(missing_ok=True)
        handle, temporary_name = tempfile.mkstemp(dir=directory, suffix=".download")
        os.close(handle)
        temporary = Path(temporary_name)
        try:
            fetch(release_url(config, key), temporary)
            actual = sha256_file(temporary)
            if actual != expected:
                raise ActionlintError(
                    f"actionlint {version} {key} checksum mismatch: "
                    f"expected {expected}, got {actual}."
                )
            os.replace(temporary, archive)
        finally:
            temporary.unlink(missing_ok=True)

    if not binary.is_file():
        extract_binary(archive, binary)
    return binary


def write_runner_config(config, directory):
    """Write the custom self-hosted runner labels actionlint needs to know."""
    labels = config.get("runner_labels") or []
    if not labels:
        return None
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / "actionlint.yaml"
    lines = ["self-hosted-runner:", "  labels:"]
    lines.extend(f"    - {label}" for label in labels)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


def workflow_files(arguments):
    if arguments:
        return [Path(argument) for argument in arguments]
    return sorted(WORKFLOW_DIR.glob("*.yml")) + sorted(WORKFLOW_DIR.glob("*.yaml"))


def run(files, binary, runner_config=None):
    missing = [str(path) for path in files if not path.is_file()]
    if missing:
        raise ActionlintError("Workflow file not found: " + ", ".join(missing))
    if not files:
        raise ActionlintError("No workflow files to check.")
    # -shellcheck=/-pyflakes= keep results independent of optional system tools;
    # the pinned workflow check only reports actionlint findings.
    command = [str(binary), "-no-color", "-shellcheck=", "-pyflakes="]
    if runner_config is not None:
        command += ["-config-file", str(runner_config)]
    command += [os.path.relpath(path, ROOT) for path in files]
    return subprocess.run(command, cwd=ROOT, check=False).returncode


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Run the actionlint version pinned in tool/config/actionlint.json."
    )
    parser.add_argument(
        "--version",
        action="store_true",
        help="Print the pinned actionlint version and exit.",
    )
    parser.add_argument(
        "--bin-only",
        action="store_true",
        help="Install the pinned binary and print its path without running it.",
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="Workflow files to check (default: .github/workflows/*.yml).",
    )
    arguments = parser.parse_args(argv)
    try:
        config = load_config()
        if arguments.version:
            print(f"actionlint {config['version']}")
            return 0
        binary = install(config, platform_key())
        if arguments.bin_only:
            print(binary)
            return 0
        runner_config = write_runner_config(config, CONFIG_CACHE)
        return run(workflow_files(arguments.paths), binary, runner_config)
    except (
        ActionlintError,
        OSError,
        ValueError,
        KeyError,
        tarfile.TarError,
        urllib.error.URLError,
    ) as error:
        print(f"::error::actionlint: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
