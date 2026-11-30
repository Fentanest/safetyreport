#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# The raw-detail and supplement date fixtures use Seoul wall time.
export TZ=Asia/Seoul
# Step ledger: every step is declared here, runs through run_step, and the EXIT trap prints one table (PASS / FAIL /
# NOT_RUN with exit codes). verify exits 0 only when every step ran and passed (tool/verify_steps.sh says why).
source tool/verify_steps.sh
verify_steps_declare pub-get analyze native-hosts flutter-test flutter-test-perf prefs-inventory host-scripts \
  dart-host-integrations int14-golden gradle-app gradle-file-storage gradle-attestation kakao-key-gate
verify_lane=${VERIFY_LANE:-}
verify_worktrees=${VERIFY_LANE_WORKTREES:-}
if [[ -n "$verify_lane" ]]; then
  if [[ -z "$verify_worktrees" || -z "${VERIFY_LANE_RESULT:-}" || -n "${VERIFY_REUSE_PROOF:-}" ]]; then
    echo 'Verification lanes require isolated worktrees and a local receipt.' >&2
    exit 2
  fi
  if [[ "$(git rev-parse HEAD)" != "${GITHUB_SHA:-}" ]]; then
    echo 'Verification lane checkout does not match GITHUB_SHA.' >&2
    exit 2
  fi
  declared_steps=$(python3 tool/verify_shards.py steps "$verify_lane")
  mapfile -t lane_steps <<< "$declared_steps"
  verify_steps_declare "${lane_steps[@]}"
  flutter_shards=$(python3 tool/verify_shards.py flutter-shards "$verify_lane")
fi
# SDK 36 Robolectric tests need Java 21+, independently of the JVM 17 bytecode target.
# Respect an explicit JAVA_HOME: fail rather than silently replacing an incompatible JDK.
if [[ -z "${JAVA_HOME:-}" ]]; then
  if [[ -x "$HOME/development/android-studio/jbr/bin/javac" ]]; then
    JAVA_HOME="$HOME/development/android-studio/jbr"
  elif command -v java >/dev/null 2>&1; then
    JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")
  else
    echo 'Verification requires JDK 21+; set JAVA_HOME.' >&2; exit 1
  fi
fi
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
python3 tool/verify_java_runtime.py
pin=$(tr -d '[:space:]' < tool/flutter-version)
flutter_cli=${FLUTTER_BIN:-"$HOME/development/flutter-$pin/bin/flutter"}
actual=$("$flutter_cli" --version --machine | python3 -c 'import json,sys; print(json.load(sys.stdin)["frameworkVersion"])')
[[ "$actual" == "$pin" ]] || { echo "Flutter mismatch: expected $pin, received $actual" >&2; exit 1; }
verify_root=$(mktemp -d -t sr-verification-XXXXXXXX)
verification_props_hash=""
original_props=false
created_wrappers=()
cleanup() {
  local code=$? final=0
  verify_steps_finish "$code" || final=$?
  if [[ -n "$verify_lane" ]]; then
    local receipt_code=0
    verify_steps_proof_rows > "$verify_root/lane-steps.tsv" &&
      for step in "${verify_step_names[@]}"; do
        printf '%s\t%s\n' "$step" "${verify_step_secs[$step]:-}"
      done > "$verify_root/lane-times.tsv" &&
      python3 tool/verify_shards.py receipt "$verify_lane" "$verify_root" "$final" > "$VERIFY_LANE_RESULT" || receipt_code=$?
    if (( final == 0 )); then final=$receipt_code; fi
  fi
  if [[ -n "$verification_props_hash" && -f android/local.properties && "$(sha256sum android/local.properties | cut -d' ' -f1)" == "$verification_props_hash" ]]; then
    if [[ "$original_props" == true ]]; then cp "$verify_root/local.properties" android/local.properties; else rm -- android/local.properties; fi
  fi
  for file in "${created_wrappers[@]}"; do rm -- "$file"; done
  rm -rf -- "$verify_root"
  exit "$final"
}
trap cleanup EXIT
trap 'verify_steps_on_signal TERM 143' TERM
trap 'verify_steps_on_signal INT 130' INT
step_pub_get() {
  "$flutter_cli" pub get --enforce-lockfile
  if [[ -n "$verify_lane" ]]; then
    local total index
    while read -r total index; do
      (cd "$verify_worktrees/flutter-$index"; "$flutter_cli" pub get --offline --enforce-lockfile)
    done <<< "$flutter_shards"
    (cd "$verify_worktrees/$verify_lane-int14"; "$flutter_cli" pub get --offline --enforce-lockfile)
  fi
}
run_step pub-get step_pub_get
step_analyze() {
analyze_exit=0
"$flutter_cli" analyze --no-pub > "$verify_root/analyze.log" 2>&1 || analyze_exit=$?
cat "$verify_root/analyze.log"
python3 - "$verify_root/analyze.log" "$analyze_exit" <<'PY'
import collections, pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
issues = re.findall(r'^\s*(error|warning) • .*? • ([^:]+):\d+:\d+ • (\S+)', text, re.M)
actual = collections.Counter((severity, path, code) for severity, path, code in issues)
allowed = collections.Counter({
    ('warning', 'test/storage/agency_registry_wiring_test.dart', 'unnecessary_cast'): 6,
    ('warning', 'test/storage/registry_vectors_test.dart', 'unnecessary_cast'): 3,
})
if actual - allowed or ('issues found.' not in text and 'No issues found!' not in text):
    raise SystemExit('Analysis failed or introduced a new error/warning')
if int(sys.argv[2]) not in (0, 1):
    raise SystemExit('Analyzer process failed')
PY
}
if [[ "$verify_lane" != extended ]]; then
  run_step analyze step_analyze
fi
# Gradle's settings read flutter.sdk from an ignored local file. Temporarily
# point it at the same pinned SDK used above, and restore the original bytes.
flutter_sdk=$(dirname "$(dirname "$(readlink -f "$flutter_cli")")")
if [[ -f android/local.properties ]]; then
  cp android/local.properties "$verify_root/local.properties"
  original_props=true
fi
python3 - "$flutter_sdk" <<'PYSDK'
import os, pathlib, re, sys
props = pathlib.Path('android/local.properties')
text = props.read_text() if props.exists() else ''
text = re.sub(r'^flutter\.sdk=.*(?:\n|$)', '', text, flags=re.M)
sdk = pathlib.Path(os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or str(pathlib.Path.home() / 'Android/Sdk'))
if not re.search(r'^sdk\.dir=', text, re.M):
    if not sdk.is_dir(): raise SystemExit('Android SDK directory unavailable')
    text += '\nsdk.dir=' + str(sdk) + '\n'
text += '\nflutter.sdk=' + sys.argv[1] + '\n'
props.write_text(text)
PYSDK
verification_props_hash=$(sha256sum android/local.properties | cut -d' ' -f1)
for relative in gradlew gradle/wrapper/gradle-wrapper.jar; do
  if [[ ! -f "android/$relative" ]]; then
    mkdir -p "$(dirname "android/$relative")"
    cp "$flutter_sdk/bin/cache/artifacts/gradle_wrapper/$relative" "android/$relative"
    created_wrappers+=("android/$relative")
  fi
done
# Native control hosts for the host-backed Dart tests (real Kotlin, built from THIS checkout; each host refuses a
# stale source). They need the same JDK, local.properties and Gradle wrapper as the Gradle step below.
host_build=(bash tool/build_native_control_hosts.sh all)
if [[ -n "$verify_lane" ]]; then
  # Release the host export's smaller Gradle JVM before the lane's other checks.
  host_build=(env "GRADLE_OPTS=${GRADLE_OPTS:-} -Dorg.gradle.daemon=false"
    SR_VERIFY_RECOVERY_HOST_C1=true "${host_build[@]}")
fi
run_step native-hosts "${host_build[@]}"
export SR_CONTROL_V2_HOST="$PWD/.agent-runs/control-v2-host/campaign-v2-host"
export SR_CONTROL_RECOVERY_HOST="$PWD/.agent-runs/control-recovery-host/campaign-recovery-host"
test_args=()
if [[ -z "$verify_lane" && "${VERIFY_STAGING_CONTRACTS:-false}" == true ]]; then
  test_args+=(--concurrency=4)
fi
# D315's receipt-source defects are run explicitly by tag, apart from the regular gate.
excluded_tags=(perf known_defect_d315)
if [[ "${VERIFY_STAGING_CONTRACTS:-false}" != true ]]; then
  excluded_tags+=(v3-external)
fi
printf -v exclude_expression '%s || ' "${excluded_tags[@]}"
test_args+=("--exclude-tags=${exclude_expression% || }")
# Every flutter test run is judged from its JSON result as well as its exit code (flutter_test_checked).
step_flutter_test() {
  if [[ -z "$verify_lane" ]]; then
    flutter_test_checked "$verify_root/flutter-test.json" --no-pub "${test_args[@]}"
    return
  fi
  local suites="$verify_root/flutter-files" expected="$verify_root/flutter-expected"
  local heavy="$verify_root/flutter-heavy"
  local paths=() heavy_paths=() total index pid code=0
  local -A pids=()
  python3 tool/verify_shards.py flutter-files "$verify_lane" --sharded > "$heavy"
  mapfile -d '' -t heavy_paths < "$heavy"
  while read -r total index; do
    (
      cd "$verify_worktrees/flutter-$index"
      echo "== Flutter host suites shard $index of $total (zero-based)"
      local report="$verify_root/flutter-shard-$index.json"
      flutter_test_checked "$report" --suite-list "$heavy" --no-pub --concurrency=1 \
        "${test_args[@]}" --total-shards "$total" --shard-index "$index" "${heavy_paths[@]}"
      touch "$report.complete"
    ) &
    pids[$!]=1
  done <<< "$flutter_shards"

  # The ordinary suites include database work with a 30-second timeout.
  # Give the host-heavy jobs a head start and overlap at most one shard in
  # this lane with the ordinary suites.
  while (( ${#pids[@]} > 1 )); do
    local shard_code=0
    wait -n -p pid "${!pids[@]}" || shard_code=$?
    if [[ -z "${pid:-}" ]]; then
      # Bash can reap a completed child before seeing it in wait -n.
      local remaining=("${!pids[@]}")
      pid=${remaining[0]}
      shard_code=0
      wait "$pid" || shard_code=$?
    fi
    unset 'pids[$pid]'
    if (( shard_code != 0 )); then code=$shard_code; fi
  done
  if (( code == 0 )); then
    (
      rm -- "$verify_root/flutter-test.json.waiting"
      echo '== Flutter unsharded suites'
      python3 tool/verify_shards.py flutter-files "$verify_lane" > "$suites"
      mapfile -d '' -t paths < "$suites"
      "$flutter_sdk/bin/cache/dart-sdk/bin/dart" tool/perf_test_files.dart \
        expected-loaded "$suites" "${excluded_tags[@]}" > "$expected"
      flutter_test_checked "$verify_root/flutter-test.json" --suite-list "$expected" --no-pub \
        --concurrency=4 "${test_args[@]}" "${paths[@]}"
      touch "$verify_root/flutter-test.json.complete"
    ) &
    pids[$!]=1
  fi
  for pid in "${!pids[@]}"; do
    wait "$pid" || code=$?
  done
  return "$code"
}
step_flutter_perf() {
  local suites="$verify_root/perf-files"
  local paths=()
  "$flutter_sdk/bin/cache/dart-sdk/bin/dart" tool/perf_test_files.dart > "$suites"
  mapfile -d '' -t paths < "$suites"
  flutter_test_checked "$verify_root/flutter-test-perf.json" --suite-list "$suites" \
    --no-pub --concurrency=1 --tags=perf "${paths[@]}"
}
# Checks that used to run only by hand. Each fails the verification on its own exit status.
# - SharedPreferences key inventory: every key the code reads/writes is classified (D248/D249 Q2 gate).
run_prefs_inventory() {
  run_step prefs-inventory python3 tool/prefs_key_inventory.py --check
}
# - Real Kotlin host scripts (actual Android channel / JDBC hosts built above), one at a time.
step_host_scripts() {
# The restore gate stages its race probes in disposable projects and checks
# the Flutter result there. Lane core runs this host check for both CI lanes.
python3 -B tool/verify_restore_regression.py --flutter "$flutter_cli"
# Restore gate host safety checks use fake adb/manifest tools.
python3 --version
python3 -m unittest discover -s integration_test/support/tests
for host_test in test/native/android_campaign_host/test_*.py; do
  echo "== $host_test"
  python3 "$host_test"
done
}
run_flutter_suite() {
  if [[ -n "$verify_lane" ]]; then
    local total index
    touch "$verify_root/flutter-test.json.waiting"
    while read -r total index; do
      verify_watch_extra+=("$verify_root/flutter-shard-$index.json")
    done <<< "$flutter_shards"
  fi
  run_step_watched flutter-test "$verify_root/flutter-test.json" step_flutter_test
}
run_flutter_perf() {
  run_step_watched flutter-test-perf "$verify_root/flutter-test-perf.json" step_flutter_perf
}
run_host_scripts() {
  run_step host-scripts step_host_scripts
}
# These are unit/lint tasks. Verification never packages or signs the app.
run_gradle_build_checks() {
  run_step gradle-app bash android/gradlew -p android :app:testDebugUnitTest :app:lintDebug \
    -x :app:compileFlutterBuildDebug -x :app:mergeDebugAssets
  run_step gradle-file-storage bash android/gradlew -p android :app_file_storage:testDebugUnitTest
}
# - End-to-end Dart integrations over the real hosts (not *_test.dart, so the run above does not pick them up).
step_dart_host_integrations() {
ENGINE_ORPHAN_LAUNCHER="$SR_CONTROL_RECOVERY_HOST" flutter_test_checked "$verify_root/dart-host-integrations.json" --no-pub --concurrency=1 \
  test/native/android_campaign_host/dart_auth_recovery_safety_integration.dart \
  test/native/android_campaign_host/dart_db_observation_integration.dart \
  test/native/android_campaign_host/dart_engine_orphan_wake_integration.dart \
  test/native/android_campaign_host/dart_retained_control_integration.dart \
  test/native/android_campaign_host/dart_worker_owned_integration.dart
}
# - INT14 golden contract cases over the real v2 host, reduced soak (the full 11112-cycle case12 runs ~8 h and is a
#   separate run). flutter test exits 0 on markTestSkipped, so the JSON result is checked: skipped cases are reported
#   as NOT_RUN and never counted as pass, and any skip outside the known list (e.g. host missing) fails verify.
#   The exit code is kept but not trusted alone (a SIGTERM'd flutter exits 0); the JSON check decides as well.
step_int14_golden() {
  local int14_exit=0 selection=()
  if [[ -n "$verify_lane" ]]; then
    local pattern
    pattern=$(python3 tool/verify_shards.py int14-pattern "$verify_lane")
    selection=(--name "$pattern")
  fi
  "$flutter_cli" test --no-pub --concurrency=1 --dart-define=INT14_SOAK_CYCLES=200 \
    --file-reporter "json:$verify_root/int14.json" "${selection[@]}" \
    test/native/android_campaign_host/dart_optlink_control_integration.dart || int14_exit=$?
  if [[ -z "$verify_lane" ]]; then
    python3 tool/check_int14_golden_run.py "$verify_root/int14.json"
  else
    python3 tool/verify_shards.py int14-check "$verify_lane" "$verify_root/int14.json"
  fi
  return "$int14_exit"
}
# The control/attestation plugin's own Kotlin tests (Robolectric, incl. the native golden runner; case 38 uses the
# hosts built above). D272 required this module in verify. The golden runner lists the D221 cases that D324 moved to
# the next version and requires them to be exactly NOT_IMPLEMENTED (CampaignNativeGoldenTest.deferredByD324).
# The plain console log is the watched progress file (pipefail keeps Gradle's exit status). Plain Gradle is silent
# while tests run, so tool/gradle_test_progress.init.gradle adds a line per test start/end and per golden case: the
# log then grows with test progress and a quiet log really means no test moved.
step_gradle_attestation() {
  local filters=()
  if [[ -n "$verify_lane" ]]; then
    local class_name classes=()
    local discovery="$verify_root/gradle-discovery"
    bash android/gradlew -p android :community_attestation:testDebugUnitTest \
      --test-dry-run --rerun --console=plain 2>&1 | tee "$verify_root/gradle-attestation.log"
    mkdir -- "$discovery"
    cp -- build/community_attestation/test-results/testDebugUnitTest/TEST-*.xml "$discovery/"
    python3 tool/verify_shards.py gradle-filters "$verify_lane" "$discovery" > "$verify_root/gradle-filters"
    mapfile -d '' -t classes < "$verify_root/gradle-filters"
    filters=(--no-test-dry-run --rerun)
    for class_name in "${classes[@]}"; do filters+=(--tests "$class_name"); done
  fi
  bash android/gradlew -p android -I "$PWD/tool/gradle_test_progress.init.gradle" \
    :community_attestation:testDebugUnitTest --console=plain "${filters[@]}" 2>&1 |
    tee -a "$verify_root/gradle-attestation.log"
  if [[ -n "$verify_lane" ]]; then
    python3 tool/verify_shards.py gradle-check "$verify_lane" "$discovery"
  fi
}
run_dart_host_integrations() {
  run_step_watched dart-host-integrations "$verify_root/dart-host-integrations.json" step_dart_host_integrations
}
run_int14_golden() {
  run_step_watched int14-golden "$verify_root/int14.json" step_int14_golden
}
run_gradle_attestation() {
  run_step_watched gradle-attestation "$verify_root/gradle-attestation.log" step_gradle_attestation
}
run_kakao_key_gate() {
  # The Kakao key packaging gate on the real task graph (dry runs, nothing built): verification passes with no key,
  # app packaging (bundle/assemble Release, assembleDebug) stops without one, a dummy key passes.
  run_step kakao-key-gate python3 tool/check_kakao_key_packaging_gate.py
}
gradle_lane_core() {
  # The longest Gradle step can start as soon as the native hosts exist.
  run_gradle_attestation
  run_gradle_build_checks
  run_kakao_key_gate
}

flutter_lane_core() {
  run_flutter_suite
  run_dart_host_integrations
}

int14_lane() {
  cd "$verify_worktrees/$verify_lane-int14"
  run_int14_golden
}

case "$verify_lane" in
  '')
    # The production caller uses the original sequential schedule.
    run_flutter_suite
    run_flutter_perf
    run_prefs_inventory
    run_host_scripts
    run_dart_host_integrations
    run_int14_golden
    run_gradle_build_checks
    run_gradle_attestation
    run_kakao_key_gate
    ;;
  core)
    run_prefs_inventory
    run_parallel_lanes "$verify_root/integration-lanes" flutter_lane_core run_host_scripts gradle_lane_core int14_lane
    ;;
  extended)
    run_parallel_lanes "$verify_root/integration-lanes" run_flutter_suite run_gradle_attestation int14_lane
    # Wall-time assertions run after both lanes have finished their other tests.
    until [[ -e "$verify_worktrees/core.done" ]]; do sleep 1; done
    run_flutter_perf
    ;;
esac
