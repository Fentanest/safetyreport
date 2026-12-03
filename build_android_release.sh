#!/usr/bin/env bash
set -euo pipefail

# build-apk.yml 과 동일한 방식으로 로컬에서 Android release APK/AAB 를 빌드한다.
#
# 기본 동작:
# - Flutter 고정 버전 확인(tool/flutter-version — FLUTTER_BIN 이 다르면 ~/development/flutter-<버전> 사용, 없으면 실패)
# - VERSION 읽기, pubspec.yaml version 동기화
# - 외부 key.properties 를 android/key.properties 로 임시 배치(storeFile 을 키스토어 절대경로로 교정)
# - release APK 빌드 → 곧바로 APK 와 그 빌드의 R8 mapping·configuration·usage·seeds·resources 를 dist/…/apk 에 보존
#   → release AAB 빌드 → 같은 방식으로 dist/…/aab 에 보존(AAB 가 mapping 을 덮어쓰기 전에 APK 것을 따로 둔다)
# - 서명 인증서(공개 지문)·SHA-256·도구 버전을 dist/…/build-meta.json 에 기록, 산출물을 workflow 와 같은 이름으로 복사
#
# 검증 전용: ALLOW_DEBUG_SIGNED_RELEASE=1 이면 서명키 없이 debug 키로 서명한다. 산출물 이름에 DEBUG-SIGNED 를 붙이고
# 메타에 signing=debug 로 남긴다 — 배포용이 아니다(업로드·릴리즈에 쓰지 않는다).
#
# 환경변수로 명령/경로를 덮어쓸 수 있다.
#   FLUTTER_BIN
#   KEY_PROPERTIES_PATH
#   KEYSTORE_PATH
#   ALLOW_DEBUG_SIGNED_RELEASE
#   ANDROID_VERSION_CODE    versionCode(빌드 번호)를 VERSION 파일의 `+N` 대신 이 값으로 덮어쓴다.
#                           build-apk.yml alpha 경로(2026-10-13 사용자 결정)는 Play versionCode 가
#                           항상 증가하도록 Play 최대 versionCode + 1 을 여기로 전달한다.
#                           비우면 기존처럼 VERSION 파일의 `+N` 을 그대로 쓴다(로컬 수동 빌드 기본값).
#   ANDROID_VERSION_NAME    versionName(버전 이름)을 VERSION 파일의 이름(+ 앞) 대신 이 값으로 덮어쓴다.
#                           production.yml(2026-10-13, 정식 릴리즈)은 workflow_dispatch 입력 `version`을
#                           여기로 전달한다 — VERSION 파일은 아직 확정되지 않은 이전 버전/+N 을 담고 있을 수 있다.
#                           비우면 기존처럼 VERSION 파일의 이름을 그대로 쓴다(로컬 수동 빌드·alpha 경로 기본값).
#   SKIP_APK_BUILD=1        APK 빌드를 건너뛰고 AAB 만 만든다(산출물 보존·메타도 AAB 만).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/build_android_common.sh"

FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
KEY_PROPERTIES_PATH="${KEY_PROPERTIES_PATH:-$HOME/mysafetyreport-android/key.properties}"
KEYSTORE_PATH="${KEYSTORE_PATH:-$HOME/mysafetyreport-android/upload-keystore.jks}"

usage() {
  cat <<'EOF'
Usage: ./build_android_release.sh

Build release APK and AAB locally using the same Flutter CLI flow as
.github/workflows/build-apk.yml.

Optional environment variables:
  FLUTTER_BIN           Flutter executable to use
  KEY_PROPERTIES_PATH   Local path to key.properties
  KEYSTORE_PATH         Local path to upload-keystore.jks
EOF
}

for arg in "$@"; do
  case "$arg" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      usage >&2
      exit 1
      ;;
  esac
done

resolve_pinned_flutter "$SCRIPT_DIR"
ensure_java_available
DEBUG_SIGNED="${ALLOW_DEBUG_SIGNED_RELEASE:-0}"

if [[ ! -f "$SCRIPT_DIR/VERSION" ]]; then
  echo "❌ VERSION 파일이 없습니다: $SCRIPT_DIR/VERSION" >&2
  exit 1
fi

VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")"
if [[ -z "$VERSION" ]]; then
  echo "❌ VERSION 파일에서 버전을 읽을 수 없습니다." >&2
  exit 1
fi

BUILD_NAME="${VERSION%%+*}"
BUILD_NUMBER_FROM_VERSION_FILE="${VERSION##*+}"
if [[ -z "$BUILD_NAME" || -z "$BUILD_NUMBER_FROM_VERSION_FILE" || "$BUILD_NAME" == "$BUILD_NUMBER_FROM_VERSION_FILE" ]]; then
  echo "❌ VERSION 형식이 올바르지 않습니다. 기대 형식: 1.2.3+45" >&2
  exit 1
fi

# versionCode(빌드 번호): ANDROID_VERSION_CODE 가 있으면 그 값을 쓰고, 없으면 VERSION 파일의 +N 그대로.
# (2026-10-13 사용자 결정) CI alpha 경로는 Play versionCode 단조 증가를 위해 Play 최대 versionCode + 1 을 전달한다 —
# 이 경로에서 VERSION 파일의 +N 은 실제 빌드 번호가 아니라 참고용 표시로만 남는다.
# 경고: VERSION의 +N(예: 2.7.0+197의 197은 2.6.4 production 번호)을 그대로 쓰면 이미 Play에 있는 번호와 겹친다.
# 로컬 수동 빌드가 아니면 ANDROID_VERSION_CODE를 넘겨라.
if [[ -z "${ANDROID_VERSION_CODE:-}" ]]; then
  echo "⚠️ ANDROID_VERSION_CODE 없음 — VERSION 파일의 +N($BUILD_NUMBER_FROM_VERSION_FILE)을 참고용으로 씁니다. Play 업로드용이면 번호를 명시하세요." >&2
fi
BUILD_NUMBER="${ANDROID_VERSION_CODE:-$BUILD_NUMBER_FROM_VERSION_FILE}"
# versionName(버전 이름): ANDROID_VERSION_NAME 이 있으면 그 값을 쓰고, 없으면 VERSION 파일의 이름(+ 앞) 그대로.
# (2026-10-13 사용자 결정) production.yml 은 정식 릴리즈 입력 버전을 여기로 전달한다 — VERSION 파일 갱신 전에
# 그 버전으로 빌드해야 하기 때문이다.
BUILD_NAME="${ANDROID_VERSION_NAME:-$BUILD_NAME}"
VERSION="$BUILD_NAME+$BUILD_NUMBER"
SKIP_APK_BUILD="${SKIP_APK_BUILD:-0}"

# Explicit CI choice only; normal release retains its original task/output paths.
ANDROID_BUILD_PROFILE="${ANDROID_BUILD_PROFILE:-production}"
PROFILE_ARGS=()
PROFILE_MAPPING=release
case "$ANDROID_BUILD_PROFILE" in
  production)
    # M1b P1-A: 정식 proof 필수화에 따라 production도 Integrity project number를
    # staging과 같은 환경변수 경로로 검증·주입한다. 없으면 빌드 단계에서 실패한다.
    [[ "${PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER:-}" =~ ^[1-9][0-9]+$ ]] || { echo 'Integrity Cloud project number required (PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER)' >&2; exit 1; }
    # 첫 실행의 직접 카카오 로그인(폰 DB 주인 확인)은 필수라 키 없이 정식을 만들지 않는다.
    # 키 값은 로그에 찍지 않는다.
    [[ -n "${KAKAO_NATIVE_APP_KEY:-}" ]] || { echo 'Kakao native app key required (KAKAO_NATIVE_APP_KEY)' >&2; exit 1; }
    PROFILE_ARGS=("--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=$PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER" "--dart-define=KAKAO_NATIVE_APP_KEY=$KAKAO_NATIVE_APP_KEY")
    ;;
  staging)
    [[ "${COMMUNITY_SUPABASE_URL:-}" == "https://v3-staging.worklazy.net" ]] || { echo 'staging HTTPS origin required' >&2; exit 1; }
    [[ -n "${COMMUNITY_SUPABASE_PUBLISHABLE_KEY:-}" ]] || { echo 'staging public key required' >&2; exit 1; }
    [[ "${PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER:-}" =~ ^[1-9][0-9]+$ ]] || { echo 'Integrity Cloud project number required' >&2; exit 1; }
    [[ -n "${KAKAO_NATIVE_APP_KEY:-}" ]] || { echo 'Kakao native app key required (KAKAO_NATIVE_APP_KEY)' >&2; exit 1; }
    [[ -z "${SR_TEST_APPLICATION_ID:-}" ]] || { echo 'Play package override forbidden' >&2; exit 1; }
    export SR_STAGING_BUILD=1
    PROFILE_ARGS=(--flavor staging --target lib/staging_main.dart "--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=$PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER" "--dart-define=KAKAO_NATIVE_APP_KEY=$KAKAO_NATIVE_APP_KEY")
    PROFILE_MAPPING=stagingRelease
    ;;
  preview)
    # D291 internal test build: the release code exactly as production builds it (no flavor, lib/main.dart, the same
    # dart-defines, real official login, production storage paths) with only the community server set to staging.
    # The artifact check below requires the staging server and refuses the production one (SR_PRODUCTION_COMMUNITY_URL).
    [[ "${COMMUNITY_SUPABASE_URL:-}" == "https://v3-staging.worklazy.net" ]] || { echo 'preview requires the staging HTTPS origin' >&2; exit 1; }
    [[ -n "${COMMUNITY_SUPABASE_PUBLISHABLE_KEY:-}" ]] || { echo 'staging public key required' >&2; exit 1; }
    [[ "${SR_PRODUCTION_COMMUNITY_URL:-}" == https://* && "$SR_PRODUCTION_COMMUNITY_URL" != "$COMMUNITY_SUPABASE_URL" ]] || { echo 'production community origin required for the preview artifact check (SR_PRODUCTION_COMMUNITY_URL)' >&2; exit 1; }
    [[ "${PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER:-}" =~ ^[1-9][0-9]+$ ]] || { echo 'Integrity Cloud project number required (PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER)' >&2; exit 1; }
    [[ -n "${KAKAO_NATIVE_APP_KEY:-}" ]] || { echo 'Kakao native app key required (KAKAO_NATIVE_APP_KEY)' >&2; exit 1; }
    [[ -z "${SR_TEST_APPLICATION_ID:-}" ]] || { echo 'Play package override forbidden' >&2; exit 1; }
    [[ "${SR_STAGING_BUILD:-}" != 1 ]] || { echo 'preview is not a staging flavor build (SR_STAGING_BUILD)' >&2; exit 1; }
    PROFILE_ARGS=("--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=$PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER" "--dart-define=KAKAO_NATIVE_APP_KEY=$KAKAO_NATIVE_APP_KEY")
    ;;
  *) echo 'Unknown Android build profile' >&2; exit 1;;
esac


if [[ "$DEBUG_SIGNED" != "1" ]]; then
  KEY_PROPERTIES_PATH="$(resolve_abs_path "$KEY_PROPERTIES_PATH")"
  KEYSTORE_PATH="$(resolve_abs_path "$KEYSTORE_PATH")"

  if [[ ! -f "$KEY_PROPERTIES_PATH" ]]; then
    echo "❌ key.properties 파일이 없습니다: $KEY_PROPERTIES_PATH" >&2
    exit 1
  fi

  if [[ ! -f "$KEYSTORE_PATH" ]]; then
    echo "❌ upload-keystore.jks 파일이 없습니다: $KEYSTORE_PATH" >&2
    exit 1
  fi
fi

trap cleanup_android_signing_files EXIT

echo "=========================================="
echo " Android release build"
echo " Version      : $BUILD_NAME+$BUILD_NUMBER"
echo " Flutter bin  : $FLUTTER_BIN"
echo " Repo         : $SCRIPT_DIR"
echo "=========================================="

sync_pubspec_version "$SCRIPT_DIR" "$VERSION"
if [[ "$DEBUG_SIGNED" == "1" ]]; then
  echo "⚠️ ALLOW_DEBUG_SIGNED_RELEASE=1 — debug 키 서명 검증 빌드(배포 불가)"
  prepare_community_public_config "$SCRIPT_DIR" debug
  SIGNING_LABEL="debug (검증 전용, 배포 불가)"
  NAME_SUFFIX="-DEBUG-SIGNED"
  EXPECT_RELEASE_KEY=0
else
  stage_android_signing_files "$SCRIPT_DIR" "$KEY_PROPERTIES_PATH" "$KEYSTORE_PATH"
  echo "✅ android/key.properties staged for local Flutter build"
  prepare_community_public_config "$SCRIPT_DIR" release
  echo "✅ community public config staged"
  SIGNING_LABEL="release"
  NAME_SUFFIX=""
  EXPECT_RELEASE_KEY=1
fi

SHORT_SHA="$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo nogit)"
DIST_DIR="$SCRIPT_DIR/dist/$BUILD_NAME+$BUILD_NUMBER-$SHORT_SHA$NAME_SUFFIX"
if [[ -d "$DIST_DIR" ]]; then
  rm -rf -- "${DIST_DIR:?}"
fi
mkdir -p "$DIST_DIR"

"$FLUTTER_BIN" --version
"$FLUTTER_BIN" pub get

APK_PATH=""
if [[ "$SKIP_APK_BUILD" == "1" ]]; then
  echo "⏭️  SKIP_APK_BUILD=1 — APK 빌드를 건너뛰고 AAB 만 만듭니다."
else
  "$FLUTTER_BIN" build apk --release "${PROFILE_ARGS[@]}" \
    --build-name="$BUILD_NAME" \
    --build-number="$BUILD_NUMBER" \
    "${COMMUNITY_DART_DEFINE_ARGS[@]}"
  APK_BUILT="$SCRIPT_DIR/build/app/outputs/flutter-apk/app-release.apk"
  if [[ "$ANDROID_BUILD_PROFILE" == staging ]]; then APK_BUILT="$SCRIPT_DIR/build/app/outputs/flutter-apk/app-staging-release.apk"; fi
  if [[ "$ANDROID_BUILD_PROFILE" == production ]]; then
    python3 tool/check_staging_artifacts.py --production "$APK_BUILT"
  fi
  if [[ "$ANDROID_BUILD_PROFILE" == preview ]]; then
    python3 tool/check_staging_artifacts.py --preview "$APK_BUILT" --forbid-origin "$SR_PRODUCTION_COMMUNITY_URL"
  fi
  APK_PATH="$SCRIPT_DIR/build/app/outputs/flutter-apk/mysafetyreport$NAME_SUFFIX.apk"
  cp "$APK_BUILT" "$APK_PATH"
  python3 tool/check_b18_artifact.py --release "$APK_PATH"
  preserve_android_outputs "$SCRIPT_DIR" apk "$APK_PATH" "$DIST_DIR" "$EXPECT_RELEASE_KEY" "$PROFILE_MAPPING"
fi

"$FLUTTER_BIN" build appbundle --release "${PROFILE_ARGS[@]}" \
  --build-name="$BUILD_NAME" \
  --build-number="$BUILD_NUMBER" \
  "${COMMUNITY_DART_DEFINE_ARGS[@]}"
AAB_BUILT="$SCRIPT_DIR/build/app/outputs/bundle/release/app-release.aab"
AAB_PATH="$SCRIPT_DIR/build/app/outputs/bundle/release/mysafetyreport$NAME_SUFFIX.aab"
if [[ "$ANDROID_BUILD_PROFILE" == staging ]]; then
  AAB_BUILT="$SCRIPT_DIR/build/app/outputs/bundle/stagingRelease/app-staging-release.aab"
  python3 tool/check_staging_artifacts.py --staging "$AAB_BUILT"
elif [[ "$ANDROID_BUILD_PROFILE" == preview ]]; then
  python3 tool/check_staging_artifacts.py --preview "$AAB_BUILT" --forbid-origin "$SR_PRODUCTION_COMMUNITY_URL"
else
  python3 tool/check_staging_artifacts.py --production "$AAB_BUILT"
fi
mkdir -p "$(dirname "$AAB_PATH")"
cp "$AAB_BUILT" "$AAB_PATH"
python3 tool/check_b18_artifact.py --release "$AAB_PATH"
preserve_android_outputs "$SCRIPT_DIR" aab "$AAB_PATH" "$DIST_DIR" "$EXPECT_RELEASE_KEY" "$PROFILE_MAPPING"

printf '%s\n' "$ANDROID_BUILD_PROFILE" > "$DIST_DIR/build-profile.txt"
write_android_build_meta "$SCRIPT_DIR" "$DIST_DIR" "$BUILD_NAME" "$BUILD_NUMBER" "$SIGNING_LABEL"

echo
echo "✅ 완료 (서명: $SIGNING_LABEL)"
if [[ -n "$APK_PATH" ]]; then
  echo " APK : $APK_PATH ($(du -sh "$APK_PATH" | cut -f1))"
fi
echo " AAB : $AAB_PATH ($(du -sh "$AAB_PATH" | cut -f1))"
echo " 보존: $DIST_DIR (산출물별 mapping·R8 출력·인증서·SHA-256·build-meta.json)"
