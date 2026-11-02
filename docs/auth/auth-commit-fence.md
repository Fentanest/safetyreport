# AuthCommitFence 공통 API

기준: `.team/reports/auth-fence-astra.md` §§2–4,6,7,
SHA256 `2d1fc60cf4828f2e58aa2d5071a47ab73364fd625059f74fc4fc6500927064a6`.
공통 브랜치는 f934ccc6에 승인된 #23(6d8b3417)을 merge commit으로 반입했다.

정본은 community.db `auth_authority(id=1)`이다. `db_incarnation` 컬럼은
기존 `meta.db_incarnation`에 대한 고정 binding 참조이며 별도 UUID가 아니다.
메타 incarnation이 없으면 M1f bootstrap이 먼저 필요하다. 정상 조회에서 정본
행을 만들거나 owner 문자열·connectedAt 해시·work_generation을 인증 세대로
사용하지 않는다. native permit/latch에는 인증 세대나 credential을 전달하지 않는다.

## 업무 소비자

1. 기존 admission이 필요한 작업은 admission을 먼저 얻는다.
2. M1f가 실제 enterUnit의 유효 resource에 결합한 `AuthNativeWritePort`로
   `AuthExecutionContext.run(port, body)`를 감싼다. body는 실제 Future와
   join한 자식을 포함한다. 관찰자의 timeout Future를 자원 수명으로 쓰지 않는다.
3. `captureTicket(readSession: auth.externalAuthSession, execution: execution)`은
   외부 owner/tag/usability를 한 번 읽은 뒤 짧은 DB snapshot을 읽는다.
4. `withAuthWrite(ticket:, rules:, action:)`가 r1 beginWrite/enterWrite의 최초
   실행권을 받은 뒤 실제 exclusive writer tx를 연다. `rules.before/after`는
   SQL만 수행하고 mutation 전후의 합법적인 업무 상태를 각각 확인한다.
5. helper는 동일 `(tx, AuthWriteContext, AuthTicket)`을 받는다.
   `requireAuthInTx`는 열린 context·DB·handle·process·canonical auth·scope를
   검사한다. naked executor·다른 DB·중첩 wrapper는 거절된다.
6. #23 composition은 `SyncOperationAdmission.accountFence(store, auth, ticket)`의
   `requireInTx(tx, context)`다. 같은 live sync zone만 재사용하며 기존 lease와
   work_generation에 common ticket 검사를 합친다. 별도 인증 원장은 없다.

`AuthNativeWritePort`는 immutable execution identity와 begin/enter/actualTxnEnd만
표현한다. native 예약/관찰/replayed 응답은 SQL 실행권이 아니다. 실제 tx 실패도
종료를 기다린 뒤 원 permit을 닫는다. old auth가 무효여도 종료 제어는 수행한다.
M1f native scheduler/ABI는 이 브랜치에서 재구현하지 않는다. provider가 없으면 Wait다.

## 인증 producer

`AuthTransitionController(fence:, protection:)`에 M1f의 실제 stop/drain/protected
adapter를 설치하고 `ControllerSessionTransitions(controller)`를
`AuthCommitFenceBindings.sessionTransitions`에 등록한다. native adapter는
community_prepare에서 Drained/DrainedFenced를, official/personal destructive에서
엄격한 Drained만 공급해야 한다. 임의 bool adapter를 제품에 설치하지 않는다.

순서는 #23의 비재진입 admission → stop/protected FirstExecutionGrant → 공통
session writer latch → T_begin → 외부 준비/secure effect → T_finish다.
T_begin은 정본 세대를 증가시키고 durable transitioning/op/descriptor를 남긴다.
T_finish는 자기 db/g/op/descriptor/admission을 CAS 검증한다. 개인 DB와의 원자성이나
이미 나간 HTTP 취소를 주장하지 않으며 #23 P/C/R/W/F 복구는 그대로 유지한다.

`CommunityAuthService`의 확정 로그인/로그아웃/reauth/foreign issuer retirement/
mode clear와 공식 계정 변경 입구가 producer를 사용한다. fresh login tag는 토큰과
같은 secure session JSON에 저장한다. 로그인 후보는 같은 op/tag를 유지한다.
legacy는 확정 로그인에서 새 binding 또는 명시적 logout bootstrap만 가능하다.
provider가 없으면 활성 세션을 먼저 바꾸지 않는다.

pure refresh와 보조 Kakao ID 보충은 actual-lifetime OS latch를 공유하고 원래
owner/tag/token을 다시 검사한다. pure refresh는 세대를 올리지 않는다. reauth는
latch를 푼 뒤 `AuthTransitionRequired`로 전달한다. unit/admission 안 호출자는
실제 작업을 join/종료한 다음 controller를 호출해야 한다. 역순 admission 대기는 없다.

latch의 획득 대기는 제한되지만 획득한 latch에는 만료 시간이 없다. timeout으로
해제하지 않는다. native FD는 여러 engine/process를 배제하고 process death 때
OS가 회수한다. 이것은 물리적 writer 배제이며 인증 정본이나 native auth mirror가 아니다.

## pending / 응답 유실 / 복구

`AuthSessionChange` 또는 `AuthTransitionRequest`를 retry 간 보존한다. 같은 op가
pending이면 observation만 반환하고 외부 effect를 다시 실행하지 않는다.
완료 receipt는 같은 descriptor·현재 generation·external tag를 재검증한다.
T_begin 응답 불명 때 effect를 시작하지 않고 같은 op의 결과를 재발견한다.

`finishObservedPending`은 보호/latch를 다시 얻고 이미 적용된 세션 및 준비 결과를
검증하는 명시적 finalization이다. 외부 effect 재실행 API가 아니다. 이를 확인할 수
없으면 `prepare(..., recoverPending: exactSnapshot)`으로 명시적 재인증/로그아웃
계획을 만들고 새 op/g로 복구한다. 기존 finalizer는 새 pending을 지울 수 없다.
정상 prepare는 pending을 덮어쓰지 않는다. 시간 경과/lease 만료/reopen으로 stable로
바꾸지 않는다. 보관한 plan을 잃었거나 검증할 수 없으면 Wait를 유지한다.

signed int64 상한에서는 `AuthCapacityWait`, 저장소 오류는 `AuthStorageWait`,
나머지 권한 부재/불일치는 code가 있는 `AuthFenceWait`다. 권한 감소/wrap/기본 0은 없다.

## 검증 범위

`test/community/auth/`는 실제 파일 SQLite, 별도 connection/isolate, Completer,
SQL 및 secure/native 경계 probe로 A01–A17/A20–A28의 공통 서비스 oracle을 검사한다.
G5/G6/G14/X1–X5/lease 이름의 시험은 공통 SQL stage fixture다. M2 실제 Pass/Job/run
시험과 M1f scheduler T04/T10/T33/T37/T38/T42는 해당 소비자의 통합 검증이며 이 fixture로
대체하지 않는다. M3b 실제 H/Q/처분/cursor A18/A19는 M3b authority 소비 브랜치에서 검사한다.
기존 인증/화면/#23 시험은 명시적 protocol adapter만 추가하고 기존 보존/거절 단언은 유지한다.
protocol adapter는 ticket이나 canonical authority를 발급할 수 없다.

제품 M3b 입구처럼 스스로 unit을 열어야 하는 소비자는
`AuthCommitFenceBindings.businessUnits: AuthBusinessUnitProvider`를 사용한다.
이는 인증 정본/기본 grant가 아니라 M1f actual-unit 실행 adapter다. 소비자는
#23 sync admission을 먼저 얻고 `withUnit(dbUuid, body)`를 호출한다.
이미 unit 안이면 `SyncOperationAdmission.ownsCurrentSync`인 경우만 재사용한다.
unit을 잡은 뒤 새로운 admission을 기다리는 경로는 거절한다.

추가 writer 전수: `SecureStorageMigration.resetForReauthentication`의 native private
preference 초기화/`deleteAll`도 공통 logout producer 안에서만 수행한다.
`ReportProvider.resetConfig`는 mode/settings effect 전에 canonical logout을 완료하고,
전환 Wait를 삼켜서 초기화 성공으로 보고하지 않는다.

`AuthWriteContext.requireBoundExecutor(tx,ticket)`는 같은 executor/실제 수명에 속한
SQL helper인지를 동기 확인한다. 실제 Future 종료 뒤 남은 child zone에서도 거절하며,
canonical auth/scope의 전후 검사를 대신하는 bool 권한 API가 아니다.

검수 보완: 설치·시작 복구·release gate의 정본은 `authfence-release-gate.md`다.
공통 scope는 local/dataset/fingerprint/connection/grant/writer/state로 한정한다.
verified_at/inactive_reason/policy/source 표시는 식별 scope가 아니며 각 stage가 필요한
정책 전제는 해당 SQL rules가 별도로 검사한다. `withAuthWrite`/`writeSql`은 SQLite
DatabaseException만 StorageWait로 분류하고 다른 소비자 예외는 원형으로 보존한다.
