# AuthCommitFence 통합·복구 반입 게이트

검수 기준: `reviews/authfence-f1a38c18.md` P2-2/P3-3,
Astra 정본 SHA256 `2d1fc60cf4828f2e58aa2d5071a47ab73364fd625059f74fc4fc6500927064a6`.

이 공통 브랜치 단독으로 인증 기능의 제품 통합 완료나 릴리스를 승인하지 않는다.
다음 항목이 **같은 release candidate**에 들어가고 해당 소비자 검수를 통과해야 한다.
총괄이 팀 ledger/decisions 정본에 이 게이트를 등록한다(구현자는 status로 인계).

1. M1f native stop/drain/unit/protected 구현 및 실제 종료 추적.
2. M1f가 기존 community.db의 canonical `meta.db_incarnation`을 bootstrap/검증하고,
   실제 unit/protected adapters를 `AuthProductResources`로 제공하는
   `AuthCommitFenceBindings.productBootstrap`을 앱/Worker entry에서 등록.
3. `CommunityAuthService.load()` → `AuthProductLifecycle.start()`가 위 resources를
   실제 제품 binding에 설치하고 pending 복구를 수행하는 시작 경로.
   초기화/세션 변경 입구도 `ensureInstalled()`를 사용한다.
4. 실제 native와 연결한 crash/reopen → pending 관측 → 검증된 복구 또는 새 명시적
   로그인/로그아웃 → 로그인 가능 조합. 공급 부재/불명 pending에서 credential mutation 0.
5. M2 실제 G5/G6/G14/X1–X5/A09/A28, M3b 실제 A18/A19,
   M1f T04/T10/T33/T37/T38/T42 및 #23 회귀. 공통 SQL fixture로 제품 검증을 대체하지 않는다.

공통 서비스는 native provider를 임의 bool로 만들거나 DB UUID/auth 세대를 발급해
등록하지 않는다. 아직 M1f가 공급하지 않은 경로의 활성 세션 변경은 typed Wait다.
`productBootstrap`은 이미 검증한 같은 DB 주소와 실제 adapters를 넘기는 설치 경계이며,
별도 인증 정본/거울/permission grant가 아니다. 설치만으로 업무 권한을 발급하지 않는다.

## 시작 복구

`ControllerSessionTransitions`는 자기 pending op의 context 비활성화, 외부 effect,
외부 session 결과 확인이 모두 끝났을 때만 같은 DB에 versioned preparation receipt를
남긴다. receipt에는 DB 주소/g/op/descriptor만 있으며 credential은 없다.

시작 시 session이 존재하는 것만으로 stable을 만들지 않는다. 같은 op의 receipt와
현재 external owner/tag/결과, context 준비를 검증할 수 있으면 `finishObservedPending`만
호출한다. effect는 재실행하지 않는다. 확인할 수 없으면 pending 그대로 재로그인을
안내한다. 사용자가 확정한 새 로그인/로그아웃/모드 초기화/secure reset만
`explicitRecovery`로 현재 pending 전체 stamp를 CAS하고 새 op/g로 복구할 수 있다.
동일 intent 재시도는 같은 plan을 유지하여 effect를 반복하지 않는다.
공식 계정 변경은 #23의 personal 준비/receipt 복구가 필요하며 공통 시작 복구가 추정하지 않는다.

## ordinary 제품 포트 배선

앱·Worker·staging entry는 bootstrap 등록과 같은 위치에서 lazy AuthFenceFactory/실제
AuthSessionReader/standalone M2 unit entry를 등록한다. M2와 slice는 별도 SQL auth checker나
공개 DTO 권한을 쓰지 않고 opaque 원 ticket·unit execution·core writer를 사용한다.
준비/Start/Skip·writer 및 인계 API는 `authorized-sql-contract.md`가 설명한다.

⑤의 M2는 실제 ProductAuthFence + AuthCommitFence 기반으로 G5/G6/G14·X1~X5·A09/A28을
검증한다. 단, D71의 다섯 unit/store API는 별도 담당자 커밋과 합친 후보에서 AP13~AP24를
검증해야 한다. 호스트 transport/참조 원장은 실제 native 기기 crash/reopen 검증을 대체하지 않는다.

## 시작의 typed Wait와 재설치

`CommunityAuthService.load()`는 `AuthProductLifecycle.start()`의 공급 부재 및
`AuthFenceWait`(`AuthStorageWait` 포함)를 UI의 reauth/대기로 처리한다. 앱·staging의
`Future.wait` 시작 join을 이 typed Wait로 중단하지 않는다. 설정이 없으면 unconfigured를
유지하며, 이미 진행 중인 로그인/candidate는 기존 load 규칙대로 보존한다.

이 경로는 credential·pending login·canonical auth 행을 지우거나 고쳐 설치를 성공시키지
않는다. 현재 자료는 표시용으로만 읽고, raw/credential이 불명이어도 connected로 추정하지
않는다. 예상하지 않은 프로그래밍/비계약 예외까지 성공으로 바꾸지는 않는다.

설치 실패는 기존 single-flight `finally`에서 비워지므로 다음 load/명시적 세션 변경 입구가
`ensureInstalled()`를 재시도한다. 공식 계정 변경도 admission·native 보호·개인 DB 효과 전에
이를 호출한다. 입구의 직접 설치/인증 변경은 계속 typed Wait를 전달하며, 시작 UI의 흡수를
업무 권한이나 pending 해소로 사용하지 않는다. UUID 불일치 검사는 그대로이고 새 UUID를
발급해 맞추지 않는다. M2 제품 포트의 capture/실행/writer 합성은 별도 계약 게이트다.

## provider 없는 초기화

secure session key가 **실제로 없음(null)**이 확인되면 mode/config cleanup은 활성
credential 변경 effect를 호출하지 않고 진행한다. 빈 문자열·손상·reauth session도
존재하는 자료이며 Wait다. 저장소 읽기 실패를 없음으로 바꾸지 않는다. 이 경로는
업무 ticket/인증 행을 만들거나 pending을 해소하지 않는다.
secure-storage 전체 초기화도 readAll이 실제 빈 경우에만 삭제 없는 readiness 처리가 가능하다.
활성/불명 credential이 있으면 M1f 보호 producer 없이 삭제하지 않는다.

## 지원 플랫폼과 보호 구간

제품 README의 배포 범위는 **Android 앱(Android 7.0 이상)**이다. 실제 수명 session
latch는 Android native FD 구현이다. iOS/web/desktop credential writer는 현재 지원하지
않으며 명시적인 `session_latch_unsupported_platform` Wait다. 만료 DB lease나
무잠금 fallback으로 조용히 지원하지 않는다. 향후 지원 시 동일 실제 수명·다중
engine/process 배제 구현과 검증을 먼저 추가한다.

logout은 로컬 폐쇄/삭제/T_finish와 실제 자원 종료 후, 원래 token에 대한 원격
local-scope logout을 best effort로 수행한다. HTTP 대기 중 admission/latch/보호 permit/
barrier를 붙잡지 않으며 늦은 응답이 새 세션을 삭제하지 않는다.

## M6 참고: 비차단 P3 관찰

`reviews/authfence-7a523497.md`의 P3-A/B는 아직 남아 있다. 아래는 현재 동작의
관찰 절차이며 위 반입 게이트 5항목이나 합격 조건을 추가·변경하지 않는다.

| 항목 | 현재 동작 | M6에서 기록할 조건 |
|---|---|---|
| P3-A | provider 미설치 + session null인 cleanup은 ensureInstalled보다 먼저 반환한다 | productBootstrap은 등록됐으나 load 전인 Worker, 다른 isolate의 login이 session 저장 전인 상태에서 mode clear. pendingLoginKey/consumedCallbackKey의 존재 여부와 bootstrap 호출 여부를 관찰 |
| P3-B | bootstrap 예외가 start → load 밖으로 전파된다 | 등록한 bootstrap이 실패할 때 앱 시작·설정 진입·Worker 호출자의 예외 처리와 화면/작업 종료를 관찰. 실패를 인증 성공으로 승격하지 않는지 확인 |

기록에는 준비 단계·키의 존재 여부·예외 타입만 사용한다. credential/키 값·owner·신고
원문은 남기지 않는다. 이 문서 정리로 두 P3가 해소되었거나 실제 M1f 조합을 시험했다고
표기하지 않는다.

후속 코드 후보는 bootstrap을 먼저 실행할 때의 빈 세션 cleanup 실패 정책(P3-A),
bootstrap 예외 정규화 및 load의 unavailable 처리(P3-B)다. 각각 호출 순서·예외/반환
의미가 바뀌므로 이번 정리에 포함하지 않는다. 별도 의미 결정과 소비자 검증이 필요하다.
