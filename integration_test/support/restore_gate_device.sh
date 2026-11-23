#!/usr/bin/env bash
# Safe entry point; see docs/testing/restore-gate-device.md.
set -euo pipefail
exec python3 "$(dirname -- "$0")/restore_gate_runner.py" "$@"
