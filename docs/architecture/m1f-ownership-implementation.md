# M1f 소유·관찰 규칙의 구현 대응

기준은 팀 정본 `reports/m1f-ownership-rule-astra.md`(98d0c1788c94736c),
`reports/m1f-core-astra.md`(9489797241b0f67a),
`reports/auth-fence-astra.md`(2d1fc60cf4828f2e), native r3(91abf503)다.
이 문서는 구현 위치와 검증 범위를 구분한다. 표의 시험 이름은 증명 전체를 뜻하지 않는다.

## R8의 공통 경계

| 정본 행 | 코드 | 독립 반례 / 양성 대조 |
|---|---|---|
| §2.1, O28/O31: 첫 await 전 bootstrap engine scope | `OwnershipBroker.beginBootstrapScope`·`prepareBootstrapRequest`, runner `runBootstrap`; 원 요청과 actual slot도 첫 status await 전에 같은 owner에 고정 | `r8_boundaries_test` A; 실제 채널 bootstrap 경쟁 |
| §2.1/§7.1: 미확정 요청·다른 owner가 있으면 빈 scope 불가 | `RequestRecord`(method/requestId/immutable canonical args/native identity/original owner), `recordRequest`, `confirmRequest`, `completionProof` | `r8_proof_transport_test` unknown allocation; A |
| §2.2/§8.2, O20/O38: 실제 업무 phase와 outer orchestration 분리 | executor `runWork`로 body+동적 children join; `finalizeDriver`는 그 뒤 실행. runner는 계획 due 조회마다 별도 `runWork` | B/B2; 모든 finish encoder의 foreign/stale phase 거절; 기존 정상 slice·RetryPlan |
| §5/§8.4: 정확한 driver와 native identity의 proof | `WorkQuiescentProof`는 broker/op 참조+workVersion, `NeverStartedOwnedProof`도 broker/op 참조. client `_requireDriverProof`는 handle/DB/epoch/engine/phase 검사 | `r8_proof_transport_test` 3개 encoder·새 phase 종료 후 옛 proof·외부 engine 거절 |
| §1/N5/§8.3, O03/O18/O21: 관찰은 원 owner를 지우지 않음 | Auth `enterWrite`는 기존 enter/start 기록이면 observer만 반환. `releaseObserver`는 Started owner 제거 금지. wrapper의 같은 op 재입장도 거절 | `r8_auth_observation_test`: 실제 AuthCommitFence SQL pending→같은 요청 관찰→동일 owner→SQL 끝→Closed |
| §6/§8.4: finish 발행과 transport 확인 분리 | `WorkerFinishPhase`: active→completionReady→finishInFlight→finishPending/finished. proof/payload 고정, Pending 중 bind 거절. `runFixedCommunityBackground` 재진입은 기존 emission 재전송 | D; lost-ack·payload 변경 거절·동일 재전송·확인 뒤 중복 0 |
| §7.2: r3 bootstrap StorageWait의 제한된 의미 | sender는 **bootstrap finish의 StorageWait만** finished로 소비. Unavailable/Fault/그 밖은 Pending | 실제 채널 정상/실패 bootstrap finish 및 retry |
| N0/N1/O33: wire 엄격 해석 | client `_call`은 필수 String code/bool grant, optional-present bool replayed, method별 code, 최초 grant method/code를 검사. malformed는 ProtocolUnknown | C; malformed 7종, 정상 r3 happy path |
| D66 게이트 ② / §2.2: 제품 설치도 추적된 입장 | `registerM1fAuthProduct`는 scheduling flag와 무관하게 항상 lazy 등록. Recovering open/read는 bootstrap capability 안, bound open/read 및 lifecycle 재검증은 Running driver/unit 안 | gate2/A2; Auth 제품 설치·실제 채널 제품 open pending |

same-engine background isolate의 native control 호출은 root broker 연결이 없으면
`methodChannelInvoker`에서 `Unavailable(root_broker_unavailable)`로 거절한다. 독립 owner map을
만들어 native mutation을 진행하지 않는다. root proxy 구현은 아직 없으며 지원한다고 보고하지 않는다.
별도 headless engine은 자기 root isolate와 자기 broker를 쓴다.

## O01~O38 대응과 시험 범위

| 행 | 구현 경계 / 시험 |
|---|---|
| O01 | executor body·child join→End; ownership 정상 유닛 시험 |
| O02 | withWrite actual Future→Close; control_barrier T05, auth_product T33 |
| O03 | begin 재관찰 adopt 중복 거절; R5 adapted 및 R8 Auth 관찰 |
| O04/O05 | claimed raw handle 관찰의 비소유; slice_r2 R6 및 원본 live_handle probe |
| O06/O07 | classifyEnter의 ReplayedObservation; ownership O06/O07, 원본 lost_observation probe |
| O08/O09 | uncertainEnter+고정 요청+봉인 CAS→자기 미실행 종료; slice_r2의 enter 반환 유실 |
| O10/O11 | immutable request identity 및 duplicate reservation 거절; R5 adapted, R8 request identity. 모든 다른-engine allocation 조합 전수 증명은 아님 |
| O12 | tryStart/trySuppress 배타; ownership O12 |
| O13/O14 | 고정 enter 요청 재시도와 독점 예약 봉인; ownership O13/O14 |
| O15 | abandon의 실패를 Close 권한으로 바꾸지 않음; ownership O15 |
| O16/O17 | 보호 permit의 관찰 비종료; slice_r2 protected 관찰, control_barrier R8 |
| O18 | executor/Auth 실제 Future settled 후 close; auth_product 및 R8 Auth 관찰 |
| O19 | caller timeout과 actual 종료 분리; pending gate 시험(시간 경과 자체로 종료하지 않음) |
| O20 | 동적 children 목록을 그대로 등록·join; ownership O01, R8 B2 |
| O21 | exact 종료 ack만 Closed, 실패 cleanup 유지; slice_r2 R4·R8 finish transport |
| O22 | plan 게시/상태 관찰은 proof가 아님; ownership O22 |
| O23/O24 | 최종 due phase 종료→proof→finish; RetryPlan 재조회 및 ScheduleWait 플래그; ownership O23/O24, slice_runner 정상 경로 |
| O25/O26 | Worker sole session, 관찰 finish 0; 원본 worker_finish, ownership O25/O26 |
| O27 | native engine identity를 op/proof에 고정; R8 proof foreign engine 및 실제 WorkManager 별도 engine |
| O28~O31 | bootstrap scope 전체 추적; R8 A·gate2·A2 및 실제 채널 bootstrap/재시작 |
| O32 | registry 소실 뒤 raw handle은 imported claim이며 예약 capability 아님; ownership raw claim·ready 실패 경로 |
| O33 | wire decoder와 classifyEnter; R8 C 및 malformed 7종 |
| O34 | native 실행 permit과 SQL AuthCommitFence 분리; auth_product rollback/DB 교체 |
| O35 | native r3 용량·종료 제어 계약 유지. 이번 Dart 시험에서 20,000 receipt 실제 장기 수열은 미실행 |
| O36/O37 | typed DispatchResult와 mode별 proof; ownership O36, background fixed 작업 시험 |
| O38 | broker/op/version/native identity에 결합한 encoder; R8 3개 finish encoder 음성 대조 |

cleanup supervisor는 다음 slice 입구에서 원 owner의 closure를 재시도하는 방식이다.
별도 timer/대화 밖 상시 복구 서비스를 설치한 것은 아니다.

## 검수자 원본과 fixture 호환성

외부 원본 `boundary_probe_test.dart`, `auth_observation_probe_test.dart`는 수정하지 않는다.
원본 Auth probe가 import하는 고정 FakeNative는 `beginBootstrap`에서
`Recovering/grant:true`를 반환한다. native r3의 실제 값은 `Granted/grant:true`다.
엄격 method/code 판정 뒤 이 원본은 SQL 반례 이전의 bootstrap에서 멈춘다.
저장소의 FakeNative를 r3에 맞추고 동일 단언을 보존한 별도 R8 시험을 둔다.
원본의 실패를 이 별도 시험의 통과로 바꾸어 보고하지 않는다.

## M2 최종 scope 계약과 slice pin

M2 `3ca844e2`가 정본이다. `CatchupEngine.requestedAuthScope()`는 G4와 같은 `_scopeOf`로
fingerprint/dataset/local/connection/epoch/grant 여섯 키를 만든다. M2Unit 및 모든 decorator의
`authScope`가 이를 slice에 전달하고, Running driver 아래에서 각 유닛의
`captureTicket(scope: requested)`를 gate/body 이전에 한 번만 수행한다.
유효한 M2 scope를 읽을 수 없으면 typed Wait이며 DB-only scope로 실행하지 않는다.
유닛 사이 capture 중 인증 owner/login/generation이 바뀌어도 body 전에 전체 slice를 대기시킨다.

실행 context와 최종 due/RetryPlan context는 유닛별 같은 ticket 객체를 쓴다. G4의
`_sameScope(ticket.scope, requested)`·ticket에서만 만드는 binding은 그대로다.
M2의 schema init·lease acquire/release는 원 ticket의 SQL 검증을 유지하면서 M1f `_wtx`로
native permit/DB identity를 합성한다. release 저장 오류는 typed storage wait로 전파하며,
native 입장 자체가 거절된 WriteDenied만 lease 만료에 맡긴다. scope를 제거한 새 ticket이나
raw lease DELETE 우회는 없다. 다른 유닛의 scope 없는 기본 ticket에는 native DB UUID를
별도 비교하며, 업무 scope가 있는 후속 유닛은 `authScope`를 공급해야 한다.
