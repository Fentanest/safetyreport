# community-restore-v1

새 폰·재설치, 기존 폰 설정 복원에서 **본인 소유 신고 원문과 보충 자료를 읽기 전용으로 되돌려 받는** 복원 경로다.
서버는 사용자의 동의가 살아 있는 `ownership_state = owned` 행만 돌려주며, 지도·통계·랭킹·열람자격의
공개 여부(완료 여부)와 관계없이 답변 완료·처리 중·취하·이송·보완요청·기타 상태를 모두 포함한다.
`foreign_hold`(다른 계정 소유) 행과 철회된 동의 lineage 행은 절대 포함하지 않는다.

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

## 바이트 상한

- 요청 본문: 최대 64 KiB.
- 한 페이지: 추정 바이트 `octet_length(raw.body) + octet_length(supplement::text) + 512` 를 누적해
  최대 3,670,016 바이트(≈3.5 MiB)까지 담는다. **최소 1행**은 항상 담고, 다음 행이 상한을 넘으면 멈춘다.
- `page_size` 는 1..200(기본 100)이다.

## 응답

- `protocol`: 항상 1
- `total`: 조건에 맞는 전체 행 수
- `items`: `source_report_id`, `report_number`, `captured_at`, `raw{body,sha256,size,fetched_at,source}`,
  `supplement`, `supplement_sha256`
- `next_cursor`: 다음 페이지 커서 또는 `null`
- `restore_token`, `restore_token_expires_at`: 항상 새로 발급
- `server_time`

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
- Rate limit 은 분당 30회다.
- 로그에는 원문·신고번호·차량번호·카카오 `sub`·토큰·nonce·`dataset_key` 원값을 절대 남기지 않는다.
