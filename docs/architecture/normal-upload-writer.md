# 일반 공유 writer: SQL 구간과 HTTP 구간

`v3/normal_writer.dart`는 retained 공개 auth API를 사용하는 어댑터다.
`product_authority.dart`, native port, request ID/permit 생성은 변경하거나 직접 호출하지 않는다.
FLOW가 조립한 SharingStatusService를 받으며 새 기본 허가 서비스는 만들지 않는다.

## 원 작업의 보호를 유지하는 위치

UPLOAD의 `NormalV3Writer`는 서비스 tear-off와 atomic/currentInTx/state/stateIn을
CONTROL `NormalProductAuthority`에 위임한다. 원 evidence·fence 구현을 두 곳에 두지 않는다.
CONTROL 첫 공개 API `544c3ee5`는 UPLOAD에서 `371c7eca`로 독립 반입했다.

| 원 보호 | 단일 소유 구현 |
|---|---|
| 선택 및 실제 공유 허용 | `product_authority.dart:33` NormalProductAuthority의 isSharingActive callback. 어댑터가 FLOW 서비스의 tear-off를 전달 |
| HTTP 전 원 취소/접근 revision·DB/auth stamp/scope | `product_authority.dart:201` _NormalOperation.capture. 원 admission의 checkOwnership 뒤 같은 read tx에서 고정하며 이후 새 현재값을 채택하지 않음 |
| 원 ticket/context | run에서 기존 core captureTicket; `:104` atomic에서 원 withAuthWrite. 빈/복제 ticket이나 별도 writer 없음 |
| SQL 게시의 lease 및 account fence | atomic마다 새 live AccountOpFence + 원 operation.requireCurrent를 같은 tx before/after에서 검사 |
| 늦은 응답 차단 | `product_authority.dart:252` requireCurrent가 원 DB/auth stamp/local/binding/work/access revision을 재검사 |
| 잠금 순서 | 다른 owner/유효 personal_sync lease, 상위 개인 sync zone, 중첩/동시 atomic은 busy 종료. 원 native unit을 쥐고 개인 lease를 기다리지 않음 |
| 같은 executor | CONTROL stateIn이 원 Transaction/AuthWriteContext로만 SqlV3State.inWrite. queue/link/marker가 동일 tx에 참여 |

반입 대조에서 CONTROL이 pre-unit auth stamp/scope의 원자적 고정과 상위 개인 lease/중첩
거절에서 이전 UPLOAD 어댑터보다 강함을 확인했다. rollback 계약은 양쪽의 정확한 원인
StateError(sync_generation_changed) 또는 AuthFenceWait(work_generation_changed)와
전부 rollback을 검사하며 guard 순서에 따른 예외 타입에 종속되지 않는다.

원 unit/ticket 수명은 실제 HTTP Future까지 이어진다. 그러나 shared writer가 새로 획득한
personal_sync와 SQL permit는 atomic이 끝나면 해제된다. 그 HTTP가 기다리는 사이 별도
개인 수집이 입장·저장할 수 있다. 실제 계정 변경이 요구하는 원 unit drain은 없애지 않는다.
공유 HTTP가 끝나도 원 operation이 바뀌었다면 SQL을 거절하고 원 전송 의무를 보존해야 한다.

## 실제 검증 범위

호스트에서 실제 CommunityStore/SQLite/AuthCommitFence/SyncOperationAdmission과
native port fake, 실제 MockClient의 대기 중 HTTP Future를 사용했다.
HTTP 중 개인 lease 없음/개인 저장 진행, binding·계정·DB incarnation·cancelAll·접근 거절
revision-only 변경 뒤 late write0, personal_sync를 잡은 계정 변경이 old unit drain을 기다릴 때
busy 종료 후 실제 transition 완료, queue/link/marker가 같은 executor에서 after-guard 실패 시
모두 rollback됨을 값으로 확인한다. native port fake의 permit open/end도 대조한다.
Android/iOS의 실제 native 실행·기기 검증을 PASS로 대체하는 시험은 아니다.

## 큐 선택 보조 변경

큐 scope는 namespace/owner/dataset/local/grant/connection/epoch를 포함한다.
priority 한 열은 idempotent migration하고 원 행을 덮지 않는다. 동일 identity의 priority
승격은 retry/backoff를 유지한다. fixed window에서 최신19+역사1 또는 가장 오래된 최신1을
예약해 defer/supersede 뒤 offset으로 다음 행을 건너뛰지 않는다.
완료하지 않은 cursor는 reset할 수 없다. stored discovery는 명시 복구의 bounded pass이며
정상 journal 경로에서는 discoverStored=false를 사용한다. 전송 시 사라진 원본은 영속
재시도 시각을 지키며, exhausted 뒤 실제 ready로 회복되면 같은 queue row를 ready로 갱신한다.

기존 P3-1 fixture의 “홀수 loader 호출=발견 ready/짝수=전송 missing”은 호출 횟수에
상태를 묶고 있었다. 새 시험은 실제 절단점을 고정(발견 성공→전송 시 missing)하고,
원본이 없을 때 전송0·retry3/exhausted·영속 due까지 기다림·실제 복원 뒤 재전송을 단언한다.
기대값만 바꾸지 않았으며 재시도 시각을 강제 reset하는 대안도 넣지 않았다.

## 수집 중 pump와 최종 배출

FLOW의 process-local `SyncSqlParticipation`만 사용한다. `SyncEngine.withCollectionUploadPump`
는 실제 admission 안에서 참가권을 한 번 발급받고 수집 zone에 보관한다. 저장 완료 후
`wakeCollectionUpload`가 그 참가권을 같은 isolate controller로 넘긴다. controller는
`runDetached`로 private owner key만 떼고 HTTP를 시작하며, `buildParticipating`으로
해당 attempt의 참가권을 명시 전달한다. 살아 있던 참가권이 종료되었다고 다른 owner로
교체하지 않는다. 다른 isolate로 serialize하거나 DB lease를 보고 참가권을 만들지 않는다.

`prepareCollectionUploadPump`는 headless를 포함한 **그 isolate의 local-only 조립**이다.
공유 서버 확인/HTTP/native bootstrap을 수집 admission 안에서 await하면 안 된다.
실제 권한 확인은 detached pump가 주입된 SharingStatusService로 수행한다. 미선택/미배선
controller는 builder/전송/timer를 실행하지 않는다. typed pump가 없는데 참가권이 있으면
generic wake에 참가권을 잃은 채 넘기지 않는다. journal은 영속 회복 대상으로 남는다.

별도 업로드 worker는 자기 엔진에서 지정 연결의 새 상태를 확인하고, 이미 결합된 DB와
파일 정체성·저장 세션·안정된 권한·현재 공유 범위를 대조한다. 준비 단위 안에서 DB를
다시 검증한 뒤 그 worker에 한해 실제 업무 공급자를 사용한다. 준비 전후와 업무 단위
입구에서 같은 범위를 대조한다. 상태와 진단 작업에는 송신 공급자를 설치하지 않는다.
새 프로세스의 네이티브 상태가 Recovering이면, 같은 D·완료된 DB 교체 상태·미완료 계획
없음을 확인한 경우에만 기존 R1 확인으로 Ready를 얻는다. 이 준비에는 최초 결합이나
복구 계획 실행 권한이 없다.
원문 보충 worker는 앞 화면의 업로드 제어기 대신 새 업로드 작업을 예약한다.

수집 안의 마지막 `finishCollectionUpload`는 HTTP를 기다리지 않는다. 최종 배출은
admission 반환 뒤 시작되며 수집 완료 Future와 join하지 않는다. 단건 알림의 외부 owner가
아직 있으면 wake만 하고, 그 owner 바깥에서도 최종 배출을 호출하도록 통합 patch가 필요하다.
controller의 타이머/최소 간격/지속 due backoff는 기존 것을 쓴다.

시험은 FLOW 실제 참가권의 전달·detachment·seal 뒤 SQL 거절과 HTTP 대기 중 개인 저장을
단언한다. 이 단계는 pump 경계 시험이며 CONTROL normal writer를 통한 JSON/ACK 전체
수직 시험의 완료를 뜻하지 않는다. 그 시험은 optional participation API 연결 뒤 수행한다.
