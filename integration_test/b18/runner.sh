#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

package=com.fentanest.mysafetyreport.b18gate
target=integration_test/b18/main.dart
export PYTHONDONTWRITEBYTECODE=1
source ./build_android_common.sh
resolve_pinned_flutter "$PWD"
ensure_java_available

if [[ "${1:-}" == "--check-config" ]]; then
    # Uses the wrapper/local.properties produced by the pinned Flutter build.
    root="$PWD"
    cd android
    unset SR_B18_BUILD SR_TEST_APPLICATION_ID SR_STAGING_BUILD
    reject() {
        local label="$1" out
        shift
        if out=$("$@" 2>&1); then
            echo "FAIL: $label allowed" >&2
            return 1
        fi
        if [[ "$out" != *'B18 requires SR_B18_BUILD=1'* ]]; then
            printf 'FAIL: %s failed for a different reason\n%s\n' "$label" "$out" >&2
            return 1
        fi
        printf 'PASS: %s refused\n' "$label"
    }
    gradle=(./gradlew --offline --dry-run --console=plain)
    reject "normal debug with B18 target" "${gradle[@]}" :app:assembleDebug "-Ptarget=$root/$target"
    reject "normal debug with B18 package" env SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:assembleDebug
    reject "B18 debug without opt-in" env SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:assembleB18Debug "-Ptarget=$root/$target"
    reject "B18 debug with wrong package" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport "${gradle[@]}" :app:assembleB18Debug "-Ptarget=$root/$target"
    reject "B18 debug with product target" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:assembleB18Debug "-Ptarget=$root/lib/main.dart"
    reject "B18 opts into normal debug" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:assembleDebug "-Ptarget=$root/$target"
    reject "B18 opts into staging" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:assembleStagingDebug "-Ptarget=$root/$target"
    reject "B18 opts into release" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:bundleRelease "-Ptarget=$root/$target"
    reject "B18 has no release variant" env SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "${gradle[@]}" :app:bundleB18Release "-Ptarget=$root/$target"
    exit 0
fi

if [[ $# != 0 ]]; then
    echo "Usage: $0 [--check-config]" >&2
    exit 2
fi

# Preserve the shared packaging contract. This offline APK has no Kakao
# callbacks and must never take a real application key from the environment.
SR_B18_BUILD=1 SR_TEST_APPLICATION_ID="$package" "$FLUTTER_BIN" build apk \
    --debug --flavor b18 --target "$target" --target-platform android-arm64 \
    --dart-define=KAKAO_NATIVE_APP_KEY=b18gate
apk=build/app/outputs/flutter-apk/app-b18-debug.apk
python3 tool/check_b18_artifact.py --fixture "$apk"
signing=$(android_signing_cert apk "$apk")
[[ "$signing" == *'CN=Android Debug'* ]] || { echo 'B18 APK is not debug signed' >&2; exit 1; }
printf '%s\n' "$signing"
