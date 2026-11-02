# M1d + M1e: qack copy 처분과 GC D7

M1d GC의 해결 증거/참조/보존 기간/실행권한을 모두 통과한 뒤, M1e 활성 정책의 qack 삭제에는 **동일 S/K/현재 저장 bytes**의 처분도 필요하다. 팀 GC 정본 §8/D7이 기준이다(SHA-256 `c19773eeb58d7fd0288d5d5b26caef548cc24f3fe1414130d80ae1e9f8edec38`). 이 어댑터는 GC의 다른 조건이나 challenge의 네트워크 성공을 증명하지 않는다.

## 처분 생산

`V3ChallengeJoin.recordQuarantined`와 recovery sweep의 qack 경로는 `recordQuarantinedDisposition`을 공유한다. SQL writer transaction에서 실제 qack 원문을 읽고 strict JSON object로 판독한 뒤 그 **원문**에 대한 S3 처분과 아래 `qack_copy`를 **같은 chdisp 행**으로 저장한다. caller가 전달한 map이 오래되었거나 null이어도 저장된 copy가 우선이다.

```json
{
  "kind": "untrusted",
  "reason": "had_challenge",
  "qack_copy": {
    "schema_version": 1,
    "producer": "quarantined_copy",
    "state_scope": "<S>",
    "ack_key": "qack:<K>",
    "sha256": "<SHA256 of original stored UTF-8 bytes>",
    "bytes": 123
  }
}
```

`reason`은 실제 copy의 challenge가 non-null이면 `had_challenge`, 아니면 `no_challenge`다. S3는 untrusted 처분만 만들고 queue/HTTP는 만들지 않는다. 손상·중복 key·객체가 아닌 copy/디코드 오류 표지는 undecodable로 기록하고 copy 권한을 부여하지 않는다. copy는 최대 3MiB로 읽으며 초과 행도 undecodable이다. map을 재직렬화한 digest나 challenge 본문의 digest를 원 ACK copy의 digest로 대신하지 않는다.

`SqlV3State`가 이미 transaction executor를 가지면 그대로 재사용한다. Database handle로 호출하면 atomic writer tx를 연다. 별도 연결/중첩 transaction을 만들지 않는다. ACK 저장을 포함하는 외부 tx가 실패하면 chdisp와 copy binding도 함께 rollback한다. SQL 기반 atomic 보장이 없는 상태는 역사 처분을 남길 수 있어도 copy 권한은 만들지 않는다.

chdisp는 계속 write-once다. 기존 행이 있으면 형식 오류·legacy·미결합 여부와 관계없이 **대체·보충하지 않는다**. ACK 없이 미리 기록한 처분 뒤 첫 qack이 생겨도 그 옛 처분은 새 copy를 허가하지 않는다. 정착/복구 코드가 다시 호출되어도 사후 binding backfill은 없다. 기존 미결합 chdisp에는 승인된 별도 migration이 없으므로 D7 Keep을 유지한다.

## 삭제 시 소비

`m1eChdispGateForGc(DatabaseExecutor tx, String scope, String eventId)`를 `ReconcileGc(challengePolicy: GcChallengePolicy.requireDisposition, chdispGate: m1eChdispGateForGc)`로 공급한다. adapter는 유효 S/UUID4를 확인한 뒤 **현재 삭제 tx의 같은 executor**로 읽는다. 다른 DB 연결이나 과거 조회 cache는 사용하지 않는다.

`StoredChdispGate`는 strict chdisp object와 현재 qack 원문을 읽어 아래 조건을 AND 검사한다.

1. 알려진 disposition kind 및 id/reason의 정확한 타입. 현재 qack copy producer는 `untrusted`, id 없음, 실제 copy와 일치하는 reason만 허용한다.
2. `qack_copy` 6필드의 정확한 타입/버전/producer/S/ack key. 정수 필드에 float·bool·문자열을 승인하지 않는다.
3. 현재 qack이 유효한 strict object이며 디코드 오류 표지가 없다.
4. 현재 원문 UTF-8 바이트 수와 SHA-256이 처분 당시 값과 정확히 같다. JSON 의미가 같아도 공백/키 순서가 다른 raw는 다른 copy다.

chdisp 읽기는 16KiB로 제한한다. 형식 불명·중복 key·unknown kind/version·누락·잘못된 id/reason·손상 provenance는 false/Unknown이다. M1d는 이 후보를 D7 Keep으로 처리하고 뒤 후보를 계속 방문한다. `readChdisp`도 선택 필드의 잘못된 타입을 cast 예외로 올리지 않는다. 실제 SQL 읽기 실패는 false로 바꾸지 않고 M1d의 storage rollback 경계로 전파한다.

D7은 C0~C4 및 D3~D6 뒤에만 호출된다. 새 gcres를 만든 호출은 RecordedOnly이며 gate 호출/삭제는 0이다. qack이 실제 부재인 경우에는 M1d의 기존 삭제 계약을 따르며, callback 미공급이나 정책 Unknown을 비활성으로 해석하지 않는다. 테스트의 비활성 대조는 반드시 명시적 Disabled를 쓴다.

## 시험과 적용 경계

`m1d_m1e_combined_test.dart`는 승인 M1d의 완전한 Scene과 실제 certificate 정착·file DB close/reopen·명시적 SQL 실행권한 대역을 사용한다. 생성/삭제 계수·결정 행·gate 호출 수·gcres pin과 보존 bytes를 단언한다. 실제 S3/sweep의 양성, 늦은 첫 qack·다른 copy·malformed 처분, 선행 GC 조건 거절, SQL 실패·사후 철회 rollback, 뒤 후보 진행 및 GC/sweep/queue/due 소유자 조합을 검사한다.

`m1d_m1e_review_regression_test.dart`는 보존한 외부 검수 probe의 portable 회귀다. 원본 bytes와 원본 실행은 별도로 보존하며, 고정한 portable 입력을 이전 제품/새 제품에 동일하게 적용해 역검증한다. 기존 M1e 양성 fixture는 실제 저장 qack을 먼저 생성하도록 맞추며 통과 단언을 약화하지 않는다.

DB table/wire schema와 M1d GC 구현은 변경하지 않는다. 로컬 chdisp JSON에 추가된 provenance만 소비한다. 실제 AuthCommitFence/native/M1f 제품 공급·다중 연결·실기기 검증을 이 합성 SQL 권한 대역의 실적으로 부르지 않는다.
