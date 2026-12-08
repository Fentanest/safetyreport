#!/usr/bin/env python3
"""Check the mobile V3 contract copy against its pinned manifest and version.

The server contract directory is the source of truth. This check fails when the
mobile copy drifts from the pinned MANIFEST.sha256 digest, when a manifest entry
no longer matches its file, when compat.json version identifiers change, when
the runtime canonical.dart copy diverges, or when `--server-dir` is given and any
byte differs from the server copy.
"""

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONTRACT_DIR = ROOT / "contracts/community-ingest-v3"
PIN_PATH = ROOT / "tool/config/v3_contract_pin.json"
CANONICAL_COPY = ROOT / "lib/community/v3/canonical.dart"
MANIFEST_NAME = "MANIFEST.sha256"
COMPAT_FIELDS = (
    "contract_id",
    "canonical_id",
    "schema_id",
    "verifier_id",
    "parser_compatibility_id",
    "ownership_block_version",
    "edge_function",
)
HEX64 = re.compile(r"[0-9a-f]{64}")


class DriftError(Exception):
    """A contract copy that cannot be read as a manifest or JSON document."""


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    return sha256_bytes(Path(path).read_bytes())


def read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise DriftError(f"cannot read {path}: {error}") from None


def parse_manifest(path):
    """Return {relative path: sha256} for a sha256sum-format manifest."""
    entries = {}
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError as error:
        raise DriftError(f"cannot read {path}: {error}") from None
    for number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        digest, separator, name = line.partition("  ")
        relative = name.removeprefix("./")
        if separator != "  " or not HEX64.fullmatch(digest) or not relative:
            raise DriftError(f"{path}:{number}: invalid sha256sum line")
        if relative in entries:
            raise DriftError(f"{path}:{number}: duplicate entry for {relative}")
        entries[relative] = digest
    return entries


def listed_files(directory):
    """Every file except the manifest itself, as POSIX relative paths."""
    directory = Path(directory)
    return {
        path.relative_to(directory).as_posix()
        for path in directory.rglob("*")
        if path.is_file()
    } - {MANIFEST_NAME}


def check_directory(directory, label, errors):
    """Check one directory's manifest against its files; return the entries."""
    directory = Path(directory)
    manifest = directory / MANIFEST_NAME
    if not manifest.is_file():
        errors.append(f"{label}: missing {MANIFEST_NAME}")
        return None
    try:
        entries = parse_manifest(manifest)
    except DriftError as error:
        errors.append(f"{label}: {error}")
        return None
    for name, digest in entries.items():
        path = directory / name
        if not path.is_file():
            errors.append(f"{label}: manifest lists missing file {name}")
            continue
        if sha256_file(path) != digest:
            errors.append(f"{label}: SHA-256 mismatch for {name}")
    extra = sorted(listed_files(directory) - set(entries))
    if extra:
        errors.append(f"{label}: file not listed in {MANIFEST_NAME}: {', '.join(extra)}")
    return entries


def check_server_copy(contract_dir, server_dir, errors):
    local = Path(contract_dir)
    server = Path(server_dir)
    if not server.is_dir():
        errors.append(f"server copy directory not found: {server}")
        return
    local_manifest = local / MANIFEST_NAME
    server_manifest = server / MANIFEST_NAME
    if not local_manifest.is_file() or not server_manifest.is_file():
        errors.append("server copy is missing MANIFEST.sha256 on one side")
    elif local_manifest.read_bytes() != server_manifest.read_bytes():
        errors.append("server copy MANIFEST.sha256 differs from the mobile copy")
    check_directory(server, "server copy", errors)

    local_files = listed_files(local)
    server_files = listed_files(server)
    for name in sorted(local_files & server_files):
        if (local / name).read_bytes() != (server / name).read_bytes():
            errors.append(f"server copy differs: {name}")
    for name in sorted(local_files - server_files):
        errors.append(f"server copy is missing: {name}")
    for name in sorted(server_files - local_files):
        errors.append(f"server copy has an extra file: {name}")


def check(contract_dir=CONTRACT_DIR, pin_path=PIN_PATH,
          canonical_copy=CANONICAL_COPY, server_dir=None):
    """Return a list of drift problems; an empty list means the copy is valid."""
    errors = []
    contract_dir = Path(contract_dir)
    manifest = contract_dir / MANIFEST_NAME
    if not manifest.is_file():
        return [f"missing {manifest}"]
    if not Path(pin_path).is_file():
        return [f"missing pin file {pin_path}"]
    try:
        pin = read_json(pin_path)
    except DriftError as error:
        return [str(error)]

    expected_manifest = pin.get("manifest_sha256")
    actual_manifest = sha256_file(manifest)
    if actual_manifest != expected_manifest:
        errors.append(
            f"{MANIFEST_NAME} SHA-256 {actual_manifest} does not match the pinned "
            f"{expected_manifest}; sync the server copy before updating the pin"
        )

    check_directory(contract_dir, "mobile copy", errors)

    compat_path = contract_dir / "compat.json"
    pinned_compat = pin.get("compat") or {}
    try:
        compat = read_json(compat_path)
    except DriftError as error:
        errors.append(str(error))
        compat = {}
    for field in COMPAT_FIELDS:
        if compat.get(field) != pinned_compat.get(field):
            errors.append(
                f"compat.json {field} is {compat.get(field)!r} but the pin expects "
                f"{pinned_compat.get(field)!r}"
            )

    runtime = contract_dir / "runtime/canonical.dart"
    canonical_copy = Path(canonical_copy)
    if not runtime.is_file():
        errors.append(f"missing {runtime}")
    elif not canonical_copy.is_file():
        errors.append(f"missing {canonical_copy}")
    elif canonical_copy.read_bytes() != runtime.read_bytes():
        errors.append(
            "lib/community/v3/canonical.dart differs from "
            "contracts/community-ingest-v3/runtime/canonical.dart"
        )

    if server_dir is not None:
        check_server_copy(contract_dir, server_dir, errors)
    return [str(error) for error in errors]


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Check the mobile V3 contract copy and version pin."
    )
    parser.add_argument(
        "--server-dir",
        type=Path,
        help="Server contract directory to compare byte for byte.",
    )
    arguments = parser.parse_args(argv)
    errors = check(server_dir=arguments.server_dir)
    if errors:
        for error in errors:
            print(f"::error::v3-contract: {error}", file=sys.stderr)
        return 1
    scope = " and the server copy" if arguments.server_dir else ""
    print(f"Mobile V3 contract copy matches its pinned manifest and version{scope}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
