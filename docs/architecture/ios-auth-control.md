# iOS 인증 전환 제어

`community_attestation`의 iOS plugin이 `campaign_control_v1`과 `attestation`의 세션 writer 메서드를 제공한다. 공용 Dart의 `CampaignControlClient`, `M1fAuthProtection`, `AuthSessionWriterLatch`가 같은 계약을 사용한다. 공식 안전신문고 요청 식별정보와 기기 증명은 이 계층의 권한이 아니다.

## 소유권과 저장

- 모든 Flutter engine은 같은 Swift singleton과 직렬 IO queue를 공유한다. engine UUID는 plugin 등록마다 다르다. `campaign_owner.lock`의 S1 OFD 잠금은 프로세스 수명 동안 유지한다. 확장 프로세스는 거절한다.
- Application Support의 `community-control`은 백업에서 제외한다. `CampaignDurableStore`는 S1 C core의 no-follow·보호 class C·FULLFSYNC·원자 rename·디렉터리 sync를 사용한다. C core를 다시 링크하거나 별도 registry를 만들지 않는다.
- 원장은 업무 DB와 다른 `campaign_control_v1.json` 단일 snapshot이다. `control`, 참가자, permit, barrier, request receipt, intent, delivery, retry/event를 한 번에 저장한 뒤 응답한다. 네이티브 제어 원장은 업무 DB 백업/교환 형식이 아니며 Android의 별도 제어 SQLite와 파일 형식을 교환하지 않는다.
- 상태 직렬화 결과가 마지막 commit과 같으면 소유/inode 검사를 통과한 뒤 파일 교체·FULLFSYNC를 생략한다. 실제 expiry 등 상태 변경은 저장한다. receipt 정상 정리는 새 receipt 32회마다 실행하고 초기화·용량 압력에서는 즉시 정리한다. heartbeat/새 receipt 등 변경 호출은 여전히 전체 snapshot을 쓰므로 큰 원장의 실기기 지연·전력 측정은 S3 통합 때 필요하다.
- 저장/소유 inode 검사 실패는 해당 프로세스에서 고정 실패다. 해석 불가능한 손상 snapshot은 닫힌 정확한 원본을 `campaign-corrupt-<UUID>.json`으로 옮기고 namespace를 FULL sync한 뒤에만 새 원장을 만든다. 남은 staging은 권한 근거가 아니다. 형식·버전·상태의 의미 오류는 새 원장으로 바꾸지 않고 고정 실패한다. 임의 파일 삭제나 업무 DB 복구는 하지 않는다.
- 새 프로세스의 배타 owner 획득만 이전 프로세스 종료의 근거다. 이전 참가자·permit·barrier·receipt를 종료/수집하고 Recovering으로 시작한다. 실제 업무 DB incarnation을 bootstrap에서 검증해야 Ready가 된다. ledger epoch와 intent/retry는 보존한다.

## 실제 callback과 detach

stop TTL은 수면 중에도 진행하는 `mach_continuous_time`을 사용한다(Android elapsedRealtime 대응). 새 진입을 막는 제어 수명이며 실제 쓰기 수명이 아니다. InUse business/protected permit은 TTL로 닫지 않는다. engine detach는 참가자 revoke만 수행하고 열린 permit을 보존한다. covered 작업은 실제 write close 뒤 Fenced가 될 수 있지만, personal destructive/reset 보호는 전부 실제 Ended인 Drained를 요구한다.

세션 writer는 `community_auth_session.lock`을 사용하며 업무 DB 잠금 범위와 분리돼 있다. Swift의 프로세스 공용 registry와 S1 OFD descriptor가 같은 lease ID의 실제 Dart callback finally까지 유지된다. engine detach에는 해제 경로가 없다. 프로세스 종료 때 OS가 descriptor를 회수한다. 같은 callback zone의 재진입만 Dart에서 합친다.

## 배경 실행 경계

intent/delivery 계획은 영속화한다. iOS OS 예약 backend는 S3 담당이다. `repairPendingDeliveries`는 pending을 성공 처리하지 않고 `ScheduleWait`와 쉬운 한국어 안내를 반환한다. `NativeWorkScheduler`의 기존 iOS 지원 대기도 유지한다. `attestation`의 writer 이외 메서드는 명시 Unsupported이며 가짜 증명/기기 권한을 발급하지 않는다.

## 검증 진입점

- 계약 표: `docs/reviews/2026-11-12-ios-s2b-contract.md`.
- Mac native: `python3 test/native/ios_session_fence/run.py`, `python3 test/native/ios_campaign/run.py`.
- native+실제 SQLite+합성 인증 `session_flow`는 폐지된 v1 배선(`CampaignSliceWiring`)에 묶여 있어 2026-11-15 D261로 원문을 `test/native/ios_campaign/.reference/session_flow.dart.reference`에 보존했다. iOS native 제어를 v2로 옮길 때 v2로 다시 작성하며, 그 전에는 iOS 출시 차단 항목이다(DEFERRED_IOS, [대응표](../testing/retired-v3-campaign-test-map.md)).
- `test/support/native_campaign_contract.dart`는 공개 채널 시나리오1개이며 Mac Swift backend와 iOS XCTest에서 실행했다. Android MethodChannel 실행은 NOT_RUN이다. 새 압력 비교만 원본 Kotlin/JDBC host와 Swift/S1에 같은 단언을 적용했다. 전체 Kotlin JUnit 이식이 아니며 [계약별 시험 대응표](../reviews/2026-11-12-ios-s2-contract-coverage.md)를 따른다.
- 제품 XCTest target은 `integration_test/ios_auth_control_host.dart`, 테스트는 `RunnerTests/IOSAuthControlTests`다. 같은 fixture는 앞 세션의 키체인 lifecycle 검증도 호출한다.
- 외부 종료 시험은 `tool/ios_s2/run_simulator_boundaries.py <UDID> <Runner.app>`이며 fixture의 latch/보호 예약/보호 진입 marker에서만 자기 앱 PID를 종료한다. 테스트 제어 채널과 환경 변수 처리는 제품 main에 포함되지 않는다.

제품 재현은 `tool/ios_s2/run_product.sh --simulator-adhoc`로 한다. 2026-11-12 승인된 예외에 따라 Debug Simulator만 `-` identity와 시험용 최소 entitlement를 사용한다. 팀/프로비저닝/Release/실기기 설정은 바꾸지 않는다. 서명 없는 모드는 키체인이 `-34018`로 거절되며 성공으로 세지 않는다. 실제 기기는 정식 서명에서 `application-identifier`와 기본 keychain group이 실제 `$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)`에 맞는지 확인해야 한다. 시뮬레이터의 plain bundle ID/debug entitlement를 제품에 복사하지 않는다. 기존 first_unlock_this_device/synchronizable=false는 그대로다.

무거운 단계는 `/tmp/ios-heavy.lock`을 획득하고 Xcode는 `-jobs 2`, Flutter host는 `--concurrency=2`로 실행한다. 단계마다 gh 5초 카나리아를 확인한다.
