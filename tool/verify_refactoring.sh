#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# Step ledger: every step is declared here, runs through run_step, and the EXIT trap prints one table (PASS / FAIL /
# NOT_RUN with exit codes). verify exits 0 only when every step ran and passed (tool/verify_steps.sh says why).
source tool/verify_steps.sh
verify_steps_declare pub-get analyze native-hosts flutter-test flutter-test-perf prefs-inventory host-scripts \
  dart-host-integrations int14-golden gradle-app gradle-file-storage gradle-attestation kakao-key-gate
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
[[ -x "$JAVA_HOME/bin/java" && -x "$JAVA_HOME/bin/javac" ]] || {
  echo 'Verification requires a complete JDK 21+ at JAVA_HOME.' >&2; exit 1;
}
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
java_settings=$("$JAVA_HOME/bin/java" -XshowSettings:properties -version 2>&1)
javac_version=$("$JAVA_HOME/bin/javac" -version 2>&1)
python3 - "$JAVA_HOME" "$java_settings" "$javac_version" <<'PYJAVA'
import pathlib, re, sys
home = pathlib.Path(sys.argv[1]).resolve()
settings, compiler = sys.argv[2:]
version = re.search(r'^\s*java.specification.version = (\d+)\s*$', settings, re.M)
runtime_home = re.search(r'^\s*java.home = (.+)$', settings, re.M)
javac = re.search(r'^javac (\d+)(?:[.\s+-]|$)', compiler, re.M)
if not version or not javac or int(version[1]) < 21 or version[1] != javac[1]:
    raise SystemExit('Verification requires matching java/javac JDK 21+; set JAVA_HOME.')
if not runtime_home or pathlib.Path(runtime_home[1].strip()).resolve() != home:
    raise SystemExit('Verification java.home differs from JAVA_HOME.')
for name in ('java', 'javac'):
    if (home / 'bin' / name).resolve().parent.parent != home:
        raise SystemExit('Verification java/javac must belong to the same JAVA_HOME.')
print(f'Verification JDK: {home} (Java {version[1]})')
PYJAVA
printf '%s\n%s\n' "$java_settings" "$javac_version"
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
run_step pub-get "$flutter_cli" pub get --enforce-lockfile
step_analyze() {
analyze_exit=0
"$flutter_cli" analyze > "$verify_root/analyze.log" 2>&1 || analyze_exit=$?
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
run_step analyze step_analyze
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
run_step native-hosts bash tool/build_native_control_hosts.sh all
export SR_CONTROL_V2_HOST="$PWD/.agent-runs/control-v2-host/campaign-v2-host"
export SR_CONTROL_RECOVERY_HOST="$PWD/.agent-runs/control-recovery-host/campaign-recovery-host"
# perf 태그: 벽시계 시간 단언(5초 이내 등)이 있는 시험. 병렬 실행의 CPU 경합에서 흔들리므로 기본 단계에서는 빼고
# 아래 별도 단계에서 --concurrency=1 로 실행한다(한도값은 시험 안에서 바꾸지 않았다).
test_args=()
if [[ "${VERIFY_STAGING_CONTRACTS:-false}" == true ]]; then
  test_args+=(--concurrency=4 --exclude-tags=perf)
else
  test_args+=("--exclude-tags=v3-external || perf")
fi
# Every flutter test run is judged from its JSON result as well as its exit code (flutter_test_checked).
step_flutter_test() {
  flutter_test_checked "$verify_root/flutter-test.json" --no-pub "${test_args[@]}"
}
run_step_watched flutter-test "$verify_root/flutter-test.json" step_flutter_test
run_step_watched flutter-test-perf "$verify_root/flutter-test-perf.json" flutter_test_checked "$verify_root/flutter-test-perf.json" --no-pub --concurrency=1 --tags=perf
# Checks that used to run only by hand. Each fails the verification on its own exit status.
# - SharedPreferences key inventory: every key the code reads/writes is classified (D248/D249 Q2 gate).
run_step prefs-inventory python3 tool/prefs_key_inventory.py --check
# - Real Kotlin host scripts (actual Android channel / JDBC hosts built above), one at a time.
step_host_scripts() {
for host_test in test/native/android_campaign_host/test_*.py; do
  echo "== $host_test"
  python3 "$host_test"
done
}
run_step host-scripts step_host_scripts
# - End-to-end Dart integrations over the real hosts (not *_test.dart, so the run above does not pick them up).
step_dart_host_integrations() {
ENGINE_ORPHAN_LAUNCHER="$SR_CONTROL_RECOVERY_HOST" flutter_test_checked "$verify_root/dart-host-integrations.json" --no-pub --concurrency=1 \
  test/native/android_campaign_host/dart_auth_recovery_safety_integration.dart \
  test/native/android_campaign_host/dart_db_observation_integration.dart \
  test/native/android_campaign_host/dart_engine_orphan_wake_integration.dart \
  test/native/android_campaign_host/dart_retained_control_integration.dart \
  test/native/android_campaign_host/dart_worker_owned_integration.dart
}
run_step_watched dart-host-integrations "$verify_root/dart-host-integrations.json" step_dart_host_integrations
# - INT14 golden contract cases over the real v2 host, reduced soak (the full 11112-cycle case12 runs ~8 h and is a
#   separate run). flutter test exits 0 on markTestSkipped, so the JSON result is checked: skipped cases are reported
#   as NOT_RUN and never counted as pass, and any skip outside the known list (e.g. host missing) fails verify.
#   The exit code is kept but not trusted alone (a SIGTERM'd flutter exits 0); the JSON check decides as well.
step_int14_golden() {
int14_exit=0
"$flutter_cli" test --no-pub --concurrency=1 --dart-define=INT14_SOAK_CYCLES=200 \
  --file-reporter "json:$verify_root/int14.json" \
  test/native/android_campaign_host/dart_optlink_control_integration.dart || int14_exit=$?
python3 tool/check_int14_golden_run.py "$verify_root/int14.json"
return "$int14_exit"
}
run_step_watched int14-golden "$verify_root/int14.json" step_int14_golden
# Unit and lint tasks only. This verification has no signing/packaging/release task.
run_step gradle-app bash android/gradlew -p android :app:testDebugUnitTest :app:lintDebug \
  -x :app:compileFlutterBuildDebug -x :app:mergeDebugAssets
# The file-storage plugin's own Kotlin tests (Robolectric).
run_step gradle-file-storage bash android/gradlew -p android :app_file_storage:testDebugUnitTest
# The control/attestation plugin's own Kotlin tests (Robolectric, incl. the native golden runner; case 38 uses the
# hosts built above). D272 required this module in verify. The golden runner lists the D221 cases that D324 moved to
# the next version and requires them to be exactly NOT_IMPLEMENTED (CampaignNativeGoldenTest.deferredByD324).
# The plain console log is the watched progress file (pipefail keeps Gradle's exit status). Plain Gradle is silent
# while tests run, so tool/gradle_test_progress.init.gradle adds a line per test start/end and per golden case: the
# log then grows with test progress and a quiet log really means no test moved.
step_gradle_attestation() {
  bash android/gradlew -p android -I "$PWD/tool/gradle_test_progress.init.gradle" \
    :community_attestation:testDebugUnitTest --console=plain 2>&1 | tee "$verify_root/gradle-attestation.log"
}
run_step_watched gradle-attestation "$verify_root/gradle-attestation.log" step_gradle_attestation
# The Kakao key packaging gate on the real task graph (dry runs, nothing built): verification passes with no key,
# app packaging (bundle/assemble Release, assembleDebug) stops without one, a dummy key passes.
run_step kakao-key-gate python3 tool/check_kakao_key_packaging_gate.py
