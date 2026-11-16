#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
pin=$(tr -d '[:space:]' < tool/flutter-version)
flutter_cli=${FLUTTER_BIN:-"$HOME/development/flutter-$pin/bin/flutter"}
actual=$("$flutter_cli" --version --machine | python3 -c 'import json,sys; print(json.load(sys.stdin)["frameworkVersion"])')
[[ "$actual" == "$pin" ]] || { echo "Flutter mismatch: expected $pin, received $actual" >&2; exit 1; }
verify_root=$(mktemp -d -t sr-verification-XXXXXXXX)
verification_props_hash=""
original_props=false
created_wrappers=()
cleanup() {
  if [[ -n "$verification_props_hash" && -f android/local.properties && "$(sha256sum android/local.properties | cut -d' ' -f1)" == "$verification_props_hash" ]]; then
    if [[ "$original_props" == true ]]; then cp "$verify_root/local.properties" android/local.properties; else rm -- android/local.properties; fi
  fi
  for file in "${created_wrappers[@]}"; do rm -- "$file"; done
  rm -rf -- "$verify_root"
}
trap cleanup EXIT
"$flutter_cli" pub get --enforce-lockfile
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
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME:-}/bin/javac" ]] && [[ -x "$HOME/development/android-studio/jbr/bin/javac" ]]; then
  export JAVA_HOME="$HOME/development/android-studio/jbr"
fi
# Native control hosts for the host-backed Dart tests (real Kotlin, built from THIS checkout; each host refuses a
# stale source). They need the same JDK, local.properties and Gradle wrapper as the Gradle step below.
bash tool/build_native_control_hosts.sh all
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
"$flutter_cli" test --no-pub "${test_args[@]}"
"$flutter_cli" test --no-pub --concurrency=1 --tags=perf
# Checks that used to run only by hand. Each fails the verification on its own exit status.
# - SharedPreferences key inventory: every key the code reads/writes is classified (D248/D249 Q2 gate).
python3 tool/prefs_key_inventory.py --check
# - Real Kotlin host scripts (actual Android channel / JDBC hosts built above), one at a time.
for host_test in test/native/android_campaign_host/test_*.py; do
  echo "== $host_test"
  python3 "$host_test"
done
# - End-to-end Dart integrations over the real hosts (not *_test.dart, so the run above does not pick them up).
ENGINE_ORPHAN_LAUNCHER="$SR_CONTROL_RECOVERY_HOST" "$flutter_cli" test --no-pub --concurrency=1 \
  test/native/android_campaign_host/dart_auth_recovery_safety_integration.dart \
  test/native/android_campaign_host/dart_db_observation_integration.dart \
  test/native/android_campaign_host/dart_engine_orphan_wake_integration.dart \
  test/native/android_campaign_host/dart_retained_control_integration.dart \
  test/native/android_campaign_host/dart_worker_owned_integration.dart
# - INT14 golden contract cases over the real v2 host, reduced soak (the full 11112-cycle case12 runs ~8 h and is a
#   separate run). flutter test exits 0 on markTestSkipped, so the JSON result is checked: skipped cases are reported
#   as NOT_RUN and never counted as pass, and any skip outside the known list (e.g. host missing) fails verify.
"$flutter_cli" test --no-pub --concurrency=1 --dart-define=INT14_SOAK_CYCLES=200 \
  --file-reporter "json:$verify_root/int14.json" \
  test/native/android_campaign_host/dart_optlink_control_integration.dart
python3 tool/check_int14_golden_run.py "$verify_root/int14.json"
# Unit and lint tasks only. This verification has no signing/packaging/release task.
bash android/gradlew -p android :app:testDebugUnitTest :app:lintDebug \
  -x :app:compileFlutterBuildDebug -x :app:mergeDebugAssets
# The file-storage plugin's own Kotlin tests (Robolectric).
bash android/gradlew -p android :app_file_storage:testDebugUnitTest
# The Kakao key packaging gate on the real task graph (dry runs, nothing built): verification passes with no key,
# app packaging (bundle/assemble Release, assembleDebug) stops without one, a dummy key passes.
python3 tool/check_kakao_key_packaging_gate.py
