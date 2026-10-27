# Community diagnostics v1

정본 소유자: ops. 근거: `.team/plan-v3.md` §7·§16, `.team/decisions.md` D1 O1·C1·C5·C6와 2026-10-27 오케스트레이터 gap/CAS 승인. `community-ingest-v3`와 별도 계약이다. 실제 Edge/DB 배포 전이며 이 문서가 배포 완료를 뜻하지 않는다.

## 경로와 인증

`POST /functions/v1/community-diagnostics`는 **별도 Edge 함수**다. `Authorization: Bearer <community JWT>`, `Content-Type: application/json`, `X-Diagnostics-Contract-Version: 1`, `Content-Encoding: identity` 또는 `gzip`을 보낸다. 본문에도 `contract_version: 1`을 넣고 헤더와 일치시킨다. 헤더가 없거나 지원하지 않는 버전/인코딩은 거절한다. 요청 URL·서버 로그에 토큰을 넣지 않는다.

Edge는 JWT를 확인하고 `getUser`로 현재 커뮤니티 계정 UUID를 검증한 뒤 `owner_user_id`와 대조한다. 로그인만 요구한다. 공유 동의, active 연결, writer, 업로드 세션, Play Integrity, 10건, 업로드 점검 스위치, 필수 버전 조건을 적용하지 않는다. 로그인되지 않은 기록은 단말에 보관하고 같은 owner로 로그인한 뒤 전송한다. 계정 B JWT로 A 기록을 보내면 `owner_mismatch`다.

압축된 HTTP 본문과 압축 해제된 JSON 각각 최대 **16,384 bytes**. 해제 중 상한을 넘으면 즉시 중단한다. `work_log` 요청당 행 최대 **32**, gap 최대 **32**, 행 JSON 최대 **1,024 UTF-8 bytes**, gap 한 범위 길이 최대 **100,000 seq**. `seq`와 `expected_ack_seq`는 JavaScript safe integer 범위 `0..9007199254740991`; 실제 행·gap 시작은 1 이상이다. 행과 gap을 합친 요청 전체도 위 본문 상한을 지킨다. health 1건은 같은 16 KiB 상한을 쓴다.

사용자별 분당 총 6회에서 health 2회 몫을 예약한다. work_log는 분당 최대 4회다. health 요청은 work_log 적체 때문에 거절되지 않도록 별도 버킷을 사용한다. `429`에는 `Retry-After` 초를 준다. 세부 제한은 구현·부하 시험에서 낮추지 않고 필요하면 계약 버전을 올린다.

## 요청 본문

정확한 구조는 [`request.schema.json`](request.schema.json). 문자열 자유 문장·임의 추가 필드는 모두 금지한다. `source_report_key`는 wire에서 제외한다.

`kind=health`는 `report_id` UUID로 멱등이다. 계정/설치별 최근 상태와 24시간 이력에 저장한다. `observed_at_client`는 단말 시각이고 서버 수신 시각 `received_at`은 별도다. 상태에는 마지막 작업 실행·다음 예약, 대기 단계·코드, 남은 일감 수, 앱 대기 버킷·배터리 제한, 세션 전 attestation 시도 ID와 기기 제조사/모델/Android/SDK/패치 날짜를 허용한다. 기기 정보는 `client_reported_device`이며 검증된 Google verdict로 표시하지 않는다. 불가한 OS 값은 null/`unknown`으로 보내고 진단 전송은 계속한다. health 수신은 생존 확인일 뿐 v3 수신·coverage 진전이 아니다.

`work_available_count`는 key 자체는 필수지만 값은 **0 이상의 정수 또는 null**이다. `null`은 커뮤니티 DB 열기 실패 등으로 **일감 수를 아직 모름**이며 0건이 아니다. `stage=bootstrap`, `result_code=bootstrap_failed` health는 이 값을 null로 보내도 커뮤니티 JWT만 있으면 받아야 한다. 콘솔·경보는 null을 정상 0건 분모로 세지 않는다.

세션 요청 **전**의 실패는 `stage=attestation`, `result_code=request_failed`, 같은 `attempt_id`에 선택 `attestation_error_code`를 붙인다. 값은 `codes.json`의 allowlist만 가능하다. Play SDK가 정수 코드를 반환했다면 `attestation_error_code=provider_sdk_error`와 `provider_error_code`(-100000..100000)를 함께 보낸다. 오류 문자열·SDK 메시지는 전송하지 않는다. 서버가 세션을 거절한 이유는 서버 verdict/receipt를 `attempt_id`로 조인하고 클라이언트 health 주장으로 대체하지 않는다.

`kind=work_log`는 `owner_user_id`, `install_id`, `stream_epoch`, `batch_id`, `expected_ack_seq`, `rows`, `gaps`를 가진다. 설치/스트림 epoch는 UUID다. writer는 `(owner UUID, install ID, stream epoch)`별 seq를 1부터 단조 증가시키고 run 시작 owner/login epoch를 바꾸지 않는다. 같은 owner 재로그인 뒤 과거 기록은 전송 가능하다. 한 스트림은 **단일 in-flight batch**만 허용한다. ACK 영속 기록 또는 복원 판정 전에는 다음 batch를 보내지 않는다.

`rows`는 `(seq, occurred_at_client, run_id, category, stage, result_code, counts, duration_ms, app_version)`의 코드·숫자 필드만 허용한다. category/stage/result_code와 한국어 문구는 [`codes.json`](codes.json)이다. 날짜별 JSONL 로컬 파일은 기기 기준 최근 14개 날짜, 총 20 MiB. 네이티브 단일 writer가 seq 발급·append·flush·보관 정리를 한다.

## gap, CAS, 멱등 ACK

`gaps` 원소는 `from_seq`, `to_seq`(양끝 포함), `reason`(`retention|oversize|schema_invalid`)이다. 단말이 실제로 보낼 수 없는 로그만 gap으로 표시한다. 원문·예외 전문·신고 식별자는 넣지 않는다. gap은 **분실 기록**이며 수신 로그가 아니다. 단말은 gap 원장을 서버 ACK까지 보존한다.

서버는 JWT owner + install + stream 상태를 잠그고 다음 순서로 처리한다.

1. 같은 `batch_id`의 과거 영수증이 있으면 정규 payload digest를 먼저 비교한다. 같으면 저장된 응답(ACK·received_count·lost_count)을 그대로 돌리고, 다르면 `batch_conflict`로 거절한다. 이 판정은 `expected_ack_seq` CAS보다 먼저다.
2. 새 batch면 서버 ACK와 `expected_ack_seq`가 같은지 확인한다. 다르면 변경 없이 `ack_conflict`다. 영수증이 만료되어 같은 batch인지 증명할 수 없는 오래된 요청은 변경 없이 `stale_batch_unknown`이다.
3. 모든 row seq와 gap 범위를 합친 구간이 `expected_ack_seq+1`부터 연속이어야 한다. 빈 구간, 범위 역전, 중복·겹침, 안전정수 초과, gap 32개 초과, 단일 gap 100,000 seq 초과는 거절한다.
4. 로그 삽입, gap 감사 기록, 새 ACK, batch 영수증을 **한 트랜잭션**으로 확정한다. 파티션 부재·잠금 실패 등은 ACK 없이 재시도 가능 오류다. 성공 응답은 `batch_id`, `ack_seq`, `received_count`(이번 batch에 새로 저장된 로그 행 수), `lost_count`(이번 batch에 gap으로 기록된 seq 수), `server_time`을 준다. 동일 batch 재시도는 같은 수치를 돌린다.

ACK는 **처리한 연속 cursor**다. `ack_seq`를 로그 수신 건수 또는 캠페인 완료 건수로 해석하지 않는다. `received_count`와 `lost_count`도 누적값이 아니라 해당 batch 값이다. 누적·기간 증가량을 운영 화면에서 따로 계산한다. `invalid_gap`에 `row_index`/`gap_index`가 없으면 특정 항목의 형식 오류가 아니라 **batch 전체의 seq 연속성 위반**이다. 앱은 임의 행을 격리하거나 ACK를 넘기지 않고 로컬 row/gap 원장을 다시 대조해 같은 batch ID를 버린 뒤 올바른 새 batch ID로 재시도한다. 복원할 수 없으면 `stream_conflict` health 진단 뒤 새 stream epoch를 시작한다.

batch 영수증은 `(JWT owner, install_id, stream_epoch, batch_id)` 키, 정규 payload SHA-256 digest, ACK/두 건수/수신 시각을 저장하며 **서버 수신 기준 최근 14개 UTC 날짜** 동안 여러 건 보존한다. 늦게 도착한 옛 동일 batch도 이 기간에는 안전하게 판별한다. 만료된 영수증의 오래된 요청은 `stale_batch_unknown`으로 거절한다. 서버 ACK가 단말의 내구적 최고 seq보다 앞서거나 영수증이 단말의 batch와 맞지 않으면 단말은 skip하지 않고 복원 진단을 남기며 기존 스트림 전송을 멈춘다. 이어지는 기록은 새 stream epoch에서 시작한다.

작은 `client_log_streams` ACK 상태는 로그/영수증 14 UTC 날짜 보관과 **분리**해 마지막 활동 후 **1년** 보관한다. 따라서 장기간 오프라인 기기가 돌아와 아직 가진 로그를 같은 epoch의 다음 seq로 보낼 수 있다. 그 사이 단말의 14날짜/20 MiB 정리로 잃은 seq는 `reason=retention` gap으로 먼저 보고하고 남은 행을 이어 보낸다. 상태가 1년 뒤 만료되어 `expected_ack_seq>0` 요청에 `stale_batch_unknown`이 오면 옛 ACK를 추정하지 않는다. `stream_conflict` health 진단을 남기고 **새 stream epoch·seq 1**로 시작한다. 계정 삭제 때는 상태도 즉시 삭제한다.

정규 payload는 `contract_version`, `kind`, owner/install/stream/batch ID, expected ACK, rows, gaps의 파싱된 JSON을 키 이름 Unicode code point 오름차순, 배열 원순서, 정수·boolean·null·문자열 표준 JSON 표기로 직렬화한 UTF-8이다. 부동소수점과 **중복 객체 키는 거절**한다(이스케이프가 다른 같은 키도 중복). digest는 이 바이트의 SHA-256 소문자 64 hex다. 클라이언트가 digest를 보내거나 계산할 필요는 없으나 사본 검사 벡터는 같은 바이트를 확인한다.

## health ACK와 오류

health 성공 응답은 같은 `report_id`, 서버 `received_at`을 준다. 앱은 서버 ACK까지 제한된 outbox에서 재시도한다. work_log도 HTTP 200 자체로 성공 처리하지 않고 일치하는 `batch_id`와 `ack_seq`를 영속 기록한다.

### 보관 한도에 닿은 미확인 batch · 스트림 상태 조회

`POST /functions/v1/community-diagnostics/stream-status`는 같은 JWT·계약 버전 헤더로 본인 `(owner_user_id, install_id, stream_epoch)`의 상태만 읽는다. 요청은 `{"contract_version":1,"kind":"stream_status","owner_user_id":"<uuid>","install_id":"<uuid>","stream_epoch":"<uuid>","batch_id":"<확인할 batch UUID, 선택>"}`. 응답은 `stream_exists`, 현재 `ack_seq`, 최근 14개 서버 수신 UTC 날짜의 batch 영수증 최대 32개(`batch_id`, 정규 payload `payload_sha256`, `ack_seq`, `received_at`), 선택 batch의 `requested_batch_receipt`, `has_more`, `server_time`이다. 영수증이 32개를 넘으면 `has_more=true`이지만 선택 batch 조회는 이 제한과 무관하다. 영수증이 만료돼도 1년 보관 스트림의 ACK cursor는 남는다. 이 경로는 DB 상태를 읽기만 하고 업로드·로그 ACK를 전진시키지 않는다. 응답은 `Cache-Control: no-store`다.

단일 in-flight batch의 ACK 응답이 유실된 채 폰의 14날짜/20 MiB 한도에 닿으면 **pending payload를 버리기 전에** 이 경로를 조회한다. 서버 `ack_seq >=` 그 immutable batch의 최대 seq면 로컬 ACK를 영속 확정하고 payload를 지운다. 그보다 작으면 아직 서버가 확인하지 않은 범위 `ack_seq+1..batch_max_seq`를 `reason=retention` gap으로 바꿔 **새 batch ID**로 보고한다. 새 batch의 `expected_ack_seq`는 조회한 서버 ACK다. gap도 서버 ACK 전까지 영속 보관하며, 그 뒤에 살아 있는 로그 행을 연속으로 붙인다. 같은 ID 영수증의 digest가 로컬 canonical payload와 다르면 충돌이므로 자동 확정/전환을 멈춘다. `stream_exists=false`(1년 만료)면 옛 cursor를 추정하지 않고 `stream_conflict` health 진단 뒤 새 stream epoch·seq 1로 시작한다. 이 조회가 실패하면 pending batch를 확인 없이 성공/삭제로 처리하지 않는다.

오류 응답은 [`error.schema.json`](error.schema.json)과 [`codes.json`](codes.json)의 오류 코드를 쓴다. `401`은 JWT 갱신 뒤 같은 ID 재시도, `413`은 batch 분할(1행도 크면 격리+gap), `429`는 `Retry-After`, `503`은 재시도. 영구 형식 오류는 `row_index` 또는 `gap_index`로 문제 항목을 알려 해당 항목만 격리하고 gap으로 보고한다. 잘못된 전체 envelope에는 항목 인덱스 없이 거절한다. `409`의 서버 ACK는 복구 정보이며 클라이언트 seq를 건너뛰라는 지시가 아니다. 개인정보/본문은 오류나 Edge 로그에 반사하지 않는다.

서버 `private.client_logs`는 `received_at` 기준 최근 14개 UTC 날짜 파티션을 보관한다(정확한 336시간이 아님). gap 감사 기록과 batch 영수증도 같은 기간 유지하며 스트림 ACK 상태는 마지막 활동 후 1년이다. 만료 함수는 migration에 정의하지만 **pg_cron 등록은 배포 승인 뒤 별도 SQL 단계**다. job 실제 실행 시각·가장 오래 남은 UTC 날짜를 운영 화면에 표시한다. 휴대폰은 기기 날짜 기준 최근 14개 날짜 파일과 20 MiB를 지킨다.

## 금지 자료

허용 필드 목록 외 값, 신고 원문/본문, 신고번호, 차량번호, 주소, 전화번호, `source_report_key`, 토큰/비밀번호, 예외 전문, HTTP 본문, 자유 문장은 전송·저장하지 않는다. 기기 제조사·모델은 제한된 짧은 문자열로 검사하고 사람이 입력한 기기 이름을 대체하지 않는다. [`forbidden-patterns.json`](forbidden-patterns.json)과 `codes.json`을 모바일·서버가 동일 사본으로 검사한다. 개인정보가 섞인 행은 로그로 다시 적지 않고 코드만 남긴다.
