# 일반 공유 writer: SQL 구간과 HTTP 구간

`v3/normal_writer.dart`는 retained 공개 auth API를 사용하는 어댑터다.
`product_authority.dart`, native port, request ID/permit 생성은 변경하거나 직접 호출하지 않는다.
FLOW가 조립한 SharingStatusService를 받으며 새 기본 허가 서비스는 만들지 않는다.

## 원 작업의 보호를 유지하는 위치

| 원 보호 | 구현 |
|---|---|
| 선택 및 현재 공유 허용 | `NormalV3Writer.run`의 최초 판정, 각 `atomic` 진입 전 재판정. 미선택이면 서버 callback/native unit/SQL 효과0 |
| HTTP 전 취소·접근 거절 revision | `normal_writer.dart:41`에서 personal_sync 구간에 원 work_generation/access_denial_revision을 고정. 이후 새 admission의 현재값으로 교체하지 않음 |
| 원 DB/owner/login/auth generation/local/dataset/grant/connection/epoch | `:59`의 원 AuthCommitFence.captureTicket, core AuthScopeSnapshot, `:154`의 원 작업 재검사. 실제 withAuthWrite의 before/after 권한 검사 유지 |
| SQL 게시의 lease 및 현재 account fence | `:98`에서 SQL 구간마다 새 SyncOperationAdmission owner, `:102`에서 새 AccountOpFence. 이전 live zone의 fence를 HTTP 뒤 재사용하지 않음 |
| 같은 tx와 원 context | `:113` withAuthWrite의 원 Transaction/AuthWriteContext에 queue/link/ACK helper 참여. `stateIn`은 같은 원 core ticket으로 inWrite를 만듦 |
| 늦은 응답 차단 | 원 두 revision/DB/auth/scope를 tx before/after 및 queue currentInTx에서 비교. 취소 revision만 바뀌어도 late write0 |
| 계정 변경 잠금 순서 | `:140`은 다른 owner/유효 lease를 비동기 대기하지 않고 busy로 끝냄. 기존 personal_sync→stop/drain/protected 순서를 기다림으로 뒤집지 않음 |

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
