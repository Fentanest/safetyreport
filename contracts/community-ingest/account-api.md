# community-account API v1 (auth 레포 구현, 사용자 전용)

`POST {COMMUNITY_SUPABASE_URL}/functions/v1/community-account/{action}`
헤더: `apikey: <publishable key>`, `Authorization: Bearer <사용자 access token>`, `Content-Type: application/json`.
함수는 `verify_jwt = true` 이고 handler 가 다시 `auth.getUser(jwt)` + claims(`role=authenticated`, `aud=authenticated`, `iss`, `session_id`, `is_anonymous=false`)를 확인한다.
본문은 `{"protocol":1, ...}`, 모르는 필드 거부, 8KB 이하. 응답 `Cache-Control: no-store`. 한도: 사용자별 분당 30 요청.
오류: `{"error":{"code","message","requestTraceId","retryable","retryAfterSeconds?"}}`.

| action | 본문(protocol 외) | 성공 응답(protocol 외) | 주요 오류 |
|---|---|---|---|
| `status` | `connection_id?` | 아래 status | `auth_required`(401) |
| `policy` | (없음) | `policy:{version, consent_text_sha256, consent_text}` — 지금 필수 동의 정책의 **본문**(UTF-8 markdown). 중앙이 보내기 전에 본문 해시 = `consent_text_sha256` 을 확인한다 | `auth_required`(401), `server_error` |
| `consent` | `policy_version`, `consent_text_sha256`, `via`(`safetyreport_server`/`mobile_standalone`/`mobile_client`), `accepted: true` | `grant_id`, `policy_version`, `granted_at`, `created` | `kakao_required`(403), `policy_mismatch`(409 + `required_version`), `contributor_suspended`(403) |
| `consent-revoke` | `grant_id`(현재 또는 같은 계보의 이전 grant) | `grant_id`(실제로 철회된 활성 grant), `revoked:true`, `already_revoked`, `lineage_active:false` | `not_found`(404), `stale_grant`(409: 그 계보는 이미 닫혔고 다른 활성 동의가 있음 — status 를 다시 받아 현재 grant 로 요청) |
| `connections` | `source_app`, `source_mode`, `platform`, `device_label`(1~40, relay 규칙), `dataset_key`(64hex), `connection_secret`(base64url 32바이트 — 서버는 sha256 만 저장), `takeover`(bool) | `connection_id`, `writer_epoch`, `superseded_previous` | `official_account_mismatch`(409 + 본인 `bound_dataset_key`), `official_account_taken`(409, 운영자 문의 안내), `kakao_required`, `writer_conflict`(409 + `active_writer:{device_label, platform, source_app, created_at}`), `invalid_request` |
| `connections-rebind` | `connection_id`, `connection_secret` | `connection_id`, `writer_epoch`, `last_accepted_revision` | `not_found`(404, 타인·없음 구분 안 함), `connection_revoked`/`connection_superseded`/`connection_suspended`(409) |
| `connections-revoke` | `connection_id` | `connection_id`, `status:"revoked"` | `not_found` |
| `contributions-delete` | `confirm: "DELETE_MY_SHARED_REPORTS"` | `deletion_id`, `deleted_facts`, `revoked_connections`, `deleted_at`, `official_account_released:true` | `kakao_required` |
| `binding-check` | `dataset_key`(소문자 64hex), `expected_binding_revision?`(UUID) | 아래 묶임 확인 | `auth_required`(401), `kakao_required`/`contributor_suspended`(403), `rate_limited`(429) |

status 응답:
```json
{"protocol":1,
 "gate":{"kakao":true,"consent":true,"can_enter":true,"reasons":[]},
 "policy":{"required_version":"2026-09-26.1","consent_text_sha256":"…"},
 "consent":{"state":"active|none|revoked|outdated","grant_id":"…|null","policy_version":"…|null","granted_at":"…|null"},
 "contributor":{"status":"active|suspended|deletion_pending|none"},
 "connection":null | {"connection_id":"<UUID, 일반 조회에서만>","status":"active|superseded|revoked|suspended","writer_epoch":5,"bound_to_current_session":true,
                      "last_accepted_revision":120,"source_app":"safetyreport","source_mode":"server","dataset_key":"…"},
 "official_account":{"dataset_key":"<64hex>|null","bound_at":"<ISO>|null"},
 "projection":{"ready":false},
 "account":{"fingerprint":"<32hex>","display_name":"…|null"},
 "server_time":"2026-09-26T03:00:00.000Z"}
```
- reasons 값: `user_not_eligible`, `kakao_missing`, `session_missing`, `consent_none`, `consent_revoked`, `consent_outdated`, `contributor_suspended`.
- `fingerprint = sha256("sr-community-account|v1|" + user_id)` 앞 32 hex. user UUID·이메일·토큰은 반환하지 않는다. `display_name` 은 표시용(권한 근거 아님).
- `connection`은 요청한 연결이 **현재 사용자 것**일 때 채운다. 연결 미지정·타인·미존재에는 모두 null을 반환한다.
- 출시된 앱의 일반 조회와 호환하기 위해 요청에 `Cache-Control` 헤더가 없을 때만 `connection.connection_id`에 요청한 본인 연결 UUID를 넣는다. 실시간 조회를 비롯해 `Cache-Control`이 있으면 값과 관계없이 연결 객체에서 이 필드를 생략한다. 기존 상태·세션·동의 필드를 사용하며, 수신 v3 정보를 합쳐도 계정 RPC의 연결을 사용한다.
- status 응답은 `Cache-Control: no-store`다. 성공 응답에 `Vary: Cache-Control`을 붙인다.

정책 불변성(N-03): `private.community_policies` 는 (version PK, consent_text_sha256) 이력이고 한 번 쓴 행은 바꿀 수 없다(트리거로 UPDATE/DELETE 거부). 현재 필수 정책은 `private.community_policy_current` 단일 행이 가리킨다. status·ingest 는 grant 의 **(policy_version, consent_text_sha256) 쌍**이 현재 정책과 둘 다 같을 때만 `active` 로 본다.

동의문은 중앙이 내려준다(2026-09-27): 본문은 `private.community_policy_texts`(해시 PK, 본문 해시 검사, 바꿀 수 없음)에 두고 모든 정책 행의 해시는 이 표를 가리킨다 — 어떤 grant 의 해시로든 그때 보인 본문을 다시 읽을 수 있다.
앱(PC·모바일)은 동의문 본문·해시·필수 버전을 **번들에 넣지 않는다**: `policy` 로 받은 본문의 sha256(UTF-8 바이트)이 `consent_text_sha256` 과 같은지 스스로 확인한 뒤 그 본문을 그대로 보여 주고,
`consent` 에는 그 `version` 과 **자기가 계산한 해시**를 보낸다(서버가 알려 준 해시를 그대로 되돌려 보내지 않는다 — 보여 준 본문과 동의 기록이 어긋나지 않게).
그래서 동의문이 바뀌어도 앱을 새로 배포할 필요가 없고, 바뀐 뒤 기존 동의는 `outdated` 가 되어 새 본문으로 다시 묻는다. 서비스 공개 뒤 문구를 바꿀 때는 새 버전을 발급한다(시험 중인 2026-09-28.1 은 같은 버전으로 본문을 교체했다 — 이전 본문도 표에 남음).

동의 규칙: 카카오 로그인은 동의가 아니다. 앱은 동의 체크(기본 해제) + 계속 버튼으로만 `consent` 를 호출하고, 성공 응답을 받은 뒤에만 완료로 표시한다.
같은 활성 grant·같은 정책이면 멱등(`created:false`). 정책 버전이 바뀌어 다시 동의하면 새 grant 가 이전 grant 의 **계보(lineage)** 를 이어받아 이미 공유한 자료가 계속 공개된다.
사용자가 철회한 뒤 다시 동의하면 **새 계보**가 시작되어 이전 계보로 수락된 fact 는 공개되지 않는다(`reshare` 로만 다시 공유).

연결 규칙: 연결 비밀(`connection_secret`)은 기기에서 만들고 기기 보호 저장소에만 둔다(PC `data/auth` 암호화 저장소, 모바일 secure storage). 같은 사용자 재로그인 = `connections-rebind`(epoch 유지 → 대기 이벤트 계속 전송).
다른 사용자로 로그인하면 rebind 가 `not_found` → 새 사용자로 `connections` 등록, 이전 사용자 대기 이벤트는 보존·전송 금지.
중앙 manifest(S-04, map 의 ingest 함수): `POST {url}/functions/v1/community-ingest/manifest` 본문 `{"protocol":1,"connection_id":"…","after":null|"<64hex>","limit":5000}`(같은 헤더·인증·연결 검사, `Cache-Control: no-store`, 로그에 남기지 않음) →
`{"protocol":1,"dataset_key":"…","writer_epoch":N,"total":T,"manifest_token":"<10진 세대, 예: \"0\", \"17\">","key_prefixes":["<24hex>",…],"next_after":null|"<64hex>"}` — 호출자 소유·연결의 dataset_key·`public_state='completed'` fact 의 `source_report_key` 앞 24hex, 키 순서, 페이지당 최대 5000.
클라이언트는 manifest 를 받는 동안 자기 업로드 lease(`leases('upload')`)를 잡아 자기 업로드로 세대가 바뀌지 않게 하고, `next_after` 가 null 이 될 때까지 받고, **모든 페이지의 manifest_token(`^[0-9]+$` — 그 dataset 의 완료 key 집합이 바뀔 때마다 같은 트랜잭션에서 증가하는 세대 번호, fact 표 트리거로 유지; 빈 dataset 은 `"0"`)이 같고** 받은 개수 = total 이고 중복이 없을 때만 `server_completed` 를 한 트랜잭션으로 교체한다. 토큰이 바뀌면 처음부터 다시(최대 3회), 그래도 실패하면 교체하지 않고 수집을 시작하지 않는다(`manifest_unavailable`).
철회 규칙: `consent-revoke` 는 주어진 grant 가 속한 **계보의 활성 grant** 를 철회한다(정책 갱신으로 대체된 옛 grant ID 를 보내도 사용자가 보는 동의가 실제로 철회됨). 삭제 규칙: `contributions-delete` 는 공유 fact 삭제 + 신고 identity tombstone + 삭제 fence(그 시각 이전 captured_at 이벤트 거절) + writer 연결 전부 폐기 + 공식 계정 바인딩 해제. 앱은 성공 응답 뒤 로컬 outbox 의 대기 행을 모두 `blocked:deleted_by_user` 로 바꾸고 새 연결 등록부터 다시 시작한다.

`dataset_key = sha256("safetyreport-dataset|v1|" + 공식 로그인 ID 소문자·앞뒤 공백 제거)` — 클라이언트 주장값(증명 아님), writer 충돌 제어와 fact 네임스페이스용.


## 공식 계정 양방향 1:1 바인딩 (2026-10-06)

카카오 사용자 하나에 안전신문고 dataset 하나, dataset 하나에 카카오 사용자 하나만 허용한다.
`status.official_account`는 호출한 사용자 본인의 바인딩만 반환한다. 미바인딩은 실제 JSON null 두 개다.
별도 `binding-check`는 아래 계약에 따라 연결 충돌에 필요한 가린 정보만 반환한다.

| 오류 코드 | HTTP / retryable | message (정확한 서버 문구) |
|---|---|---|
| `official_account_mismatch` | 409 / false | `This community account is bound to another official account. Delete shared reports before changing accounts.` |
| `official_account_taken` | 409 / false | `This official account is already bound. Please contact an operator (운영자에게 문의해 주세요).` |

앱 화면 문구는 아래 각 경우의 한국어 안내를 쓴다(서버 문구를 그대로 보이지 않는다).

`connections`는 등록과 같은 트랜잭션에서 다음 조건을 검사한다.
- 사용자와 dataset 모두 미바인딩: 바인딩 생성 후 연결 등록.
- 같은 사용자와 dataset: 기존 writer 규칙 적용(takeover는 같은 사용자/같은 dataset에만 적용).
- 사용자가 다른 dataset에 바인딩됨: HTTP 409 `official_account_mismatch`, `error.bound_dataset_key`는 본인의 키만 반환 가능.
  사용자 문구: “연결된 안전신문고 계정과 설정이 다릅니다. 바인딩된 계정으로 되돌리거나, 기존 데이터를 백업·초기화하고 새 계정으로 시작하세요.”
- dataset이 다른 사용자에게 바인딩됨: HTTP 409 `official_account_taken`. 상대 정보 없이
  “이 안전신문고 계정은 이미 다른 카카오 계정에 연결되어 있습니다. 운영자에게 문의해 주세요.”

변경은 경고·개인 DB 백업 검증 → `contributions-delete` → 로컬 신고 자료 초기화 → 새 설정 저장 → 새 `connections` 순서다.
삭제 응답의 `official_account_released:true` 확인 전에는 개인 DB를 비우지 않는다. 삭제 응답 유실 후 재요청을 허용하며
삭제 fence·연결 폐기·바인딩 해제는 함께 적용한다. `consent-revoke`, 로그아웃, writer revoke만으로 바인딩을 해제하지 않는다.

클라이언트는 시작·포그라운드 복귀·약 5분마다 config의 정규화 dataset과 대조한다. 불일치는 설정에 가두고
크롤링·업로드를 중지한다. PC의 기존 60초 게이트 poll은 유지하며 탐색 때도 300초를 넘긴 바인딩은 재확인한다.
카카오 미연동 사용자는 본인 status 토큰이 없으므로 기존 필수 연결 화면을 사용한다.

클라우드 일시 장애는 계정 불일치와 구분한다(2026-10-07 로컬 사용 정책, 2026-10-11 재시도 개선).
저장된 로그인 계정과 개인 DB 주인이 일치하고 바인딩 불일치·계정 변경 미완료·이용정지 제한이 없으면
로컬 조회·수집을 유지한다. 공유 업로드는 서버의 현재 인증·동의·연결 검증을 통과해야 한다.
장애 대기는 상단 배너에서 안내하며 수동 재시도로 대기시간을 우회하지 않는다. 연속 실패 n의 공통 대기는
기본 300·2^(n-1)초(기본값 상한 1800초)에 ±20% 지터를 적용하고, 서버 Retry-After가 더 길면 그 값을 따른다.
재시작·화면 복귀로 남은 대기를 줄이지 않으며, 정상 응답을 받으면 연속 실패 횟수를 초기화한다.

### 코드 대조 정정
| 이전 설명 | 현행 동작 |
|---|---|
| status 연결 실패면 성공 캐시가 있어도 전체 화면 차단 | 계정·DB 주인이 확인된 로컬 이용은 유지하고 공유 업로드를 별도로 검증 |
| 2/5/10초 자동 재시도 3회와 수동 재시도 | 영속 공통 쿨다운·점증·지터와 남은 시간 배너, 재시작·수동 우회 없음 |

### PC·모바일 구서버 정책과 로컬 DB 교환
`official_account` 필드가 **없으면 원격 바인딩 대조만 생략**하고 기존 카카오 인증·동의·writer 연결 규칙으로 정상 동작한다.
필드가 있는 응답은 구조/키를 검사한다. `{dataset_key:null,bound_at:null}`은 미바인딩이며 현재 config로 `connections` 등록을 시도한다.
`official_account:null`, 필수 키 누락, 잘못된 dataset 형식은 `official_account_protocol_required`로 차단한다.
구서버 status에 클라이언트가 임의 바인딩 필드를 만들어 넣지 않는다. 기존 writer를 재사용하고 등록 오류는 동일하게 처리한다.
구서버라도 계정 변경 경고·백업 검증·초기화 순서는 동일하며, `official_account_released:true`가 없는 삭제 응답으로는 변경을 완료하지 않는다.

안전신문고 ID 원문·해시는 개인 DB(`mysafety_sync_meta`/`sync_meta` 포함)에 기록하지 않는다.
1:1은 config의 ID에서 계산한 dataset과 중앙 status의 대조 및 `connections` 거절로 보장한다.
DB 가져오기·복원의 주인 검사는 **기존 카카오 주인 검사만** 유지한다. 같은 카카오면 다른 안신 계정 시절/안신 정보 없는 백업도 허용한다.
카카오 주인 누락·불일치·로그인 미확인은 거절한다. 개발 중 남은 안신 메타는 읽어 판정하거나 새로 기록하지 않으며,
기존 임의 sync_meta 무손실 교환 규칙에 따라 보존한다(별도 삭제 마이그레이션 없음). 테이블/열/스키마 버전 변경은 없다.

### 서버 구현·운영 경계
기존 연결·fact에서 바인딩 backfill을 수행하며 사용자당 dataset/ dataset당 사용자 충돌은 migration 실패로 처리한다.
충돌을 덮어쓰지 않는다. 운영자 수동 해제는 service_role 전용 SQL 함수만 허용하고 감사 기록을 남긴다.
함수 이름·호출법·검증 절차는 auth 구현의 운영 런북에 명시한다. 이 PC 변경은 운영 호출이나 migration을 실행하지 않는다.
map ingest는 연결 dataset과 사용자 바인딩 불일치를 방어적으로 거절한다. 신고가 다른 dataset에 이미 있으면
`report_owned_elsewhere`로 거절하고 감사 기록을 남기며 상대 정보를 반환하지 않는다.

운영자 수동 선점 해제는 선점자의 해당 dataset 공유 fact 삭제·identity tombstone·사용자/dataset 삭제 fence·
해당 dataset 연결 폐기·바인딩 해제를 원자적으로 수행한다. 삭제 건수와 운영자/사유/시각은 private 감사에 남긴다.
삭제 증거는 선점자 사용자 범위이므로 진짜 주인은 같은 dataset과 같은 신고를 새로 연결·업로드할 수 있다.
운영자 함수·감사·backfill·적용 순서는 지도 레포 `docs/implementation/official-account-binding-20261006/MIGRATION.md` 참조.

## 묶임 확인 `binding-check` (2.7.7)

`POST /functions/v1/community-account/binding-check`는 위 헤더를 사용한다. 최초 요청은 `{"protocol":1,"dataset_key":"<소문자 64hex>"}`다.
재확인은 같은 키와 `expected_binding_revision`(최초 `other`에서 받은 소문자 UUID)을 보낸다.
최초 요청과 재확인의 합산 한도는 공통 한도(사용자별 30회/분)에 더해 사용자별 6회/분 및 30회/시간이다.
세션을 바꿔도 한도는 같다. 429에서는 `Retry-After` 및 `error.retryAfterSeconds`를 따른다.

성공은 HTTP 200이며 `protocol:1`과 `state`를 포함한다. 최초 요청 결과는 다음 순서로 판정한다.

| 상태 | 의미 |
|---|---|
| `other` | 다른 사용자가 이 키에 이미 묶여 있다. `binding_revision`과 `hint:{nickname_masked,email_masked}`가 추가된다. 호출자도 다른 키에 묶여 있을 때 이 판정이 우선한다. |
| `mine` | 호출자가 이 키에 묶여 있다. |
| `account_bound_elsewhere` | 이 키는 비어 있고 호출자는 다른 키에 묶여 있다. |
| `unbound` | 이 키와 호출자 모두 묶여 있지 않다. |

재확인은 행이 없거나 UUID가 다르면 `binding_changed`, 같은 행의 주인이 호출자와 다르면 `wrong_account`, 같은 행의 주인이 호출자이면 `confirmed`를 보낸다. 재확인 응답은 `protocol`과 `state` 두 필드로 구성된다.
새 행과 소유자·키 변경에 새 UUID가 발급된다. 같은 사용자·키를 삭제 후 다시 묶을 때도 바뀐다. 기기 전환·프로필 변경·재로그인에는 유지된다.
앱은 같은 시도에서만 UUID를 사용한다. 서버 판정은 조회 시점 기준이며, 마지막 연결 등록에서도 기존 검사를 수행한다.

서버가 관리하는 Kakao identity가 한 개일 때 그 identity의 닉네임과 유효한 이메일에서 힌트를 만든다. 값별로 제공할 수 없으면 `null`이다.
보통 닉네임은 첫 글자와 고정 별표, 이메일은 로컬부 첫 글자와 고정 별표를 표시하고 도메인은 전부 가린다.
한 글자 및 첫 글자를 안전하게 표시할 수 없는 값은 해당 글자도 가린다. 호출 결과와 로그에 원문·계정 식별값·다른 키를 남기지 않으며 로그에는 힌트·요청 키·UUID도 남기지 않는다.
공개 API에는 오류 봉투가 동일하게 적용된다. 형식·프로토콜은 400 `invalid_request`/`unsupported_protocol`, POST 이외 메서드는 405다.
OPTIONS에는 `binding-check`만 405를 반환하며 다른 action은 204를 반환한다.
세션이 유효하지 않으면 401 `auth_required`, 익명 또는 카카오로 연결하지 않은 계정이면 403 `kakao_required`, 이용이 정지되면 403 `contributor_suspended`다.
일시 장애는 503 `busy`/`service_disabled`, 내부 오류는 500 `server_error`다.
구서버의 404, 그 밖의 오류와 누락된 응답은 조회 실패로 처리한다.

배포 순서는 private 묶임 migration과 서비스 전용 RPC 적용, Edge 함수 반영 순이다. Edge에 `AUTH_JWT_ISSUER`를 설정해야 조회가 동작한다.
SQL은 세션·이용 상태·묶임·Kakao identity를 한 스냅샷에서 읽는다. 조회로 공유 동의·묶임·기기 연결을 만들거나 바꾸지 않는다.
공통 요청·응답 예시는 인증 저장소의 `contracts/community-account/binding-check-v1.json`에 있다.

## 안전신문고 계정 변경 마무리

`POST /functions/v1/community-account/account-change-check`, `account-change-finish`, `account-change-inquiry`의 요청·응답·합성 벡터는 인증 레포 `contracts/community-account/account-change-v1.md`와 `account-change-v1.json`을 따른다. 기존 `status`, `binding-check`, `connections-revoke`, `contributions-delete`에는 같은 요청과 응답을 사용한다.

조회에서 확인한 옛 dataset과 실제 영향 범위가 실행 때도 일치해야 한다. 서버가 확인한 옛 dataset의 연결과 자료만 처리한다. 같은 dataset에서 옛 자료와 현재 자료를 구분할 수 없으면 문의로 연결한다. 다른 기기의 전송 시각은 이번 응답에서 `last_upload: {"state":"unavailable","received_at":null}`이다.

같은 계정의 공유 보류를 확인하는 앱은 조회에 `protocol: 2`를 사용한다. 서버가 모든 옛 연결, 바인딩, 현재 쓰기 기기, 동의 이력과 남은 정리 의무를 확인하면 `same_account_ready`를 반환한다. 앱은 이 결과를 사용자 확인을 받은 해당 로컬 보류를 닫는 데 쓴다. 기존 실행·문의 및 조회 버전 1은 기존 요청·응답을 사용한다. 응답과 새 합성 벡터는 인증 레포 `contracts/community-account/account-change-v1.md` 및 `account-change-same-account-v1.json`을 따른다.
