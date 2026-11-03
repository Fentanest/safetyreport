# Authprod 단계1: 고정 API와 소유 인계

Astra 확정 계약 `reports/authprod-contract-astra.md` SHA256
`498f1ad4032003aff9681ef2568f10cf4261da147d8104707c56a6229aa954a5` §1~§6을 따른다.
단계1은 `36615200`에서 타입·제품 delegate·준비 수명 기반을 고정했다. 단계2는 이 API로
M2·slice 소비와 제품 등록을 이전한다. D71의 다섯 유닛/store API·registry는 sol-m1c의 별도
소유이며 양쪽 고정 커밋을 합친 검수 전에는 D69/D71 전체 출고 합격으로 해석하지 않는다.

## 공통 import와 타입

`community/auth/authorized_sql.dart`가 새 계약의 정본이다. 옛
`catchup/auth_fence_port.dart`는 새 정본의 export shim이다. 옛 DTO/서명은 제품 adapter에서
받지 않는다. phase 문자열은 진단/fixture 상수일 뿐 별도 인증 SQL 검사기가 아니다.

```dart
typedef AuthSqlAction<T> = Future<T> Function(
  Transaction tx, core.AuthWriteContext writeContext);
typedef UnitSqlRunner = Future<T> Function<T>(AuthSqlAction<T> action);
typedef WriteRunner = Future<T> Function<T>(
  AuthTicket ticket, AuthSqlAction<T> action);
typedef AuthFenceFactory = AuthFencePort Function(CommunityStore store, String dbUuid);
```

`AuthTicket`은 dbUuid/authGeneration/ownerId/loginInstance/scope의 읽기 interface다.
공개 DTO 생성자는 없고 제품 구현은 private wrapper에 원 core ticket·발급 adapter·DB·execution을
보존한다. 임의 구현/다른 adapter/다른 execution ticket은 permit 전에 거절한다.

`AuthFencePort`는 다음 세 연산을 제공한다.

- `captureTicket(reader, required execution, required scope)`
- `withAuthWrite(ticket:, execution:, action:)`
- `checkInTx(tx, ticket, writeContext)` → `Future<void>`, 실패 throw

`ProductAuthFence`가 core capture/requireAuthInTx/withAuthWrite에 위임한다. SQL auth 검사나
세대 정본을 복사하지 않는다. M2의 여섯 요청 키는 원 core snapshot 한 개에서 투영하여
정확한 타입·값으로 비교하고 immutable view를 만든다. 명시 `{}` view도 core 전체 snapshot
검사를 유지한다. M2가 `{}`를 쓰도록 허용하는 뜻은 아니다.

`AuthBusinessWriteDeclined`는 action이 실제 false를 반환해 core가 rollback/Close한 정확한
write_declined만 나타낸다. 업무 bool helper 바깥에서만 false로 되돌린다. Box(false) 통과는
없다. storage/native cleanup 실패는 이 값으로 바꾸지 않는다. `AuthSqlInvocation.deny`는
단일 tx의 실패를 봉인하므로 explicit auth/domain check를 caller가 잡아도 commit하지 않는다.

## 준비·실행 수명

`PreparedAuthUnit.launch<T>`의 고정 인자는 `enter`, `authority`, `reader`, `scope`, `body`,
`track`이다. `enter`는 실제 native entered owner 안에서 core execution과 actual children을
제공해야 한다. observer는 이 callback을 실행하지 않는다. `track`은 원 actual Future를 첫
외부 호출 전에 등록한다. 이 helper가 native grant를 만들거나 End를 추정하지는 않는다.

- `prepared`: 캡처한 opaque view. 같은 execution의 실제 Future는 열린 채 Start/Skip 대기.
- `start()`: 준비 뒤 body callback을 그 원 zone 안에서 호출한다.
- `skip()`: 새 호출을 봉인하고 미시작 body를 건너뛴다. 이미 실행 중이면 새 write만 막고 actual을 join.
- `actual`: body/원 writer·Close/children 및 enter owner의 실제 정리가 끝날 때만 settle.

`PreparedAuthGroup.prepare(() => launch(...))`는 생성 순서대로 ticket DB/generation/owner/login을
비교한다. 하나라도 실패하면 seal/start를 허용하지 않는다. `seal()` 뒤 `runNext()`가 고정
순서로 Start한다. controller는 반드시 finally에서 `close()`하여 모든 미결정 task를 Skip하고
실제 Future를 전부 join한다. cleanup error는 성공으로 바꾸지 않는다. `tickets`는 같은 원
view이며 완료 후 due/RetryPlan의 읽기 자료일 뿐 write capability가 아니다.

`UnitAuthSession`의 `write` tear-off가 `UnitSqlRunner`다. SQL helper는
`UnitAuthSession.current!.requireInTx(tx, wc)`로 같은 원 ticket의 core 검증을 받는다.
이 helper는 seal 뒤 이미 진행 중인 원 SQL에는 유효하나 wc 종료 뒤에는 거절한다. 각 원 writer Future를 action보다
먼저 등록하고, body 종료/취소 뒤 신규 호출을 거절하며 원 actual SQL/Close와 children을 join한
후 execution을 닫는다. timeout 결과로 등록 Future를 바꾸지 않는다. body SQL 안에서 capture,
중첩 writer, 다른 executor/context를 사용하면 거절하며 caught denial도 tx 실패로 남긴다.

## sol-m1c registry/store 연결 표면

`SliceContext`에 additive `authSession`, `writeRunner`, `execution` 표면을 고정했다.
제품 runner가 actual body에서 이를 채운다. 새 registry는 없으면 Wait하며 raw fallback을
만들지 않는다. 원 opaque view는 `context.authSession!.ticket`, runner는
`context.writeRunner!`다. `context.auth`도 같은 원 opaque 객체이며, due에서는 그 읽기 view만
남고 authSession/execution/writeRunner가 없다.

`slice_auth_services.dart`의 `SliceAuthServices`는 store/dbUuid/authority/sessionReader를
고정한다. `resolve(store:, dbUuid:, factory:, reader:)`는 Dart 객체만 만들며 DB·설치·새 driver를
열지 않는다. 호출은 검증된 Running driver 아래다. absent factory/reader일 때만 Unavailable을
쓰고, 등록된 factory의 오류를 fallback으로 숨기지 않는다.

V3 helper는 `product_auth_fence.dart`에 있다.

- `authorizedV3State(tx:, writeContext:, ticket:, scope:, transactionCurrent:)`: SQL 안의 bound view.
- `authorizedV3StateRoot(database:, ticket:, write:, scope:, transactionCurrent:)`: unit body의 root view.

bridge만 원 core ticket을 unwrap하고 같은 tx/wc로 전달한다. root atomic/init/write/remove는
주입 runner로 가고 helper 안에서 새 permit/tx를 만들지 않는다. `transactionCurrent` 거절은
실패 봉인으로 합성된다. root factory를 SQL helper 안에서 새로 열지 않는다.
`CampaignStore`·`v3/persistence.dart`는 sol-m1c 소유이며 이 단계에서 수정하지 않았다.

## 시험 범위

`test/support/authorized_sql_fixture.dart`는 실제 ProductAuthFence + AuthCommitFence + file SQLite를
쓴다. session/native transport만 대역이며 SQL auth validator는 복사하지 않는다. 별도 native
unit owner의 실행/정리는 단계2에서 실제 M1f adapter/원장과 결합해 검증한다.

기반 시험은 immutable scope·opaque/foreign/expired 거절·원 tx/wc·caught denial rollback·false와
cleanup 구분·원 timeout Future·Start/Skip·취소/관찰/등록 실패·원 view 보존을 검사한다.
M2 G5/G6/G14/X1~X5/A09/A28 및 다섯 unit 실제 API/registry AP13~AP24 전체는 이후 결합 게이트다.

## 단계2 제품 경로

앱·Worker entry는 기존 credential bootstrap 등록과 함께 `registerAuthProductConsumers()`를
호출한다. 등록은 lazy factory/실제 external session reader/standalone entry 함수만 설정한다.
`ConsentCatchup.engine`은 store별 lazy bridge 또는 driver가 준 같은 services authority를
소비한다. ticket 발급 issuer는 그 원 객체에 고정하고 새 DB UUID에 재사용하지 않는다.

standalone v3는 설치를 입구에서 확인하고 이미 검증한 같은 Controller의 store/DB UUID를
실제 `M1fAuthBusinessUnits.withNamedUnit('U-M2', ...)`에 결합한다. slice 내부는 이 entry를
재호출하지 않고 원 prepared execution/ticket을 전달한다. 미공급은 Wait이며 v2 frozen 경로와
protocol 선택은 바꾸지 않는다.

M2 `_wtx(ticket, sql)`는 주입 writer만 쓰고 같은 tx/wc에서 core check와 기존 업무 검사를
합성한다. 직접 transaction fallback은 없다. SQL guard 실패는 throw/rollback이고,
_supersedeJob/_markPassDone의 CAS false만 core rollback/Close 뒤 false로 매핑한다.
lease cleanup도 원 ticket과 같은 writer를 쓰며 storage 실패는 wait(storage)다.

slice는 원 child owner에서 capture→Prepared→Start/Skip을 실행한다. 모든 ticket의
DB/generation/owner/login이 맞기 전에는 gate/body가 실행되지 않는다. gate false/backoff는
body/outcome 저장 0이며 준비 owner만 정상 종료한다. 첫 body 순서와 retry 하한·원 ticket의
final due/RetryPlan 의미는 유지한다. `ControlExecutor.withAuthWrite`도 동일 unit session의
core writer에 위임하며 바깥 withWrite/중첩 transaction을 만들지 않는다.

`OwnershipBroker.actualChildrenClosed`는 미확인 write Close/child End가 있는 상위 owner의
End/driver finalize를 보류한다. 원 cleanup만 재시도하며 timeout/outer Future 완료를 실제
종료로 승격하지 않는다. low-level native controller 시험의 metadata port는 명시적 test
fixture로 분리했고 SQL authority를 항상 거절한다. 제품 경로에 이 fixture fallback은 없다.

## 추가 F1/F2

staging `_configure`의 auth service 인스턴스와 canonical session transition provider는
서로 다르다. staging main은 로그인 전에 app과 같은 bootstrap/consumer 등록을 하고 load로
ensureInstalled를 실행한다. background wrapper도 동일 등록을 한다. `registerStagingAuthProduct`
자체는 I/O0이다. 직접 StagingAuthService를 만드는 프로토콜 시험은 명시 fixture provider를
쓰며, 별도 flavor 결합 시험이 실제 product bootstrap/controller 로그인·확인·재시도를 검사한다.

ownership O01은 50ms가 지나기를 가정하지 않는다. 실제 body 진입 Completer를 timeout과
함께 기다리고 child gate를 닫기 전 Running/End 금지, 닫은 뒤 actual join·정상 End를 검사한다.
실패 시에도 원 Future를 join한 뒤 fixture를 정리한다.

v2 legacy `schedule`·`reshareMissing`의 raw `store.transaction` 경로는 공통 auth fence 밖에 있으며, 이번 v3 authprod 계약에서 변경하지 않았다.
