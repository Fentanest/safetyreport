# M3b Q2 공통 authority 소비

공통 서비스는 `feat/2.7.0-authfence` f1a38c18(앞선 ea6aab08/4bc266f3 포함),
계약은 Astra `auth-fence-astra.md` SHA256
`2d1fc60cf4828f2e58aa2d5071a47ab73364fd625059f74fc4fc6500927064a6`다.
별도 `community_auth_generation`/pending meta prototype과 해당 session fence
서비스를 제거했다. native 실제 수명 latch는 공통 서비스에만 있다.

기본 uploader는 `uploadWithProductAuthority`에서 #23 sync admission을 먼저 얻는다.
`AuthCommitFenceBindings.businessUnits`가 설치되어 있으면 그 M1f actual-unit
adapter 안에서 단일 external session snapshot → common AuthTicket을 발급한다.
이미 unit 안이면 같은 live sync admission zone일 때만 재사용한다. unit을 잡고
다른 admission을 기다리지 않는다. workLogIdentity의 connectedAt hash는 기존
run 표시용으로 유지하며 인증 정본으로 사용하지 않는다.

| 전제/순서 | 결과 |
|---|---|
| 정본/DB UUID/unit provider/초기 실행권 없음 | typed Wait, 새 legacy H/Q/처분/checkpoint/credential effect 0 |
| snapshot 이후 T_begin이 writer를 먼저 획득 | 새 generation/transitioning을 읽고 처분 전체 rollback |
| 처분이 writer를 먼저 획득 | H/Q/처분 등 합법 commit을 끝낸 뒤 전환. 전환 이후 old ticket 추가 write 0 |
| 같은 sync zone | 기존 #23 lease/work_generation + common ticket을 합성; 별도 auth 원장 없음 |
| 다른 account zone/상실한 lease/바뀐 work_generation | admission/공통 guarded write에서 거절 |
| metadata 초과/SQL 실패/최종 fence 실패 | 기존 M3b 원자성/고정 크기 scan hole 규칙 유지 |
| auth 성공, Q1 역사 owner/Q4/M1d 증거 없음 | 기존 봉인/대기. 현재 로그인으로 역사를 추정하지 않음 |

`LegacyProductAuthority.atomic`는 common `withAuthWrite`의 유일 actual transaction에
SQL action을 전달한다. 바깥 permit + 안쪽 옛 `_atomic` transaction 구조는 없다.
`LegacyOutbox.initialize`의 lazy schema/index/backfill과 legacy instance 초기화도
같은 executor를 쓴다. deferred scan/repair/resolution/checkpoint는 기존 `_atomic`
호출을 통해 모두 포함한다. domain false(해당 resolution 없음)는 변경 없는 결과로
반환하고, guard denial은 exception으로 rollback한다. metadata overflow 같은
기존 domain exception은 rollback 후 보존하여 hole 처리가 계속 작동한다.

`SqlV3State`/`V3SourceQueue`는 optional 공통 executor를 받아 기본 제품 경로의
DDL/selection/state/queue cursor·mutation을 해당 actual writer에 합류시킨다.
M1c selection의 state는 ticket/context를 전달하고 H binding helper는 common
`requireBoundExecutor`로 같은 actual tx인지 검사한다. retained child zone/state는
actual Future 종료 뒤 SQL 쓰기를 할 수 없다. naked `current(executor)` callback은
제품 authority를 생성하지 못하며 실제 shared context 안에서만 true다.

기존 낮은 수준 protocol fixture의 명시적 local callback은 그대로 둔다. 이것은
제품 grant fallback이 아니다. M1c I1–I10 및 M3b 2bcbab91 회귀 단언은 변경하지 않았다.
새 조합은 실제 SQLite H/Q/처분/index/history/cursor, native permit 수명,
secure/HTTP tx 경계, explicit recovery/reopen을 독립 관찰한다.

M1f의 canonical incarnation bootstrap 및 실제 native unit/protected adapter 등록은
M1f 소유자의 통합 경계다. 설치되지 않은 제품 경로는 계속 Wait다. 이 문서와 test
adapter를 실제 native scheduler/실기기 승인으로 해석하지 않는다.
