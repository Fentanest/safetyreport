# S2 정식 검수 보완 — 계약별 실행 근거

**Android Kotlin JUnit 시험을 iOS에 그대로 실행한 것이 아니다.** 다음 세 종류를 분리한다.

1. `test/support/native_campaign_contract.dart`: 공개 채널의 **직선 시나리오 1개**. Mac Swift transport와 iOS XCTest에서 같은 Dart 단언을 실행했다. Android 채널/기기 실행은 NOT_RUN이다. `integration_test/native_campaign_contract_test.dart`가 존재한다는 사실을 실행 증거로 세지 않는다.
2. `test/native/ios_campaign/run.py`: **iOS 전용 Swift 상태/파일 IO 시나리오**. Android 코드를 대조해 새로 작성했으며 Kotlin JUnit과 같은 파일·같은 단언이 아니다. 저장소/OFD도 실제 S1 C를 호출한다.
3. `compare_retry_pressure.py`: 이 보완에서 추가한 **공통 압력 시나리오 1개**. 같은 요청 순서·같은 단언·최종 응답 전체 JSON 비교를 두 실제 원장 구현에 적용했다. Android는 원본 `CampaignLedger.kt`·`CampaignInput.kt`를 수정 없이 JVM에서 컴파일하고 SQL만 host JDBC SQLite로 연결한다. Swift는 제품 원장·S1 파일 IO를 호출한다. 어느 transport도 grant/Ready/CapacityWait를 만들어 반환하지 않는다. **Android OS/SQLite JNI/owner lock/Flutter 채널 시험은 아니며** `test/native/android_campaign_host/`의 범위를 넘겨 해석하지 않는다.

## 계약 표의 보장 ↔ 시험

아래 iOS 함수명은 `run.py`의 실제 시나리오다. Android 원본 JUnit/OS의 미실행 부분을 코드 대조만으로 PASS 처리하지 않는다.

| 계약 보장/메서드 | iOS 실행 근거 | Android 실행 근거/남은 범위 |
|---|---|---|
| G0 protocol/정확한 필드/숫자·UUID, 오류에 파일 변경 없음 | `g0`, 제품 `testControlTwoEnginesAndDetachRetainsProtectedPermit` | 압력 공통 시나리오의 정상 G0 실행. malformed G0/JUnit은 NOT_RUN |
| status/processIncarnation, bootstrap 검증 전 Recovering, 새 프로세스/epoch | process death/recovery, 공용 Dart 시나리오·제품3개 | JVM 공통 시나리오에서 실제 beginBootstrap→bootstrapDbVerified→Ready. Android process owner/복구 JUnit은 NOT_RUN |
| bootstrapActualEnd: 자기 capability만 종료 | 코드 대조; 해당 메서드 전용 새 native 시나리오는 없음 | 원본 코드 대조. 별도 JUnit NOT_RUN — 이 보장을 새 공통 시험이 덮었다고 주장하지 않음 |
| driver 단일 진입, reserveUnit/enterUnit, parent/DB/covered | `normal`, `replay`, `uncovered`, 공용 Dart·제품 | JVM 공통 시나리오의 driver/child 예약·실행·종료. 동시 coalesce/parent 오류 JUnit NOT_RUN |
| 실행권 최초1회, 같은 request 재생 grant=false, 다른 호출 재사용 Invalid | `replay`, 공용 Dart·제품 enter replay | JVM 압력 시나리오 범위 밖. Android 원본 JUnit NOT_RUN |
| heartbeat 취소 통지, revoke/실제 end, uncovered detach는 죽음 증거 아님 | `uncovered`, `normal`, 제품 engine destroyContext | Android JUnit/실제 engine NOT_RUN |
| beginWrite/enterWrite/actualTxnEnd, open child가 parent End 차단 | `normal`, `replay`, 공용 Dart | Android JUnit NOT_RUN |
| abandonWrite: Granted만 취소 | 코드 대조; 전용 새 native 시나리오 없음 | Android JUnit NOT_RUN |
| stop owner/generation/TTL, stale와 InUse 보호 구분, release/takeover 차단 | `expiry`, `unused`, `owner_bytes`, 공용 Dart·제품 | Android JUnit/OS clock NOT_RUN |
| drain Timeout/DrainedFenced/Drained, kind별 보호 입장 조건 | `normal`, `fenced`, 공용 Dart·제품 | Android JUnit NOT_RUN |
| begin/enter/closeProtected, detach/TTL가 실제 callback 종료를 대신하지 않음 | `expiry`, `fenced`, 제품2 engine·실제 writer callback | Android 실제 engine/JUnit NOT_RUN |
| DB reset target 영속/일치 UUID, 옛 DB 거절 | `reset`, process recovery, 제품 reserved/InUse 종료 경계 | Android JUnit NOT_RUN. iOS transition 중 reset 전용 kill은 별도 미실행 |
| dbResetObserved: mismatch 때 stop/revoke | 코드 대조; 전용 새 native 시나리오 없음 | Android JUnit NOT_RUN |
| event/revision/planner, 계획 원자 종료·동일 의미 ticket | `plan`, native+SQL session flow | Android JUnit/WorkManager NOT_RUN |
| finishDriverWithoutPlan: 늦은 callback의 새 driver 해제 방지·실패 backoff | 코드 대조, 기존 Dart 제어 회귀 | 전용 Swift 실패 backoff/늦은 callback native 비교 없음. Android JUnit NOT_RUN |
| recordUnitOutcome 중복·NoProgress 상한6/30초~15분·Progress 초기화 | `retry` | JVM 공통 시나리오에서 실제 NoProgress 기록 및 기본 retry 시각 확인. 상한/중복/Progress Android JUnit NOT_RUN |
| **unitRetry는 receipt 압력에서 기존/없는 결과를 읽고 잘못된 DB는 Stale** | **압력 공통 시나리오** + Swift `capacity` | **같은 공통 시나리오의 Kotlin/JDBC 실행, 응답 전체 JSON 일치 PASS** |
| receipt 압력: 신규 body 차단, 실제 close/end cleanup 허용 | `capacity`, 압력 공통 시나리오 | JVM 공통 시나리오에서 새 driver CapacityWait 확인. cleanup 전체 Android JUnit NOT_RUN |
| delivery/repair 예약 미지원 시 거짓 Applied 금지 | `plan`의 ScheduleWait, 코드 대조 | Android 실제 WorkManager NOT_RUN. iOS는 S3 지원 대기라는 의도적 차이 |
| 프로세스 공용 owner, inode 교체 Fault, durable save 실패·손상 보존 | `owner_gone`, `fault`, future schema/corrupt/inode/stored type, 제품 종료3경계 | JVM 비교는 Android OS owner/SQLite 손상 handler를 검증하지 않음 |
| 응답 snapshot은 다른 engine의 뒤 변경과 분리 | `reply_isolation`, 제품 두 engine | Android는 SQLite에서 읽은 JSON으로 구현. 별도 Android 비교 시나리오 없음 |
| 상태 불변 관측은 inode 교체/전체 fsync 생략, expiry는 영속 | `unchanged_observation` | Android 원본 status의 read/expire transaction 코드 대조. IO 성능의 두 OS 비교는 아님 |
| DB 밖 비만료 writer, 실제 callback 종료/다중 engine/detach/프로세스 죽음 | fence host12, 제품 keychain/callback2개, 실제 SIGKILL writer 경계 | Android SessionOperationFence.java/JUnit 코드 대조만. Android OS lock 시험 NOT_RUN |

원래 `CampaignLedgerTest.kt` 등 전체 Kotlin JUnit은 이 Mac에서 실행하지 않았다. 새 JVM 도구는 이 파일들을 대신하는 전체 Android 테스트 묶음이 아니다. coverage의 빈칸은 이후 Android CI·별도 고정 커밋 검수/실기기 시험 대상으로 남긴다.

## 재현

모든 무거운 명령은 **각 단계 동안만** `/tmp/ios-heavy.lock` 취득, owner 기록, EXIT 정리 후 다음 단계 전에 양보한다. 코드·문서 작성 중 잠금을 쥐지 않는다. Flutter는 concurrency2, Xcode는 jobs2다.

- Kotlin/JDBC 도구(ignored task toolchain만 설치, 전역 Java/SDK 설정 없음): `python3 test/native/android_campaign_host/build.py`. `toolchain.json`의 버전·SHA256을 검증한다. 이 Mac용 JDK17 x64 및 host Kotlin compiler2.1만 사용하며 앱의 Kotlin2.4/Gradle 설정은 바꾸지 않는다.
- iOS native: `python3 test/native/ios_campaign/run.py`, `python3 test/native/ios_session_fence/run.py`.
- 두 원장 비교(위 두 backend 빌드 후): `python3 test/native/ios_campaign/compare_retry_pressure.py`.
- session flow: native host 빌드 후 `python3 tool/ios_s2/run_review_host.py session-flow` (실제 명령은 `flutter test --no-pub --concurrency=2 test/native/ios_campaign/session_flow.dart`, 아래 Darwin host 환경 포함). 정적 분석은 `python3 tool/ios_s2/run_review_host.py analyze`.
- Flutter 회귀/Android 채널 mock: `python3 tool/ios_s2/run_review_host.py regression`, `python3 tool/ios_s2/run_review_host.py android-mocks`. 스크립트가 아래 host dylib와 두 환경 변수를 명시한다. 경로를 생략하면 이 Mac에서 Linux libc 경로로 떨어질 수 있다.

```sh
clang -dynamiclib -fPIC -pthread packages/app_file_storage/native/sr_storage.c -o .agent-runs/ios-s2-review/libsr_host_fixture.dylib
export IOS_S1_DARWIN_HOST=1
export IOS_S1_HOST_CORE="$PWD/.agent-runs/ios-s2-review/libsr_host_fixture.dylib"
# 같은 환경에서 flutter test --no-pub --concurrency=2 <manifest의 파일들>
```

- 제품 XCTest3: 승인된 Debug Simulator ad-hoc 조건만 사용한다. 팀/프로비저닝/실기기/Release 설정은 불변이다. 구체적인 명령·실행값·실패 정정은 S2 인증 검수 문서의 정식 검수 보완 절에 기록한다.
