# community-canonical-v3 (D6 확정)

v2 codec를 변경하지 않는다. null, boolean, string, safe integer(±9007199254740991), array, string-key object만 허용한다. -0, 소수, NaN/Infinity, undefined, sparse array, 순환, 비평범 객체, NUL·짝 없는 UTF-16 surrogate는 거절한다. JSON 중복 키도 거절한다.

키는 UTF-16 code unit 오름차순. 배열 순서 유지. Unicode 정규화 금지. 따옴표/역슬래시는 escape, BS/TAB/LF/FF/CR은 \b/\t/\n/\f/\r, 나머지 U+0001..001F는 소문자 4자리 \u escape. slash·U+2028/2029·기타 Unicode는 원문 UTF-8. 공백/BOM/끝 개행 없음. 숫자는 부호 있는 10진 정수, 지수/선행 0 없음.

## 서명 입력

`canonicalV3({canonical:"community-canonical-v3",method:"POST",route:<서버가 결정한 정확한 경로>,body:<요청에서 아래 두 경로만 제외>})`의 UTF-8을 서명한다.

- 최상위 `signature`
- `events[*].raw.body`

그 밖의 raw.sha256/size/fetched_at/source, 보충값·observation 및 해시, 모든 메타데이터·purpose·scope·epoch·revision·run_id·sequence·cursor는 포함한다. 서버는 받은 raw.body의 UTF-8 바이트 SHA-256과 크기를 재계산하고 서명된 raw.sha256/size와 비교한 뒤 저장한다. 원문 문자열을 JSON으로 다시 직렬화해 raw 해시를 만들지 않는다.

route는 `/community-ingest-v3`로 시작하며 프록시 `/functions/v1` 접두사는 제외한다. suffix 경로·challenge ID까지 정확히 포함한다. 예: `/community-ingest-v3/campaign/manifest`, `/community-ingest-v3/challenge/<uuid>/respond`.

요청 digest = 서명 입력 바이트 SHA-256 lowercase hex. 다른 내용의 raw.body에 같은 서명을 붙여도 raw 해시 재계산에서 거절한다. 서명 입력의 두 제외 경로는 임의 확장하지 않는다.

## account_control_revision (D90)

서명 대상 요청(envelope·manifest page·manifest commit·reconcile·challenge respond)은 최상위 필수 `account_control_revision`(정규 십진 문자열)을 가지며 위 서명 입력에 **그대로 포함**된다(제외 경로 없음). 값은 본인 ownership-status의 `account_upload.revision`을 같은 snapshot의 제외/reupload 목록을 적용한 뒤 쓴다. 서명 없는 `challenge/received`와 v2 raw 업로드는 인증된 body/요청 digest에 포함한다. 서버는 최종 쓰기 tx에서 정확히 같은 값인지 비교한다. 자세한 규칙은 ownership-common-v2.rpc.json `account_control_binding`.

## 키·재시도·nonce

Android Keystore ECDSA P-256, SHA-256, SIGN. wire signature는 r||s 각 32바이트 IEEE-P1363 64바이트의 base64url(no padding). Java DER 출력은 앱에서 변환. 서버는 DER를 받지 않는다. 공개키는 public JWK kty/crv/x/y 네 필드만. 지문 = 네 필드 canonical SHA-256 hex. setUserAuthenticationRequired(false); setUnlockedDeviceRequired를 켜지 않는다. 재부팅 후 첫 잠금 해제 전 키 접근 불가는 재시도 대기다. 키 소실 후 새 키는 새 Integrity 증명으로만 등록하고 기존 receipt는 유지한다.

request_id는 계정 범위에서 유일. 같은 ID+같은 digest는 저장 ACK/challenge를 그대로 반환한다. 같은 ID의 다른 digest는 409. sequence는 session_id 안에서 유일하며 **연속·순서 도착을 요구하지 않는다**. 동일 session/sequence 다른 digest는 409. 세션 변경 시 새 request_id·sequence·서명, 원문 event_id는 유지한다. request_context는 서명 검증 전 request_id/sequence를 선점하거나 데이터를 쓰지 않는다.

nonce scope는 서버가 확인한 account/purpose/policy version+hash(consent) 또는 connection/dataset/grant/epochs(upload), auth session, key fingerprint, nonce를 묶는다. Edge가 canonical SHA-256을 계산하고 그 32바이트의 base64url을 Google requestHash로 제공한다. **운영 digest 계산은 TS/Dart에서만** 하며 Postgres jsonb/Python 재직렬화로 재계산하지 않는다. Python 벡터 생성기는 독립 시험 oracle일 뿐이다.

Google decode 결과는 token hash에 귀속한다. 같은 요청/digest 재시도만 저장값 재사용, 다른 요청의 같은 token 거절. 토큰 원문은 DB RPC/로그에 전달하지 않는다. client_reported_device와 verified_verdict 출처를 구분한다.

공용 벡터는 코덱·schema-valid envelope/manifest/challenge 서명·page/manifest/target 해시·실제 P-256 JWK 지문·nonce hash를 포함한다. TS/Dart 실실행:

manifest/reconcile commit에서 DB가 검증하는 canonical bytes는 Edge TS가 생성한 문자열 그대로다. DB는 현재 JSON 값과의 동일성을 검사하고 전달된 UTF-8 bytes의 SHA-256만 계산한다. jsonb를 다시 직렬화한 결과를 wire digest로 사용하지 않는다. DB 내부 증거 변경 감지용 fingerprint는 공개 target_sha256과 별도다.

```
npm test -- tests/v3
dart run scripts/v3/check_vectors.dart
python3 scripts/v3/check_schemas.py
```
