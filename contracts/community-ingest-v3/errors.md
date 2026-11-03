# 오류·대기 코드 (M1 검토 대기)

오류 형태는 error.schema.json. 코드·한국어 문구는 같게 유지한다. 원문/번호/토큰/내부 DB 오류를 message에 넣지 않는다. 요청 ID는 서버 상관관계 식별자다. 기술 실패는 not_eligible/완료가 아니다. 429/503은 Retry-After 헤더와 retry_after_seconds를 함께 준다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| authentication_required | 401 | 인증 뒤 | 커뮤니티에 다시 로그인해 주세요. |
| capability_unavailable | 503 | 예 | 업로드 설정을 확인하지 못했습니다. 잠시 후 다시 확인합니다. |
| ingest_paused | 503 | 예 | 서버에서 업로드를 잠시 쉬고 있습니다. |
| contract_unsupported | 426 | 업데이트/정책 변경 뒤 | 앱을 최신 버전으로 업데이트해 주세요. |
| consent_required | 403 | 동의 뒤 | 신고내용 공유에 동의해 주세요. |
| consent_outdated | 403 | 재동의 뒤 | 새 공유 동의 내용을 확인해 주세요. |
| consent_revoked | 403 | 재동의 뒤 | 신고내용 공유 동의가 철회되었습니다. |
| upgrade_reconsent_required | 403 | 업데이트·재동의 뒤 | 최신 앱에서 신고내용 공유에 다시 동의해 주세요. |
| recovery_required | 403 | 복구 경로 | 신고 자료를 다시 수집해 공유를 복구해 주세요. |
| connection_required | 409 | 연결 뒤 | 이 기기의 공유 연결을 준비해 주세요. |
| writer_superseded | 409 | 새 writer 확인 | 다른 기기에서 공유 중입니다. 이 기기는 기다립니다. |
| session_binding_mismatch | 409 | rebind 뒤 | 로그인 연결을 다시 확인해 주세요. |
| official_binding_mismatch | 409 | rebind 뒤 | 안전신문고 계정 연결을 다시 확인해 주세요. |
| upload_session_required | 401 | 세션 발급 뒤 | 업로드 증명을 준비하고 있습니다. |
| upload_session_expired | 401 | 갱신 뒤 | 업로드 증명을 갱신하고 있습니다. |
| attestation_failed | 403 | 원인 해결 뒤 | 이 기기의 앱 증명을 확인하지 못했습니다. |
| attestation_unavailable | 503 | 예 | 앱 증명 서비스에 연결하지 못했습니다. |
| attestation_replayed | 409 | 새 증명 | 이미 사용한 앱 증명입니다. 새로 확인해 주세요. |
| signature_invalid | 403 | 새 요청 | 업로드 요청의 서명을 확인하지 못했습니다. |
| request_conflict | 409 | 새 요청 ID | 같은 요청 번호의 내용이 달라 처리하지 못했습니다. |
| schema_invalid | 422 | 형식 수정 뒤 | 업로드 자료 형식을 확인하지 못했습니다. |
| raw_hash_mismatch | 422 | 원문 복구 뒤 | 보관된 원문을 확인하지 못했습니다. |
| manifest_incomplete | 409 | 누락 전송 뒤 | 공유 목록의 일부가 아직 도착하지 않았습니다. |
| manifest_conflict | 409 | 목록 재대조 뒤 | 공유 목록이 변경되어 다시 확인해야 합니다. |
| needs_source_device | 409 | 원 기기 자료 확보 뒤 | 다른 기기에 남아 있는 신고 자료가 필요합니다. |
| payload_too_large | 413 | 분할 뒤 | 자료를 작은 묶음으로 나누어 다시 보냅니다. |
| rate_limited | 429 | 예 | 요청이 많아 잠시 기다린 뒤 다시 시도합니다. |
| service_unavailable | 503 | 예 | 서버에 연결하지 못했습니다. 잠시 후 다시 시도합니다. |

공유 업로드 gate는 upload-allowed.schema.json의 작업별 code를 사용한다. 재시도 가능 표시는 권한 변경 없이 즉시 재전송해도 된다는 뜻이 아니다. `report_owned_elsewhere`는 어떤 외부 응답에서도 사용하지 않는다. 비적격·미확인 원문은 타 계정 소유 여부에 따라 ACK/receipt의 존재·건수·사유를 달리하지 않는다. 서버가 현재 lease의 최종·적격 원문과 유효 claim 충돌을 확인한 경우에만 본인 account_upload 제한을 안내한다. 신고별 영수증의 소유 사유는 일반 policy/quality 값으로 유지한다. 저장 ACK와 기존 성공 ACK replay bytes는 변경하지 않는다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| ingest_stopped | 503 | 상태 재확인 | 서버에서 현재 업로드를 받지 않고 있습니다. 잠시 후 다시 확인합니다. |
| attestation_configuration_error | 503 | 운영 설정 수정 뒤 | 앱 증명 서버 설정을 확인하고 있습니다. |
| attestation_clock_skew | 503 | 서버 시각 복구 뒤 | 서버 시각을 확인하고 있습니다. 잠시 후 다시 시도합니다. |

`contracts=[]`는 ingest_stopped이며 업데이트 요구가 아니다. 비어 있지 않은 목록에 3이 없을 때만 contract_unsupported다. Google 토큰 4xx는 공통 장애/면제 분모에서 제외한다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| raw_invalid | 422 | 원문 형식 복구 뒤 | 신고 원문 형식을 확인하지 못했습니다. |
| supplement_invalid | 422 | 보충값 수정 뒤 | 신고 보충 정보 형식을 확인하지 못했습니다. |
| supplement_hash_mismatch | 422 | 보충값 복구 뒤 | 신고 보충 정보가 전송 중 달라졌습니다. |
| client_observation_hash_mismatch | 422 | 비교값 복구 뒤 | 신고 비교 정보가 전송 중 달라졌습니다. |
| raw_reporter_keys_present | 422 | 개인정보 제거 뒤 | 신고자 개인정보가 포함되어 업로드할 수 없습니다. |
| route_unknown | 404 | 경로 수정 뒤 | 요청한 기능을 찾을 수 없습니다. |
| method_not_allowed | 405 | 요청 방식 수정 뒤 | 지원하지 않는 요청 방식입니다. |
| unsupported_media_type | 415 | 전송 형식 수정 뒤 | 지원하지 않는 전송 형식입니다. |

## 세션 거절의 공개 reason_code

세션 error.code/HTTP 의미는 그대로 두고 선택적 error.reason_code로 아래 거친 코드만 보낸다. 이 행은 공개 사유 사전이며 단독 error.code 전환을 요구하지 않는다. Google 원판정·등급·secondaryReasons·detailReasonCode는 절대 클라이언트 응답에 넣지 않는다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| device_integrity_failed | 403 | 기기 조건 해결 뒤 | 이 기기에서 필요한 앱 증명 조건을 충족하지 못했습니다. |
| app_unrecognized | 403 | 정식 앱 확인 뒤 | 앱 증명을 확인하지 못했습니다. 정식 앱인지 확인해 주세요. |
| play_services_unavailable | 503 | 예 | Google Play 서비스를 확인한 뒤 다시 시도해 주세요. |
| attestation_temporary | 503 | 예 | 앱 증명을 일시적으로 확인하지 못했습니다. 잠시 후 다시 시도합니다. |

attestation_configuration_error는 위 기존 오류표 문구와 같다. 빈/잘못된 판정 **형식**은 서버 내부 verdict_invalid이며 단말에는 attestation_temporary만 보낸다. deviceRecognitionVerdict가 실제 빈 배열이거나 Google 규격에 따라 생략되면 device_integrity_failed다. 필드가 존재하지만 배열이 아니면 형식 오류다.

## 병행 기간 DB 호환 오류

v2 원문 수신의 기존 권한 경계에서 올라올 수 있는 코드도 같은 표에서 해석한다. 새 v3 scope는 가능한 한 공통 코드를 사용한다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| invalid_request | 422 | 요청 수정 뒤 | 요청 내용을 확인하지 못했습니다. |
| kakao_required | 403 | 로그인 뒤 | 카카오로 연결한 커뮤니티 계정이 필요합니다. |
| session_revoked | 401 | 로그인 뒤 | 로그인 세션이 종료되었습니다. 다시 로그인해 주세요. |
| contributor_suspended | 403 | 계정 상태 확인 뒤 | 커뮤니티 계정 상태를 확인해 주세요. |
| consent_missing | 403 | 동의 뒤 | 신고내용 공유에 동의해 주세요. |
| consent_grant_unknown | 403 | 상태 확인 뒤 | 공유 동의 정보를 다시 확인해 주세요. |
| connection_unknown | 409 | 연결 뒤 | 이 기기의 공유 연결을 준비해 주세요. |
| connection_session_mismatch | 409 | 재연결 뒤 | 로그인 연결을 다시 확인해 주세요. |
| connection_mode_mismatch | 409 | 재연결 뒤 | 이 기기의 공유 연결 방식을 확인해 주세요. |
| official_account_mismatch | 409 | 계정 연결 뒤 | 안전신문고 계정 연결을 다시 확인해 주세요. |

재시도 방식은 error.retry_mode로 구분한다: reattest=새 nonce부터 새 attempt/요청/토큰 발급, same_request=진행 중인 검증의 동일 요청 결과 재조회. 만료/요청 결합 오류에 같은 토큰을 반복 제출하지 않는다. 저장된 실패 토큰은 추가 decode/시간당 quota 소비 없이 같은 분류를 반환한다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| policy_mismatch | 409 | 정책 확인·새 증명 뒤 | 새 동의 내용을 확인하고 앱 증명을 다시 준비해 주세요. |
| client_upgrade_required | 426 | 앱 업데이트 뒤 | 앱을 최신 버전으로 업데이트한 뒤 신고내용 공유에 다시 동의해 주세요. |
| campaign_not_participant | 409 | 캠페인 상태 재조회 뒤 | 현재 캠페인의 대상 정보를 확인해 주세요. |

## 챌린지 생명주기 오류 (R1 P2-2)

`private.community_v3_challenge_error`가 돌려주는 코드다. handler는 그대로 status·재시도로 바꾼다. 종결 코드는 재시도하지 않고(`retryable:false`), `retry_too_early`만 429로 잠시 뒤 다시 시도한다.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| challenge_finalized | 409 | 상태 재조회 뒤 | 챌린지가 이미 종료되었습니다. 최신 상태를 확인해 주세요. |
| challenge_not_open | 409 | 상태 재조회 뒤 | 챌린지가 열려 있지 않습니다. 최신 상태를 확인해 주세요. |
| challenge_not_received | 409 | 수신 확인 뒤 | 챌린지 수신을 먼저 확인한 뒤 응답해 주세요. |
| challenge_scope_mismatch | 409 | 새 요청 | 챌린지 요청 범위를 다시 확인해 주세요. |
| challenge_unknown | 404 | 상태 재조회 뒤 | 챌린지를 찾을 수 없습니다. 최신 상태를 확인해 주세요. |
| context_receipt_expired | 422 | 새 요청 | 요청 확인 시간이 만료되었습니다. 새로 요청해 주세요. |
| context_receipt_invalid | 422 | 새 요청 | 요청 확인 정보를 확인하지 못했습니다. 새로 요청해 주세요. |
| response_not_accepted | 409 | 수락 뒤 | 응답하기 전에 챌린지 수락을 먼저 완료해 주세요. |
| retry_too_early | 429 | 예 | 너무 빨리 다시 시도했습니다. 잠시 후 다시 시도합니다. |

## Ownership support read

`ownership_case_unavailable`: HTTP 404, retryable false. Missing and foreign inquiry IDs have the same authenticated response; no owner/existence information or support summary is returned.

## Ownership upload restriction, version 1

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| ownership_blocked | 403 | 운영자 확인 및 더 높은 allowed revision 뒤 | 공유 업로드가 보류되었습니다. 운영자에게 문의해 주세요. |
| ownership_excluded | 422 | 자동 재전송 금지 | 운영자 확인으로 이 신고의 공유가 제외되었습니다. |
| ownership_case_unavailable | 404 | 본인 상태 재확인 | 문의 정보를 확인할 수 없습니다. |
| ownership_revision_conflict | 409 | 다시 조회 뒤 | 문의 상태가 바뀌었습니다. 다시 확인해 주세요. |
| ownership_confirmation_required | 409 | 본인 확인 뒤 | 앱에서 문의 본인 확인을 먼저 완료해 주세요. |
| ownership_unresolved_evidence | 409 | 운영자 검토 뒤 | 미해결 소유 근거를 먼저 확인해 주세요. |
| ownership_public_correction_required | 409 | 기존 자료 정정 뒤 | 기존 공개 자료와 투영을 먼저 정정해 주세요. |

403 ownership_blocked carries only the validated current account_upload at the top level, never an ACK or owner/dataset details. A later allowed revision is the only unblock signal. A new batch rejected at this account boundary performs no report mutation; frozen successful requests still return their original ACK. ownership_excluded is a per-event status:rejected, durable:false, receipt_id:null result after an operator exclusion, and does not create another account block. It is not a new transferred status. Successful storage and public acceptance remain separate.

| code | HTTP | 재시도 | 한국어 message |
|---|---:|---|---|
| ownership_common_not_ready | 503 | 상태 재확인 | 운영자 처리 기능을 준비하고 있습니다. |
| ownership_kind_unavailable | 409 | 상태 재확인 | 현재 지원하지 않는 운영자 처리 유형입니다. |
| ownership_preview_stale | 409 | 상태 재확인 | 확인한 자료가 바뀌었습니다. 다시 확인해 주세요. |
| ownership_preview_expired | 409 | 상태 재확인 | 운영자 확인 시간이 지났습니다. 다시 확인해 주세요. |
| ownership_snapshot_changed | 409 | 상태 재확인 | 공유 제외 목록이 바뀌었습니다. 다시 확인해 주세요. |
| ownership_refresh_required | 403 | 상태 재확인(ownership-status 전체 snapshot 적용 뒤 현재 account_upload.revision으로 새 요청 작성) | 현재 공유 상태와 제외 목록을 다시 확인해 주세요. |
| ownership_operation_unavailable | 404 | 상태 재확인 | 운영자 처리 정보를 확인할 수 없습니다. |
| ownership_scope_invalid | 422 | 범위 재선택 | 선택한 신고 범위를 확인할 수 없습니다. 처리 대상을 다시 선택해 주세요. |
| ownership_other_data_present | 409 | 상태 재확인 | 이 계정에는 선택한 안전신문고 계정 외의 자료가 있어 처리할 수 없습니다. 범위를 다시 확인해 주세요. |
| official_binding_unavailable | 404 | 상태 재확인 | 해당 안전신문고 계정 연결을 찾을 수 없습니다. |
| official_binding_changed | 409 | 상태 재확인 | 안전신문고 계정 연결 상태가 바뀌었습니다. 다시 확인해 주세요. |

ownership_refresh_required: `account_control_revision`이 없거나 형식이 틀리거나 현재 계정 revision과 같지 않을 때(미래 값 포함) 최종 쓰기 tx에서 돌려준다. 정확한 저장 ACK 재생은 예외이며, 이 오류는 queue 삭제나 성공 ACK가 아니고 새 raw/manifest/score/certificate/성공 request 영수증을 만들지 않는다. 앱은 자동 무한 재서명하지 않고 상태 재확인으로 보낸다.
