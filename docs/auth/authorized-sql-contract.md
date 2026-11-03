# Authprod 단계1: 고정 API와 소유 인계

Astra 확정 계약 `reports/authprod-contract-astra.md` SHA256
`498f1ad4032003aff9681ef2568f10cf4261da147d8104707c56a6229aa954a5` §1~§6을 따른다.
단계1은 타입·제품 delegate·준비 수명 기반을 고정한다. 기존 M2/registry의 제품 전환이나
D69/D71 출고 합격을 뜻하지 않는다. consumer 이전은 단계2에서 수행한다.

## 공통 import와 타입

`community/auth/authorized_sql.dart`가 새 계약의 정본이다. 옛
`catchup/auth_fence_port.dart`는 consumer 이전 전까지 남아 있으며, 옛 DTO/서명은 새 제품
adapter에서 받지 않는다. 단계2에서 그 import를 새 정본의 export로 교체한다.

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
단계2 제품 runner가 이를 채운다. 새 registry는 없으면 Wait하며 raw fallback을 만들지 않는다.
원 opaque view는 `context.authSession!.ticket`, runner는 `context.writeRunner!`다. 기존
`context.auth`의 옛 타입은 단계2에서 같은 새 interface로 이전한다(읽기 필드 이름 동일).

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
