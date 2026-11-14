# 일반 전송의 같은 동의 내 binding 변경 복구

`binding_recovery.dart`는 old batch의 원 event/body에서 출발한다. 현재 grant가 다르거나
owner/dataset이 다르면 연결하지 않는다. 기존 `_decide`가 binding mismatch를 즉시
supersede하기 전에 이 좁은 분기를 실행한다. 같은 source의 원 결과를 모르는 동안 새
관측을 먼저 보내지 않으며, 관계없는 source는 계속 처리한다.

ACK와 receiptId가 모두 없을 때도 기존 `/receipts`를 현재 인증으로 dataset/event_ids
조회한다. event/source/raw/supp/content revision과 receipt 형식을 원 batch에 대조한
뒤 발견한 receipt를 기록한다. 원 ACK를 만들지 않고 `_ack_bound=false`로 남긴다.
이 기록은 원 관측의 결과이며 새 connection/epoch의 저장 성공이 아니다.

unknown만으로 미수신을 판정하지 않는다. 원 body/request ID/digest/signature 그대로
기존 V3Http의 ownership/identity/budget egress를 통과해 exact replay한다. 실제 HTTP를
받은 경우에만 V3Http가 만드는 `V3ServerFailure`를 서버 처분으로 취급한다. 같은 코드를
로컬 gate가 던지거나 일반 403/키 없음/세션 없음·만료/보관 기간 소실인 경우 새 의무나
완료로 바꾸지 않고 미확정으로 남긴다.

미수신 전환은 `writer_superseded` 또는 `session_binding_mismatch`의 **실제 409**만
대상이다. 현재 binding과 원 binding이 달라야 하고, 동일 원 request/digest의 응답이어야
한다. 거절 뒤 receipt를 재조회하고 exact replay를 한 차례 더 해 지연된 원 commit을
회수한다. 캐시 ACK가 있으면 원 서명/요청으로 검증해 그 원 ACK만 기록한다.

근거(로컬 map 코드 대조, 서버 실행 아님):

- `20261028083636_community_v3_manifest_receive_commit.sql:5`: request context는 현재
  identity 확인 뒤 user+request_id+digest의 저장 ACK를 먼저 찾는다. 그 뒤 original
  upload session 존재·만료를 검사하고 binding 검사로 간다.
- `20261027052452_community_v3_attestation_rpc.sql:155`: upload session TTL은 1시간.
- `20261027054612_community_v3_retention_d8.sql:4`: request 보관은 수신 후 30일.
  따라서 위 두 409는 미만료 original session을 통과한 경우이며, 만료/소실 오류를
  같은 처분으로 분류하면 안 된다.
- `20261104020100_ownership_upload_block.sql:517`: scope/connection 확인은 user별
  advisory lock을 사용한다. commit도 같은 lock과 request context를 다시 확인한다.
  context의 첫 ACK 조회와 이 lock 사이 경합은 거절 뒤 재조회로 검사한다.

기존 `upload_test.dart`의 “binding 변경 즉시 옛 body를 보관하고 새 HTTP” 시험은
선택 공유 설계 개정1에서 바뀐 요구다. 이제 같은 grant 원 receipt가 pending이면 원
signed body·binding을 그대로 두고 raw HTTP 추가0·가짜 ACK0을 단언한다. 실제 미수신
전환, 지연 원 commit, local 거절, 일반403/retention 소실은 별도 실제 store 시험이다.
이 분기는 새 protocol/서버 API/서명 형식을 만들지 않는다.

## D211 과거 제품 경로

과거 캠페인 경로의 수신 기록은 완료 근거로 쓰지 않는다 — 해당 신고는 정상 경로로 한 번 다시 전송된다.
그 뒤에는 정상 원 head/request/ACK/receipt와 현재 journal 계보로 중복 전송을 막는다.
옛 campaign receipt와 정상 ACK에 들어 있던 challenge 원 내용은 보존하며 실행/소비하지 않는다.
D211 fixture는 과거 캠페인 receipt가 있어도 normal upload 1회, 다음 실행 추가 0회와
원 tracking/receipt 불변을 함께 검사한다. 서버에서 현재 본문이 남아 있다는 보장은 아니다.
