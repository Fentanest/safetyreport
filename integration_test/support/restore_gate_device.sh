#!/usr/bin/env bash
# GATE-RESTORE-DEVICE host runner. Runs one phase of
# integration_test/restore_gate_device_test.dart on a debug APK built with
#   SR_TEST_APPLICATION_ID=<pkg> flutter build apk --debug \
#     -t integration_test/restore_gate_device_test.dart
#
#   restore_gate_device.sh install <apk> <pkg>
#   restore_gate_device.sh run <pkg> <phase> <outdir> [timeout_s] [--clear]
#   restore_gate_device.sh uninstall <pkg>
#
# Only touches test packages (*.restoregate / *.restorebase). Never runs
# `adb kill-server` and never clears the shared logcat buffer.
set -euo pipefail
ADB=${ADB:-$HOME/Android/Sdk/platform-tools/adb}
SERIAL=${SR_GATE_SERIAL:-10.30.10.34:5555}
a() { "$ADB" -s "$SERIAL" "$@"; }

guard() {
  case "$1" in
    com.fentanest.mysafetyreport.restoregate | com.fentanest.mysafetyreport.restorebase) ;;
    *) echo "refusing non-test package: $1" >&2; exit 2 ;;
  esac
}

cmd=$1; shift
case "$cmd" in
  install)
    apk=$1 pkg=$2; guard "$pkg"
    [ -f "$apk" ] || { echo "APK does not exist: $apk" >&2; exit 2; }
    analyzer=${SR_GATE_APKANALYZER:-${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}/cmdline-tools/latest/bin/apkanalyzer}
    actual=$("$analyzer" manifest application-id "$apk")
    guard "$actual"
    [ "$actual" = "$pkg" ] || { echo "APK applicationId differs from requested test package" >&2; exit 2; }
    a install -r -t "$apk"
    ;;
  uninstall)
    pkg=$1; guard "$pkg"
    a uninstall "$pkg"
    ;;
  run)
    pkg=$1 phase=$2 out=$3 timeout=${4:-900} clear=${5:-}
    guard "$pkg"
    mkdir -p "$out"
    safe=$(printf %s "$phase" | tr -c 'A-Za-z0-9._-' '_')
    log="$out/$safe.log"
    a shell am force-stop "$pkg"
    if [ "$clear" = "--clear" ]; then a shell pm clear "$pkg" >/dev/null; fi
    # adb joins arguments into one remote command line: quote for the device shell.
    a shell "run-as $pkg sh -c 'mkdir -p files && echo $phase > files/sr_gate_phase'"
    [ "$(a shell "run-as $pkg cat files/sr_gate_phase" | tr -d '\r')" = "$phase" ] \
      || { echo "phase file not written" >&2; exit 3; }
    since=$(a shell "date '+%m-%d %H:%M:%S.000'" | tr -d '\r')
    a shell am start -W -n "$pkg/com.fentanest.mysafetyreport.MainActivity" >/dev/null
    started=$(date +%s); seen_pid=""; status=timeout
    while :; do
      sleep 3
      apid=$(a shell pidof "$pkg" | tr -d '\r' || true)
      [ -n "$apid" ] && seen_pid=$apid
      body=$(a shell "logcat -d -v threadtime -T '$since'" 2>/dev/null | grep -E 'SR_GATE|All tests passed|Some tests failed|tests? failed' || true)
      if grep -q 'SR_GATE phase-done' <<<"$body" || grep -q 'All tests passed' <<<"$body"; then status=done; break; fi
      if grep -qE 'Some tests failed|tests? failed' <<<"$body"; then status=failed; break; fi
      if [ -n "$seen_pid" ] && [ -z "$apid" ]; then status=died; break; fi
      if [ $(( $(date +%s) - started )) -gt "$timeout" ]; then status=timeout; break; fi
    done
    sleep 2
    a shell "logcat -d -v threadtime -T '$since'" > "$log.full" 2>/dev/null || true
    # Lines of this app's processes (pids seen) plus the runtime's death notes.
    pids=$(grep -oE "Start proc [0-9]+:$pkg" "$log.full" | awk '{print $3}' | cut -d: -f1 | sort -u | tr '\n' '|' | sed 's/|$//')
    {
      echo "# phase=$phase status=$status pkg=$pkg since=$since pids=${pids:-$seen_pid}"
      grep -E "SR_GATE" "$log.full" | sed -E 's/^.*SR_GATE /SR_GATE /' || true
    } > "$log"
    if [ -n "$pids$seen_pid" ]; then
      grep -E " (${pids:-$seen_pid}${pids:+|}${seen_pid}) " "$log.full" \
        | grep -iE 'sqlite|FileSystemException|PlatformException|app_file_storage|DatabaseStorage|Exception|FATAL|E flutter' \
        | grep -v 'SR_GATE' > "$out/$safe.errors" || true
    fi
    a shell am force-stop "$pkg"
    echo "$status $log"
    ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
