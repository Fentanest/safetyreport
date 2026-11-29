# 안전신문고 계정 변경 마무리 API

세 동작은 `POST /functions/v1/community-account/<동작>`으로 호출한다. 모든 요청은 `Content-Type: application/json`, 사용자 bearer, 프로젝트 apikey가 필요하다. 캐시는 금지한다. 구서버가 세 경로를 지원하지 않거나 조회가 실패하면 앱은 기록과 자료를 그대로 두고 다시 시도하거나 나중에를 안내한다. 기존 status, binding-check, connections-revoke, contributions-delete는 기존 계약을 유지한다.

| 경로 | 요청 | 성공 응답 |
|---|---|---|
| `account-change-check` | 아래 공통 본문 또는 [조회 전용 버전 2](#같은-계정의-공유-보류-확인) | 버전 1의 `ready`, `unidentified`, `already_completed`와 버전 2의 추가 상태 `same_account_ready` |
| `account-change-finish` | 공통 본문과 `confirmation_token`, `confirmed: true` | `state: "completed"`, `receipt` |
| `account-change-inquiry` | 공통 본문과 `reason` | `inquiry_code` |

공통 본문은 `protocol: 1`, 계속 보관할 임의의 UUID `operation_id`, 원본 보류 기록의 식별 요약 `pending_digest`(소문자 SHA-256 hex), 지금 로그인에 사용한 공식 계정의 `current_dataset_key`(소문자 64 hex), `previous`(서로 다른 연결의 `{connection_id, dataset_key}` 객체 1–5개)로 구성한다. 배열 순서는 무관하다. 같은 쌍의 중복 관측은 앱에서 합치고 서버에는 한 번만 보낸다. 최대 5개를 넘으면 일부만 골라 보내지 않는다. 옛 범위를 제출할 수 없는 문의에는 `previous: []`를 보낼 수 있다. 문의 `reason`은 `unidentified`, `same_dataset`, `conditions_changed`, `history_unavailable` 중 하나다. 필드 추가, 자료형 변환, 원본 기록이나 사용자 이름 및 가린 옛 아이디 전송은 허용하지 않는다.

조회 성공 응답에는 항상 `protocol: 1`, `state`, `checked_at`(UTC ISO 8601)이 있다.

- `ready`에는 `confirmation_token`, `expires_at`(발급부터 약 5분), `impact`가 추가된다. `impact`는 `dataset_key`, `binding_revision`(UUID), `deleted_reports`(정수), `active_writers`(배열)이다. 각 writer는 `connection_id`, `writer_epoch`(10진 문자열), `device_label`, `platform`, `last_upload: {"state":"unavailable","received_at":null}`을 갖는다. 이번 출시 화면은 기기 이름과 마무리하면 그 공유도 멈춘다는 안내를 표시한다. 마지막 전송 시각은 표시하지 않는다. 표시할 내용과 확인값은 한 조회에서 함께 받는다.
- `already_completed`에는 `receipt`가 있다. 이 작업의 서버 영수증과 해당 옛 범위의 완료를 입증하는 이전 삭제 근거를 구분한다.
- `unidentified`에는 추가 필드가 없다. 타인의 연결과 존재하지 않는 연결에는 같은 형태를 사용한다.

영수증은 `operation_id`, `pending_digest`, `current_dataset_key`, `previous`, `completed_at` 및 `evidence`를 담는다. `evidence`는 `kind: "operation" | "prior_deletion"`, 모든 확인된 dataset의 `deletions: [{dataset_key, deletion_id, deleted_at}]`을 담는다. 동일 주인과 동일 요청으로 다시 조회하면 이후 바인딩이 생겨도 이미 확정된 서버 영수증을 읽을 수 있다. 조건부 실행은 확인 발급 때 세션에 결속된다. 응답 손실 뒤에는 조회를 먼저 호출한다.

오류는 기존 `error` 객체를 사용한다. 잘못된 본문은 400, 세션 실패는 401, 카카오 신원·정지 상태 오류는 403, 확인 만료 또는 stale은 409 `account_change_stale`, 완료된 작업 ID와 다른 본문은 409 `account_change_conflict`다. 새 409를 받으면 삭제 결과로 처리하지 않는다. 429·5xx에는 다시 시도할 수 있다.

문의 코드는 `SR-` 뒤에 32자리 대문자 hex가 붙는 불투명 값이다. 문의 성공 응답에는 `protocol`과 `inquiry_code`만 있다. 사용자가 문의를 선택했을 때마다 새 코드를 발급한다. 코드를 본인 확인이나 삭제 권한으로 쓰지 않는다.

합성 요청과 응답은 [account-change-v1.json](account-change-v1.json)을 참조한다.

## 같은 계정의 공유 보류 확인

`account-change-check`에만 `protocol: 2`를 보낼 수 있다. 앱은 이 버전으로 같은 계정 판정을 읽겠다고 명시한다. 요청은 버전 외에 공통 본문과 동일하다. 새 요청 필드는 없다. `protocol: 1` 조회는 기존 세 상태와 오류를 사용한다. `account-change-finish`와 `account-change-inquiry`는 `protocol: 1` 본문을 계속 사용한다.

버전 2 조회 응답은 `protocol: 2`를 돌려준다. 제출한 이전 dataset이 모두 현재 dataset과 같으면 같은 계정 판정으로 들어간다. 성공하면 `same_account_ready`, 원천의 자료가 부족하거나 서로 맞지 않으면 `unidentified`다. 현재와 다른 dataset만 보낸 경우 기존 조건부 처리·완료 판정을 적용한다. 현재 dataset과 다른 dataset을 섞어 보내면 `unidentified`다. 기존 완료 작업 ID에 본문을 바꾸어 재사용하면 기존 `account_change_conflict`를 돌려준다. 기존 요청 요약과 실행 확인값 계산에 조회 버전은 포함하지 않는다. 버전 2 조회의 기존 `ready`를 실행할 때는 버전 1 본문에 그 확인값을 보낸다.

요청의 `previous`는 연결 UUID가 서로 다른 쌍 1–5개다. 순서는 무관하다. 같은 연결의 반복 관측은 앱이 쌍으로 합친 뒤 한 번만 전송한다. 중복 연결 UUID, 빠진 필드, 틀린 타입·식별자, 허용 개수 초과는 400 `invalid_request`다. 앱은 전송 전에 원본 범위·이력·영수증 전부를 읽고 그 집합을 완전하게 보냈는지 확인한다. 서버는 제출된 쌍 전부를 검사한다. 요청에 로컬 영수증 원문이나 안전신문고 아이디를 넣지 않는다.

### `same_account_ready`의 성공 본문

최상위 키는 `protocol: 2`, `state: "same_account_ready"`, `checked_at`, `expires_at`, `evidence`다. `evidence`의 키와 타입은 다음과 같다. 모든 필드는 필수이며 null을 허용하지 않는다.

| 키 | 타입과 의미 |
|---|---|
| `purpose` | 고정 문자열 `same_account_no_server_cleanup_v1` |
| `operation_id`, `pending_digest` | 요청과 같은 UUID 문자열 및 소문자 SHA-256 hex 문자열 |
| `account_fingerprint` | 소문자 32 hex. 기존 `status.account.fingerprint`와 같이 `sha256(UTF8("sr-community-account\|v1\|" + user_id))`의 앞 32자리다. |
| `session_fingerprint` | 소문자 64 hex. `sha256(UTF8("sr-community-account-change\|same-account-v1\|" + user_id + "\|" + session_id))`다. 두 UUID는 검증된 bearer의 소문자 하이픈 형식이다. |
| `current_dataset_key`, `binding_revision` | 소문자 64 hex dataset 키 및 DB의 바인딩 revision UUID. 이 주인의 DB 바인딩과 앱이 현재 인증한 dataset이 같아야 한다. |
| `previous` | 요청 쌍과 1:1로 대응하는 배열. 각 객체의 키는 `connection_id`(UUID), `dataset_key`(소문자 64 hex), `status`(`active` 또는 `superseded`), `writer_epoch`(양의 10진 문자열), `consent_grant_ids`(UUID 문자열 배열)다. |
| `active_writer` | `{connection_id, dataset_key, writer_epoch, device_label, platform}` 객체. 서버가 이 주인의 활성 연결 전체를 대조한 결과 유일한 연결이다. `device_label`은 문자열이고 `platform`은 `windows`, `linux`, `macos`, `docker`, `android`, `ios`, `other` 중 하나다. |
| `consent` | `{state:"active", grant_id, policy_version, consent_text_sha256}` 객체. `grant_id`는 UUID, `policy_version`은 기존 정책 버전 문자열, `consent_text_sha256`는 소문자 64 hex다. |
| `server_cleanup` | 고정 문자열 `not_required`. 이 요청의 공유 범위에서 수행해야 할 서버 정리가 없다는 판정이다. |

UUID 응답은 소문자 하이픈 형식이다. `writer_epoch`는 1부터 9223372036854775807까지의 값을 선행 0 없이 문자열로 보낸다. `evidence.previous`는 `connection_id` 순, `consent_grant_ids`는 UUID 문자열 순이며 중복과 빈 배열을 허용하지 않는다. `superseded`는 동일 계정의 정상 쓰기 기기 교체가 입증된 경우다. 동의 UUID 집합은 각 연결의 사용 이력에 해당하고 현재 유효한 동의까지 철회 없이 이어진 것으로 서버에서 검증된 값이다. 앱은 합치기 전 모든 관측과 영수증의 예상 epoch 및 grant를 개별적으로 대조한다. 서로 다른 관측에서 같은 연결을 가리켜도 각각 대조하며, 응답에 한 쌍이 누락됐거나 grant·epoch 중 하나라도 맞지 않으면 보류를 유지한다.

서버는 실제 세션·카카오 주인과 바인딩, 연결/정책 이력, 활성 writer, 삭제 경계·감사·철회 대기·분쟁을 한 스냅숏으로 확인한다. 새 응답의 효력은 앱에 보존된 일치하는 공유 보류 한 건을 사용자가 명시 확인 후 닫는 데 한정된다. 이 조회의 응답에는 삭제 확인값·삭제 영수증·쓰기 권한이 없다. 이후 공유 시작과 기기 옮기기는 기존 인증·동의·권한 검사를 거친다.

`checked_at`과 `expires_at`은 UTC ISO 8601 문자열이다. `expires_at`은 `checked_at`으로부터 300초 뒤이며 만료 시각과 같거나 늦으면 사용할 수 없다. 앱은 닫기 직전 현재 세션·원본·작업 ID·digest·dataset과 응답의 결속을 다시 비교한다. 이전 응답이 만료됐거나 현재 세션 또는 원본이 바뀌었으면 새로 조회한다. 성공 응답은 서버의 해당 시점 판정이며, 뒤이은 조회는 새로운 상태를 확인한다.

### 응답 분기

- 지원하지 않는 서버의 400 `unsupported_protocol`은 버전 2 미지원이다. 엔드포인트가 없는 서버의 404와 클라이언트가 이해하지 못하는 상태·응답 버전도 보류 완료에 쓰지 않는다.
- 200 `unidentified`는 자료가 없거나 일치하지 않아 판단할 수 없는 경우다. 최상위 키는 `protocol`, `state`, `checked_at`이다. 타인과 미존재를 구분하는 항목은 없다. 문의를 선택하면 기존 버전 1 문의 계약을 쓴다.
- 원천 조회 실패는 기존 재시도 오류 객체를 반환한다. 일시 DB/서비스 오류는 503 `busy` 또는 500 `server_error`이고 `retryable: true`다. 429도 다시 시도한다. HTTP에 도달하지 못한 요청이나 형식이 깨진 답변은 완료가 아니다. 인증 실패는 기존 401/403을 따른다.
- 삭제용 `confirmation_token` 대신 이 응답 객체, 목적 문자열 또는 세션 해시를 넣으면 실행이 성립하지 않는다. 같은 dataset은 기존 실행의 독립 판정에서도 삭제할 수 없다.

[같은 계정 합성 벡터](account-change-same-account-v1.json)는 같은 연결의 반복 관측, 정확한 성공 응답, 버전 1 호환, 타인/미존재·혼합 범위, 이전 서버와 일시 장애, 응답의 누락·epoch·grant·주체·세션·만료 불일치를 포함한다.
