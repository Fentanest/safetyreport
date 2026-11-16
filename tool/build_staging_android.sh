#!/usr/bin/env bash
# Local artifacts only. No upload, Play operation, push or release workflow.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TASK_MODE="${1:-debug}"
TASK_CONFIG="${2:?public mobile-config.json path required}"
TASK_CODE="${3:?explicit versionCode required}"
case "$TASK_MODE" in debug|release-check|bundle) ;; *) exit 2;; esac
TASK_DEFINES="$(mktemp /tmp/sr-staging-defines.XXXXXX.json)"
trap 'rm -f "$TASK_DEFINES"' EXIT
python3 "$TASK_ROOT/tool/staging_build_defines.py" --config "$TASK_CONFIG" --out "$TASK_DEFINES"
cd "$TASK_ROOT"
TASK_FLUTTER=/home/better0101/development/flutter-3.47.5/bin/flutter
# 직접 카카오 로그인 키: 앱과 manifest가 같은 dart-define 값을 쓴다(없으면 Gradle이 패키징을 멈춘다).
[[ -n "${KAKAO_NATIVE_APP_KEY:-}" ]] || { echo 'KAKAO_NATIVE_APP_KEY required' >&2; exit 1; }
TASK_ARGS=(--flavor staging --target lib/staging_main.dart --target-platform android-arm64 --build-name "$(python3 "$TASK_ROOT/tool/staging_internal_policy.py" --version-name)" --build-number "$TASK_CODE" --dart-define-from-file "$TASK_DEFINES" "--dart-define=KAKAO_NATIVE_APP_KEY=$KAKAO_NATIVE_APP_KEY")
if [[ "$TASK_MODE" == debug ]]; then
  SR_STAGING_BUILD=1 "$TASK_FLUTTER" build apk --debug "${TASK_ARGS[@]}"
elif [[ "$TASK_MODE" == release-check ]]; then
  SR_STAGING_BUILD=1 ALLOW_DEBUG_SIGNED_RELEASE=1 "$TASK_FLUTTER" build apk --release "${TASK_ARGS[@]}"
  python3 tool/check_staging_artifacts.py --staging build/app/outputs/flutter-apk/app-staging-release.apk
  echo 'Local debug-signed AOT check only. This is not a Play submission artifact.'
else
  if [[ ! -f android/key.properties ]]; then
    echo 'Authorized upload-key signing configuration must be prepared before a Play AAB build.' >&2
    exit 1
  fi
  SR_STAGING_BUILD=1 "$TASK_FLUTTER" build appbundle --release "${TASK_ARGS[@]}"
  python3 tool/check_staging_artifacts.py --staging build/app/outputs/bundle/stagingRelease/app-staging-release.aab
fi
