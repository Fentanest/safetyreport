# M3b Q2 공통 authority 소비 범위

검수 `mobile-m3b-auth-48c5da07.md` 26–45행과 Astra 공통 계약 §5.2/§7.4:
Q2는 **legacy 처분/예약/해당 H 연결 commit**의 조건이다. 일반 v3 업로드의
state/queue/HTTP 전체를 personal_sync/native auth 입장 조건으로 묶지 않는다.

기본 uploader는 기존 `V3AppRuntime.upload`로 들어간다.
`uploadWithProductAuthority`는 호환 alias이며 같은 정상 upload 경로다.
제품 API의 임의 `legacyAuthority` bool 콜백은 제거했다.
일반 `SqlV3State`/`V3SourceQueue`는 기존 upload scope/lease fence만 사용하며
common writer를 주입하지 않는다. Q2 provider가 없거나 다른 동기화가 admission을
점유해도 정상 보고서는 전송된다. 인증 성공으로 Q1/Q4/M1d 역사를 추정하지 않는다.

legacy 행이 있을 때만 별도 bounded 소비를 시도한다.
`LegacyProductAuthority.run`의 #23 admission → actual native unit → common ticket,
`atomic`의 actual writer 한 개에서 init/index/scan/reserve/처분/H/Q/checkpoint를 처리한다.
소비가 끝나면 unit/admission을 끝내고 정상 upload로 돌아온다.
Q2가 공급되지 않은 경우 이 소비만 대기한다. 실제 DB 저장 실패를 권한 부재로 바꾸지 않는다.

M1c selection은 ordinary tx 안에서 indexed H 조회를 먼저 한다.
예약 H가 없으면 원래 event/head/link 경로를 사용한다.
예약 H가 있으면 변경 전 ordinary tx를 끝내고 `LegacySelectionExecutor`로 재시도한다.
이때만 native/common writer 하나에 H/event/intent와 기존 queue scope/lease 검사를 합성한다.
SQL helper는 같은 ticket/context의 `requireBoundExecutor`를 검증한다.
Q2가 없으면 그 legacy item만 대기하고 같은 run의 무관한 source는 계속 전송한다.

index가 아직 없는 구형 H 저장소에서도 ordinary selection은 migration DDL을 하지 않는다.
read-only JSON lookup으로 요청 item의 H만 확인하며, metadata 본문 반환은 16KiB로 제한한다.
해당 item의 초과 metadata는 StorageWait다. 무관한 item은 진행한다.
실제 index 생성/backfill은 guarded legacy initialization/selection에서만 한다.
이미 indexed인 정상 저장소는 기존 indexed IN 조회를 그대로 쓴다.

| 고정 수열 | 오라클 |
|---|---|
| provider 없음 + 정상 stored-raw/pending report | mock attestation/HTTP ACK 성공, legacy 처분 0 |
| 다른 SyncOperationAdmission owner가 실행 중 | 정상 upload 성공, Q2 입장 대기로 전체 lane 정지 0 |
| legacy 예약 + 무관한 정상 Q, provider 없음 | 예약 H/Q 보존, 정상 source ACK, Q2 native write 0 |
| 위 상태에서 provider 공급 | ordinary read tx 종료 뒤 guarded selection 1회, H event_bound |
| 구형 index 없음 | 무권한 migration 0, 정상 source 진행; 공급 후 guarded index 생성 |
| 처분 writer 먼저 / T_begin 먼저 | 합법 commit 후 전환 / H/Q/처분 전체 변경 0 |
| 최종 fence/SQL 실패 | 기존 H/Q/history/checkpoint 원자성 유지, 부분 성공 0 |

`entry_order_test.dart`의 protocol adapter 우회 3줄을 제거했다.
원본 단언으로 공통 제품 수정의 provider 없는 초기화를 검증한다.
공통 반입·startup 복구/실제 native 공급 게이트는 `authfence-release-gate.md`를 따른다.
M2 실제 stage 및 M1f T04/T10/T33/T37/T38/T42와 실기기 검증은 이 SQL/Mock 시험으로 대체하지 않는다.
