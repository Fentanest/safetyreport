# IOS-S2B 전환 보호 계약 (구현 전 동결)

근거: `CampaignLedger.kt`, `CampaignControl.kt`, `CampaignInput.kt`, `SessionOperationFence.java`, `CampaignLedgerTest.kt`, `CampaignBoundaryTest.kt`, `CampaignOwnerLockTest.kt`, `SessionOperationFenceTest.java`; Dart `control_channel.dart`, `ownership.dart`, `auth_product_adapters.dart`, `auth_session_latch.dart`.

아래 대응은 구현 목표다. 실제 구현·시험 결과와 구분한다. 배경 예약은 S3 지원 대기이며 성공을 가장하지 않는다.

| 메서드 | Android 보장 | iOS 대응 설계 |
|---|---|---|
| status / processIncarnation | 관측만, epoch/engine/DB/health/미완료 효과; Recovering은 Ready가 아님 | 프로세스 공용 native ledger 관측, 엔진별 UUID |
| beginBootstrap | Recovering에서 단 하나의 capability, 최초만 grant | 같은 상태·실행권, 검증 없는 DB 바인딩 금지 |
| bootstrapDbVerified / bootstrapActualEnd | 소유 엔진·capability 검증 후 Ready / 자기 capability만 제거 | 같은 검증, actual end 전 detach로 제거 안 함 |
| enterOrCoalesceDriver | DB 일치, stop 거절, 단일 driver·평가 요청 합침 | 공용 ledger에서 원자 상태 전이 |
| reserveUnit / enterUnit | 같은 엔진·DB의 Running parent 필수; 최초 Reserved→Running만 grant | 같은 parent/covered 검사 및 실행권 |
| heartbeat / revoke / end | heartbeat는 수명 연장 아님; covered만 fencing; 실제 자원 종료 전 end 금지 | TTL로 쓰기 해제 금지, 열린 permit/child 검증 |
| beginWrite / enterWrite | DB·Running·covered·stop 검증, 예약과 실제 진입 분리 | 별도 business permit, 최초 enter만 grant |
| abandonWrite / actualTxnEnd | Granted만 포기, InUse는 실제 txn 종료로만 닫힘 | 같은 상태 검사, 엔진 detach로 닫지 않음 |
| acquireStop / renewStop / releaseStop | 단조 시간 TTL 1~300초, owner/engine/generation, 열린 보호 permit이 교체·해제 차단 | 단조 clock 및 공용 generation, stale stop도 실제 callback을 해제하지 않음 |
| drain | business permit 남으면 Timeout, 전부 Ended→Drained, 전부 Fenced→DrainedFenced | 같은 관측; polling은 Dart |
| beginProtected / enterProtected / closeProtected | 단일 보호 permit; personal_destructive/db_reset은 Drained만, community_prepare는 DrainedFenced도 가능; actual close 필수 | 같은 kind·drain·generation 검사 |
| dbResetBegin / dbResetComplete / dbResetObserved | 중간 reset target 영속, 일치 DB만 바인딩, mismatch 시 revoke·stop | reset 상태/target 원자 영속 및 재시작 bootstrap 검증 |
| requestEvaluation / acquirePlanner / releasePlanner | event 중복 방지, 단일 Running driver 계획권·revision | 같은 영속 event/revision |
| publishPlan / finishDriverWithPlan | revision 재검사, 자원 종료 증거, 동일 의미 intent 재사용·delivery ticket | 같은 ledger 의미. 실제 OS 예약은 지원 대기 |
| finishDriverWithoutPlan | 늦은 종료가 새 driver를 해제하지 않음; failed backoff 30초~15분 | 같은 소유권 검사·영속 backoff |
| recordUnitOutcome / unitRetry | 종료 child+원래 Running parent, outcomeId digest, NoProgress 최대6·30초~15분; Progress 초기화 | 같은 결과·중복·분모/시간 계산 |
| repairPendingDeliveries | 최대20; durable pending→적용, receipt 재생도 실제 적용 결과 보존 | 예약 backend 없음: 명시 ScheduleWait, pending 유지 (S3) |

## 공통 불변조건

- G0 입력 검증은 파일/lock/ledger 생성 전: protocol=1, 정확한 필드 집합·타입·소문자 UUID, 범위. 알 수 없는 메서드는 Unsupported.
- ledgerEpoch/processEpoch/engineId를 모두 분리한다. process owner OS lock은 프로세스 죽음까지 유지, 경로 inode 교체는 sticky Fault. 다중 엔진은 같은 singleton을 사용한다. 앱 확장/다른 프로세스는 owner contention으로 거절한다.
- requestId는 method+engine+canonical args digest와 묶는다. 같은 요청 재생은 grant=false/replayed=true, 다른 입력 재사용은 Invalid. 최초 실행 응답 손실은 실행권 재발급 근거가 아니다.
- 영속 성공 전에 응답하지 않는다. iOS는 보호 class until-first-unlock, 백업 제외, F_FULLFSYNC 및 원자 교체+디렉터리 sync. 오류는 sticky Fault/Unavailable이며 빈 ledger 성공으로 바꾸지 않는다. 최초 표 작성 때 손상 격리 대응은 미구현이었다. 현재 단일 snapshot 대응과 시험 범위는 아래 구현 후 대조 및 계약별 시험 대응표를 따른다.
- 20,000행·16KiB 한도; receipt 압력에서 신규 실행을 막고 actual close/종료 cleanup 허용. 종료 이력 수집은 실행권 이력 삭제가 아니다.
- 새 프로세스 owner만 이전 process 의무 종료를 증명한다. Recovering에서 실제 DB를 검증해야 Ready가 된다. 엔진 detach는 participant revoke만; InUse permit은 유지한다.

## 인증과 writer latch

로그인 확정·계정 전환·로그아웃은 stop→drain→beginProtected→enterProtected→실제 callback 완료→closeProtected→releaseStop을 요구한다. DB owner/lease 하나로 이 계약을 대체하지 않는다. 기존 Dart 보호·세대 검증과 실제 외부 세션 주입 시험을 재사용한다.

writer latch는 DB와 다른 파일의 비만료 OS lock이다. lease_id는 callback 소유권이며 observer timeout/stop TTL과 무관하다. 같은 callback zone만 재진입한다. 실제 finally에서만 release, detach는 release하지 않는다. 여러 engine에서 공용 registry+OS lock, process death에서만 OS가 자동 해제한다. iOS 대응: 별도 native fence, fd/path inode 검증, S1 C IO/lock 사용. 제품 attestation의 나머지 미구현 메서드는 명시 Unsupported이며 가짜 기기 grant를 만들지 않는다.

공식 iOS 요청 식별정보는 이번 변경 범위 밖이며 앞 세션의 지원 대기를 유지한다.


## 구현 후 대조

최종 대응은 `CampaignLedger.swift`(상태·receipt·G0·engine), `CampaignDurableStore.swift`(프로세스 owner·단일 snapshot의 S1 durable IO), `SessionOperationFence.swift`(독립 비만료 OS writer lock), `CommunityAttestationPlugin.swift`(공용 native queue·engine attach/detach)에 있다. 위 표의 손상 제어 DB 격리는 iOS의 **단일 snapshot 원본 보존 후 재생성**으로 대응했다. 미래 schema/상태 의미 오류는 새 원장으로 바꾸지 않고 Fault다. 원래 Android SQLite trigger·WorkManager 내부 fixture를 Swift에서 실행했다는 뜻이 아니다. 같은 공개 채널 단언은 `test/support/native_campaign_contract.dart`를 Mac Swift와 제품 iOS에서 실행했다. 최종 시험/한계는 S2 인증 검수 문서의 S2B 절을 따른다.


## 정식 검수 보완: 실행 범위

이 표는 구현 계약이며 전체 동등 시험 통과표가 아니다. [계약별 시험 대응표](2026-11-12-ios-s2-contract-coverage.md)에 각 보장을 검사한 시험과 미실행을 구분했다. 기존 Kotlin JUnit을 Swift에 그대로 실행하지 않았다. 공개 Dart 시나리오는1개이며 Mac Swift/iOS에서만 실행됐다(Android 채널/기기는 NOT_RUN). 새 receipt 압력 시나리오만 같은 요청·같은 단언을 실제 원본 Kotlin 원장(JVM/JDBC host)과 Swift/S1 양쪽에 실행해 전체 JSON 동등성을 확인했다. Android OS/JNI/owner lock 시험으로 확대하지 않는다.
