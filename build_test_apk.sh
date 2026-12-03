#!/usr/bin/env bash
# 로컬 테스트용 APK 빌드 스크립트
# 기본: debug APK (서명 불필요)
# --release 옵션: 릴리즈 APK (외부 key.properties/keystore 필요)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/build_android_common.sh"

MODE="debug"
FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
KEY_PROPERTIES_PATH="${KEY_PROPERTIES_PATH:-$HOME/mysafetyreport-android/key.properties}"
KEYSTORE_PATH="${KEYSTORE_PATH:-$HOME/mysafetyreport-android/upload-keystore.jks}"

for arg in "$@"; do
    case "$arg" in
        --release) MODE="release" ;;
        --help|-h)
            echo "Usage: $0 [--release]"
            echo "  (기본) debug APK — 서명 불필요, 빠름"
            echo "  --release       — 릴리즈 APK (key.properties/keystore 필요)"
            echo ""
            echo "Optional environment variables:"
            echo "  FLUTTER_BIN         Flutter executable to use"
            echo "  KEY_PROPERTIES_PATH Local path to key.properties"
            echo "  KEYSTORE_PATH       Local path to upload-keystore.jks"
            exit 0
            ;;
    esac
done

resolve_pinned_flutter "$SCRIPT_DIR"
ensure_java_available

# VERSION 읽기
VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")"
BUILD_NAME="${VERSION%%+*}"
BUILD_NUMBER="${VERSION##*+}"

if [[ -z "$BUILD_NAME" || -z "$BUILD_NUMBER" || "$BUILD_NAME" == "$BUILD_NUMBER" ]]; then
    echo "❌ VERSION 형식이 올바르지 않습니다. 기대 형식: 1.2.3+45" >&2
    exit 1
fi

echo "=========================================="
echo " 빌드 모드  : $MODE"
echo " 버전       : $BUILD_NAME+$BUILD_NUMBER"
echo " Flutter bin: $FLUTTER_BIN"
echo "=========================================="

# pubspec.yaml 버전 동기화
sync_pubspec_version "$SCRIPT_DIR" "$VERSION"

if [[ "$MODE" == "release" ]]; then
    KEY_PROPERTIES_PATH="$(resolve_abs_path "$KEY_PROPERTIES_PATH")"
    KEYSTORE_PATH="$(resolve_abs_path "$KEYSTORE_PATH")"

    if [[ ! -f "$KEY_PROPERTIES_PATH" || ! -f "$KEYSTORE_PATH" ]]; then
        echo "❌ 키스토어 파일 없음: $KEY_PROPERTIES_PATH 또는 $KEYSTORE_PATH" >&2
        exit 1
    fi

    trap cleanup_android_signing_files EXIT
    stage_android_signing_files "$SCRIPT_DIR" "$KEY_PROPERTIES_PATH" "$KEYSTORE_PATH"
    echo "✅ android/key.properties staged for local Flutter build"
    prepare_community_public_config "$SCRIPT_DIR" release

    APK_SRC="build/app/outputs/flutter-apk/app-release.apk"
    APK_DEST="$SCRIPT_DIR/mysafetyreport-release.apk"
else
    prepare_community_public_config "$SCRIPT_DIR" debug
    APK_SRC="build/app/outputs/flutter-apk/app-debug.apk"
    APK_DEST="$SCRIPT_DIR/mysafetyreport-debug.apk"
fi

"$FLUTTER_BIN" --version
"$FLUTTER_BIN" pub get

# 직접 카카오 로그인 키(폰 DB 주인 확인용). 앱과 manifest가 같은 dart-define 값을 쓰고, 키가 없으면
# Gradle이 패키징을 멈추므로 여기서 먼저 분명히 멈춘다(키 없는 APK는 만들지 않는다). 값은 로그에 찍지 않는다.
[[ -n "${KAKAO_NATIVE_APP_KEY:-}" ]] || { echo '❌ KAKAO_NATIVE_APP_KEY 가 비어 있습니다 (직접 카카오 로그인 키 필요).' >&2; exit 1; }
KAKAO_DART_DEFINE_ARGS=("--dart-define=KAKAO_NATIVE_APP_KEY=$KAKAO_NATIVE_APP_KEY")

if [[ "$MODE" == "release" ]]; then
    "$FLUTTER_BIN" build apk --release \
        --build-name="$BUILD_NAME" \
        --build-number="$BUILD_NUMBER" \
        "${COMMUNITY_DART_DEFINE_ARGS[@]}" \
        "${KAKAO_DART_DEFINE_ARGS[@]}"
else
    "$FLUTTER_BIN" build apk --debug \
        --build-name="$BUILD_NAME" \
        --build-number="$BUILD_NUMBER" \
        "${COMMUNITY_DART_DEFINE_ARGS[@]}" \
        "${KAKAO_DART_DEFINE_ARGS[@]}"
fi

cp "$SCRIPT_DIR/$APK_SRC" "$APK_DEST"
if [[ "$MODE" == "release" ]]; then
    python3 "$SCRIPT_DIR/tool/check_b18_artifact.py" --release "$APK_DEST"
fi

echo ""
echo "✅ 완료: $APK_DEST"
echo "   크기: $(du -sh "$APK_DEST" | cut -f1)"
