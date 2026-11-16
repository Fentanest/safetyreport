#!/bin/sh
# Verifies the OWNER copy of the CONTROL-owned port declarations is
# byte-identical to wt-engine-orphan-dart@9f544008
# lib/community/auth/bootstrap_first_bind.dart (interface block only).
# Usage: tool/verify_creation_identity_port.sh [other-checkout-path]
set -eu
OTHER="${1:-/home/better0101/projects/safetyreport/wt-engine-orphan-dart}"
COMMIT=9f544008
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMPDIR="${TMPDIR:-/tmp}"
A_FILE="$TMPDIR/creation_identity_port_control.txt"
B_FILE="$TMPDIR/creation_identity_port_owner.txt"
git -C "$OTHER" show "$COMMIT:lib/community/auth/bootstrap_first_bind.dart" | python3 -c '
import sys
lines = sys.stdin.read().split("\n")
out = []
started = False
for i, ln in enumerate(lines):
    if not started and ln.startswith("/// OWNER'"'"'s strict read"):
        started = True
    if started:
        out.append(ln)
        if ln == "}" and i > 0 and "readCurrent" in lines[i-1]:
            break
print("\n".join(out))
' > "$A_FILE"
sed -n '/^\/\/\/ OWNER.s strict read/,$p' "$HERE/lib/community/auth/bootstrap_first_bind.dart" > "$B_FILE"
if cmp -s "$A_FILE" "$B_FILE"; then
  echo "OK: OWNER port declarations are byte-identical to $COMMIT"
else
  echo "MISMATCH: OWNER port declarations differ from $COMMIT" >&2
  diff "$A_FILE" "$B_FILE" | head -20 >&2
  exit 1
fi
