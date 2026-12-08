# community-restore-v1

새 폰·재설치, 기존 폰 설정 복원에서 **본인 소유 신고 원문과 보충 자료를 읽기 전용으로 되돌려 받는** 복원 경로다.
서버는 사용자의 동의가 살아 있는 `ownership_state = owned` 행만 돌려주며, 지도·통계·랭킹·열람자격의
공개 여부(완료 여부)와 관계없이 답변 완료·처리 중·취하·이송·보완요청·기타 상태를 모두 포함한다.
`foreign_hold`(다른 계정 소유) 행과 철회된 동의 lineage 행은 절대 포함하지 않는다.

새 동의문에 아직 다시 동의하지 않은(`consent_outdated`) 사용자라도 공유 동의를 철회하지 않았다면
본인 소유 백업 복원을 허용한다(D556: 본인 자료를 본인에게 읽기 전용으로 되돌려 주는 경로이며 새 업로드는 별도 차단).

## 경로

| 경로 | 메서드 | 목적 |
|---|---|---|
| `/functions/v1/community-restore/nonce` | POST | DB 1회 소비 nonce 발급 |
| `/functions/v1/community-restore/reports` | POST | 원문·보충 자료 페이지 조회 |

## 인증 흐름

1. 클라이언트가 `/nonce` 로 nonce 를 받는다. nonce 는 300초 동안만 유효하고 DB 에 저장된다.
2. 클라이언트는 카카오 OIDC `id_token` 을 받을 때 이 nonce 를 `nonce` 클레임에 넣는다.
3. `/reports` 1페이지는 `Authorization: Bearer <id_token>` 으로 보낸다. 서버는 서명·`iss`·`aud`·`exp`·`nonce` 를
   검증한 뒤 `internal_community_restore_consume_nonce` 로 nonce 를 **DB 에서 1회 원자 소비**한다.
   같은 nonce/id_token 재사용은 `401 auth_required` 다.
4. 1페이지 응답은 `restore_token`(무상태 HMAC-SHA256 서명 토큰, 15분)과 필요하면 `next_cursor` 를 준다.
5. 후속 페이지는 `Authorization: Bearer <restore_token>` 과 `X-Restore-Auth: restore-token` 헤더로 보낸다.
   서버 메모리·DB 에 세션을 저장하지 않으므로 Edge 인스턴스가 바뀌어도 이어서 받을 수 있다.
6. 완료 기준은 `next_cursor === null` 이다.

커서와 후속 토큰은 서명 도메인이 달라 서로 바꿔 쓸 수 없다(교차 사용 100% 거절). 둘 다 `dataset_key` 에 묶인다.

`restore_token` 의 만료는 **최초 카카오 로그인 시각 기준 절대 15분**이다. 페이지 요청으로 연장되지 않으며,
후속 응답의 `restore_token`·`restore_token_expires_at` 은 같은 절대 만료를 다시 서명해 돌려줄 뿐이다.
15분이 지나면 `401 auth_required` 이고, 클라이언트는 `/nonce` → 카카오 재로그인 → 같은 커서로 이어받는다.
`next_cursor` 는 24시간 유효하다. 그래서 15분이 지나 재인증해도 같은 커서에서 이어받을 수 있다.

`X-Restore-Auth` 는 첫 페이지에서 생략하거나 `kakao-oidc` 를 보낸다. 후속 페이지는 `restore-token` 이다.
그 밖의 값은 `400 invalid_request` 다.

## 환경값

206 셀프호스트 functions `.env`(모든 함수가 하나를 같이 쓴다)에 아래 네 값을 둔다. 이름을 바꾸지 않는다.

| 이름 | 값 |
|---|---|
| `COMMUNITY_RESTORE_ENABLED` | `'true'` 일 때만 동작한다(그 밖의 값은 `503`) |
| `KAKAO_RESTORE_AUDIENCES` | 쉼표 구분 카카오 OIDC `id_token` 의 `aud` 앱 키 목록. 비어 있으면 `503` |
| `RESTORE_CURSOR_SECRET` | 32바이트 이상 난수 |
| `RESTORE_TOKEN_SECRET` | 32바이트 이상 난수(위와 다른 값) |

`KAKAO_APP_ID`(숫자 앱 ID)는 카카오 연결 끊기 웹훅용이므로 이 함수는 읽지 않는다. 숫자 앱 ID를 `aud` 허용
목록에 섞지 않는다. 206 라우터(`volumes/functions/main/index.ts`)의 `NO_JWT_FUNCTIONS` 와 함수 목록
(`COMMUNITY_FUNCTIONS`)에 `community-restore` 를 등록해야 한다. `supabase/config.toml` 의 `verify_jwt=false`
는 로컬/CLI 스택에만 적용된다.

## 바이트 상한

- 요청 본문: 최대 64 KiB.
- 한 페이지: 추정 바이트 `octet_length(raw.body) + octet_length(supplement::text) + 512` 를 누적해
  최대 3,670,016 바이트(≈3.5 MiB)까지 담는다. **최소 1행**은 항상 담고, 다음 행이 상한을 넘으면 멈춘다.
- `page_size` 는 1..200(기본 100)이다.

## 응답

- `protocol`: 항상 1
- `total`: 조건에 맞는 전체 행 수(진행 표시용 참고값)
- `items`: `source_report_id`, `report_number`, `captured_at`, `raw{body,sha256,size,fetched_at,source}`,
  `supplement`, `supplement_sha256`
- `next_cursor`: 다음 페이지 커서 또는 `null`
- `restore_token`, `restore_token_expires_at`: 최초 카카오 로그인 시각 + 15분의 절대 만료를 다시 서명해 발급
- `server_time`

정렬 기준은 기본키 `source_report_key` 다. `total` 은 진행 표시용 참고값이며, 복원하는 동안 현재 커서보다
작은 키로 새로 올라온 신고는 이 복원에서 빠질 수 있다. 그런 신고는 이후 공식 동기화가 채운다.

응답 헤더는 `Cache-Control: no-store` 이고, `Accept-Encoding` 에 `gzip` 이 있으면 gzip 으로 압축한다.

## 오류 코드

| 상태 | 코드 | 재시도 |
|---|---|---|
| 400 | `invalid_request`, `invalid_cursor` | 아니오 |
| 401 | `auth_required` | 아니오 |
| 403 | `kakao_required`, `account_unavailable`, `origin_forbidden` | 아니오 |
| 405 | `method_not_allowed` | 아니오 |
| 413 | `payload_too_large` | 아니오 |
| 415 | `unsupported_media_type` | 아니오 |
| 409 | `dataset_mismatch` | 아니오 |
| 429 | `rate_limited` (`Retry-After: 60`) | 예 |
| 503 | `purge_in_progress`, `service_unavailable` | 예 |

오류 본문은 `error.schema.json` 모양이다. `account_unavailable` 은 정지·탈퇴·익명·차단·비활성 프로필을
구분하지 않고 하나로 답한다. `dataset_mismatch` 응답에는 서버가 가진 바인딩 값을 절대 넣지 않는다.

## 보안·로그 위생

- `Origin` 헤더가 있으면 OPTIONS 를 포함해 무조건 `403 origin_forbidden` 이다(브라우저 직접 호출 금지).
- Kill switch `COMMUNITY_RESTORE_ENABLED` 와 필수 시크릿이 없으면 `503 service_unavailable` 이다.
- 인증 전(`/nonce`, `kakao-oidc` 첫 페이지·재인증)은 IP 버킷으로 분당 30회다.
- 인증된 `restore-token` 페이지는 복원 세션(`restore_token` 의 `sid`) 버킷으로 분당 300회다.
  `page_size=100` 이면 분당 30,000건, `page_size=200` 이면 분당 60,000건을 429 없이 받는다.
- 카카오 로그인을 되풀이해 복원 세션을 여러 개 만들어도, 사용자 한 명의 인증된 페이지 총량은 모든 세션을 합쳐 분당 600회다.
- `429 rate_limited` 나 재시도 가능한 `503` 을 받으면 `Retry-After` 를 따라 같은 커서로 이어받는다.
- 클라이언트는 `raw.sha256` 이 `raw.body` 의 실제 SHA-256 과 다르면 `restore_payload_corrupt` 로 거절한다
  (계약 벡터 `vectors/corrupt-hash-mismatch.json`).
- 로그에는 원문·신고번호·차량번호·카카오 `sub`·토큰·nonce·`dataset_key` 원값을 절대 남기지 않는다.
