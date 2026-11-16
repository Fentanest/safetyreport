#!/usr/bin/env bash
# Build the real Kotlin control hosts the host-backed Dart tests need, from THIS checkout (each host refuses a stale
# source). `v2` builds the JSON-lines v2 host only (no Gradle); `all` also builds the Android-channel recovery host,
# which needs android/gradlew and android/local.properties in place. CI runs this (verify, build-apk staging step).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME:-}/bin/javac" ]] && [[ -x "$HOME/development/android-studio/jbr/bin/javac" ]]; then
  export JAVA_HOME="$HOME/development/android-studio/jbr"
fi
case "${1:-}" in
  v2) python3 test/native/android_campaign_host/build_v2.py ;;
  all)
    python3 test/native/android_campaign_host/build_v2.py
    python3 test/native/android_campaign_host/build_recovery_host.py
    ;;
  *) echo "usage: $0 v2|all" >&2; exit 2 ;;
esac
