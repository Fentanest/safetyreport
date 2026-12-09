#!/usr/bin/env python3
"""Issue #170: keep every shipped control catalog readable by NativeRecoveryAudit.intake().

`contracts/campaign-control-v2/shipped-catalogs.json` records the catalog hash every
release shipped. The native allow-list (previousOwnerCatalogHashes in
ControlRecoveryInventory.kt) must accept each of them, otherwise a device that pinned
its recovery audit under an older release is refused after an update.

`--require-current` is the release gate: the catalog hash of this checkout must already be
recorded, so a catalog change cannot ship without adding its previous value to the allow-list.
"""

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONTRACT = ROOT / "contracts/campaign-control-v2"
SHIPPED = CONTRACT / "shipped-catalogs.json"
CATALOG = CONTRACT / "intake-source-coverage.json"
INVENTORY = (
    ROOT
    / "packages/community_attestation/android/src/main/kotlin"
    / "com/fentanest/community_attestation/ControlRecoveryInventory.kt"
)
HASH = re.compile(r"^[0-9a-f]{64}$")
ALLOW_LIST = re.compile(
    r"previousOwnerCatalogHashes\s*=\s*setOf\((.*?)\n\s*\)", re.DOTALL
)
QUOTED = re.compile(r'"([0-9a-f]{64})"')


def allow_list(text):
    entry = ALLOW_LIST.search(text)
    if entry is None:
        raise SystemExit(
            f"error: previousOwnerCatalogHashes not found in {INVENTORY.relative_to(ROOT)}"
        )
    return set(QUOTED.findall(entry.group(1)))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--require-current",
        action="store_true",
        help="fail unless this checkout's catalog hash is in shipped-catalogs.json",
    )
    args = parser.parse_args(argv)

    shipped = json.loads(SHIPPED.read_text(encoding="utf-8"))
    if not isinstance(shipped, dict) or not shipped:
        print("error: shipped-catalogs.json must be a non-empty object", file=sys.stderr)
        return 1
    current = hashlib.sha256(CATALOG.read_bytes()).hexdigest()
    allowed = allow_list(INVENTORY.read_text(encoding="utf-8"))

    errors = []
    for release, catalog in shipped.items():
        if not isinstance(catalog, str) or not HASH.fullmatch(catalog):
            errors.append(f"{release}: {catalog!r} is not a sha256 hex string")
        elif catalog != current and catalog not in allowed:
            errors.append(
                f"{release}: {catalog} is neither the current catalog nor in "
                "previousOwnerCatalogHashes"
            )
    if args.require_current and current not in shipped.values():
        errors.append(
            f"current catalog {current} is missing from shipped-catalogs.json; "
            "add the release entry before shipping"
        )
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"ok: {len(shipped)} shipped catalogs accepted; current {current}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
