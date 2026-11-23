# IOS-IDENT 로컬 재현

정부 서버나 실계정은 쓰지 않는다. 새 시험 Simulator와 루프백18443만 사용한다. 연결된 실기기·8080·sr-capture를 조작하지 않는다. 모든 무거운 명령은 `/tmp/ios-heavy.lock`을 mkdir로 얻은 뒤 순차 실행하고, 끝나면 자기 owner와 lock을 지운다. 자기 명령의 종료코드를 확인한 뒤 다음 단계로 간다. `gh --version` 카나리아가 실패하면 중단한다.

## Dart fixture와 release 가드

```sh
export PATH="$HOME/.local/bin:$PATH"
sh packages/app_file_storage/native/test/run_storage_host.sh \
  --dart-define=SR_OFFICIAL_IOS_TEST=true \
  test/services/official_ios_transport_test.dart \
  test/services/official_ios_identity_fixture_test.dart \
  test/native/ios_campaign/identity_pipeline.dart \
  test/native/ios_campaign/phone_policy.dart \
  test/services/ios_video_download_test.dart
dart compile exe -Ddart.vm.product=true -DSR_OFFICIAL_IOS_TEST=true \
  tool/ios_ident/release_gate_check.dart -o /tmp/ios-ident-release-gate
/tmp/ios-ident-release-gate
```

위 host runner는 canonical TMPDIR·Darwin host fixture와 concurrency2를 설정한다. raw의 v3 schema 시험은 Python jsonschema가 필요하다. 프로젝트 pubspec이나 시험 입력을 바꿔 의존성 오류를 덮지 않는다. `IOS_IDENT_CONTRACT_OUTPUT`을 설정하면 identity_pipeline이 합성 receiver-Android/iOS JSON을 그 폴더에 내보낸다.

## HTTPS와 제품 XCTest

전용 Simulator를 만든 뒤 UUID를 아래 명령에 넣는다. `.agent-runs/ios-ident`의 단기 localhost 인증서를 해당 Simulator에만 `xcrun simctl keychain <UUID> add-root-cert <pem>`으로 신뢰한다. 앱 ATS·TLS 검증은 바꾸지 않는다. 인증서는 SAN IP127.0.0.1/DNSlocalhost, CA:true여야 한다. 예시 생성:

```sh
mkdir -p .agent-runs/ios-ident
openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
  -keyout .agent-runs/ios-ident/fixture.key \
  -out .agent-runs/ios-ident/fixture.pem -subj /CN=IOS-IDENT-local \
  -addext subjectAltName=IP:127.0.0.1,DNS:localhost \
  -addext basicConstraints=critical,CA:TRUE
python3 -m venv .agent-runs/ios-ident/venv
.agent-runs/ios-ident/venv/bin/pip install brotli==1.2.1 jsonschema==4.26.0
.agent-runs/ios-ident/venv/bin/python tool/ios_ident/https_fixture.py \
  --cert .agent-runs/ios-ident/fixture.pem --key .agent-runs/ios-ident/fixture.key \
  --records .agent-runs/ios-ident/https-records.jsonl
```

서버는 foreground로 실행하고 다른 셸에서 시험한다. records는 append하므로 실행별 빈 기록 경로를 지정하거나 시작 행을 기록한다. `verify_records.py`는 한 실행의 기록을 받아 고유 fixture UA의10개 요청을 전부 대조한다. 다른 lifecycle fixture 행이 있어도 허용하며 `/forbidden`은 전체 기록에서 거절한다.

Xcode 명령의 `SIM_ID`는 자기가 만든 Simulator UUID다. 기존 승인된 Debug Simulator ad-hoc entitlements(앱 identifier/keychain group `com.fentanest.mysafetyreport`, get-task-allow)를 `.agent-runs/ios-ident/simulator.entitlements`에 둔다. 실제 개발자 팀·인증서는 사용하지 않는다.

```sh
SWIFTPM_MAX_CONCURRENT_OPERATIONS=2 xcodebuild \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug \
  -sdk iphonesimulator -destination "platform=iOS Simulator,id=$SIM_ID" \
  -jobs 2 -parallel-testing-enabled NO \
  -only-testing:RunnerTests/OfficialIosConnectionTests \
  -only-testing:RunnerTests/IOSAuthControlTests \
  -only-testing:RunnerTests/IOSDocumentCopyTests \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_ENTITLEMENTS="$PWD/.agent-runs/ios-ident/simulator.entitlements" \
  FLUTTER_TARGET=integration_test/ios_auth_control_host.dart \
  COMPILER_INDEX_STORE_ENABLE=NO test
```

iPad는 같은 명령에서 `-only-testing:RunnerTests/OfficialIosIPadTests`만 사용한다. 다른 세 class는 iPhone 시험이다. iPad 무전송 시험은 로컬 인증서를 신뢰할 필요도 없다. `testAVPlayerCrossHostRedirectObservationUsesOnlyLocalFixture`는 위험을 관측한 합성 기준 시험이며 제품의 재생 경로가 아니다.

## 실제 영상 화면과 저장소 제품 회귀

`swift tool/ios_ident/generate_movie.swift`로 합성 H264 fixture를 만든다. 같은 Xcode 인수에서 only-testing을 빼고 `FLUTTER_TARGET=integration_test/ios_ident_video_test.dart`, `DART_DEFINES=U1JfT0ZGSUNJQUxfSU9TX1RFU1Q9dHJ1ZQ==`, 마지막 동작 `build`로 앱을 만든다. `capture_video.py --device <UUID> --app <DerivedData의 Runner.app>`가 실제 framebuffer3장·취소 버튼44pt/라벨·로컬 재생/삭제 영수증·추가 AVPlayer HTTP 없음·실제 EventChannel 동시4응답까지 확인한다.

저장소는 `python3 tool/ios_ident/generate_storage_regression.py`가 기존 S1 generator를 그대로 실행하고 원래88 scenarios/core12/S5 files2를 선택 실행하는 ignored entry를 만든다. Xcode target을 `integration_test/.generated_ios_s1/ident_regression_test.dart`로 바꾸고 `DART_DEFINES=`로 build한다. `run_storage_product.py --device <UUID> --app <Runner.app>`가 각 묶음을 새 앱 프로세스에서 실행해 실제 제품의102개 개별 결과를 확인한다. Native getenv로 전달한 SIMCTL_CHILD_IOS_IDENT_STORAGE_SUITE가 묶음을 선택하며 Dart:io 환경 맵은 쓰지 않는다. 일반 test()까지 집계하기 위해 고정된 test_api의 LiveTest 최종 상태/오류를 관측한다. binding.results는 widget 시험만 담으므로 전수 집계로 사용하지 않는다. 각 결과 영수증은 suite/count/모든 이름과 최종 상태/오류를 포함하며102개 모두 success여야 통과다. 원래 이름이 중복된 ordinary test가 있으므로 결과는 이름 map이 아닌 순번 목록으로 저장하고0~count-1을 전부 검증한다. 생성 entry나 source snapshot을 커밋하지 않는다.

최종 단계 보고 전에는 **보고할 커밋**의 깨끗한 detached worktree에서 `flutter pub get`→`flutter analyze`를 실행한다. 미커밋 변경이 있는 작업 트리의 결과를 커밋 검증으로 쓰지 않는다. 로그·캡처·인증서·외부 수신기 소스는 `.agent-runs`에 남기고 커밋하지 않는다. 상세 범위와 NOT_RUN은 `docs/reviews/2026-11-13-ios-official-identity.md`를 따른다.
