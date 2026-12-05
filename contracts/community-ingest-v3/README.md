# community-ingest-v3 — D6 확정 계약

2026-10-27 오케스트레이터 D6 승인. 정본은 map의 이 디렉터리. 계약 확정은 구현·배포 완료가 아니다. `compat.json`의 advertise_v3는 false이며 nonce→증명→압축 수신→파싱→읽기 실검증 뒤에만 운영 지원 목록에 3을 넣는다. 계획 §1과 `.team/decisions.md`가 과거 raw-only 10건·가린 번호 집계 규칙을 대체한다.

## 경로와 인증

별도 Edge 함수 **community-ingest-v3**. 기존 community-ingest의 `/manifest` suffix와 완전히 분리한다. 배포·롤백·Google 자격증명은 v3 함수만의 경계다. 공통 JWT 인증은 실제 getUser와 auth session을 확인하며 본문 account_id가 JWT와 다르면 422다.

| POST 경로(앞에 /functions/v1) | 요청 schema | 응답 schema/조건 |
|---|---|---|
| /community-ingest-v3 | envelope | ack; upload session + P-256 서명 |
| /community-ingest-v3/attestation/nonce | attestation-nonce-request | attestation-nonce; consent는 JWT만으로 가능 |
| /community-ingest-v3/attestation/session | session-request | upload는 session, consent는 consent-proof, takeover는 takeover-proof |
| /community-ingest-v3/receipts | receipt-query | receipt-query-response; JWT 소유자 확인, 업로드 gate 독립 |
| /community-ingest-v3/report-state | report-state-request | report-state-response; 활성 업로드 범위 안의 복구 판정 |
| /community-ingest-v3/campaign/manifest | manifest | manifest-ack; 페이지 수신만, 완료 아님 |
| /community-ingest-v3/campaign/manifest/commit | manifest-commit | reconcile; 모든 페이지 검증 후 commit |
| /community-ingest-v3/campaign/reconcile | reconcile-request | reconcile; cursor를 포함한 요청 전체 서명 |
| /community-ingest-v3/challenge/{id}/received | challenge-received | challenge-ack; JWT 소유자, 멱등 |
| /community-ingest-v3/challenge/{id}/respond | challenge-response | challenge-ack; 독립 challenge gate |

서명 route는 /functions/v1을 제외한 위 문자열이다. JWT → 압축 전 2MiB 제한 → gzip 해제 후 4MiB 제한 → protocol=3/schema → 서버 해시 재계산 순서. Content-Length 없이도 읽은 바이트를 제한한다. 한 요청 20 events, raw 하나 UTF-8 1MiB. 앱은 **해제 후 요청 JSON 3MiB 이하**를 기준으로 분할한다. 원문을 자르지 않는다. 1MiB 초과는 raw_too_large 미해결로 남긴다. `[3]`에서 gzip v3 가능, 구 v2는 426. `[]`는 ingest_stopped 503, capability 조회 실패는 capability_unavailable 503, 비어 있지 않은 목록에 3이 없을 때만 contract_unsupported 426.

## 실행·내용 키

| 계획 의미 | wire/영속 대응 |
|---|---|
| 커뮤니티 계정 | account_id = JWT UUID |
| 공식 데이터셋 | dataset_key = 기존 연결/공식 계정 바인딩의 64hex |
| 로컬 데이터셋 | 앱 로컬 DB 정체성. 실행 키에 포함하되 서버에 그 원값을 보낼 필요 없음 |
| 단말 실행 | run_id = (account_id,dataset_key,local dataset identity,campaign_generation)에 대해 앱이 영속 저장한 v4 UUID |
| 캠페인 | campaign_generation = 서버 세대 |
| 고정 목록 판·페이지 | manifest_version + page |

### 이벤트 head·binding·재시도

`source_revision`은 같은 계정·dataset·신고 source head에서 단조 증가하는 정수다. A→B→A는 과거 A를 재사용하는 것이 아니라 현재 B 다음의 새 head이므로 새 revision과 event_id를 쓴다. 이전 outbox 본문은 제자리 수정하지 않고 superseded 기록과 대체 관계를 보존한다.

동의 grant·connection·writer_epoch가 바뀌면 내용이 같아도 새 binding에 대한 새 event_id와 더 큰 source_revision으로 전송한다. 새 scope는 upload session의 upload_scope에서 가져온다. 다른 dataset_key는 별도 scope이며 기존 receipt 완료를 그대로 이전하지 않는다. 이 규칙은 서버의 ownership_state를 클라이언트가 선택하거나 소유권을 이전할 수 있다는 뜻이 아니다.

HTTP 응답 유실은 event_id/source_revision/body/request를 바꾸지 않고 동일 요청을 재전송해 저장된 ACK를 조회한다. 같은 binding에서 upload session만 만료·갱신되면 불변 이벤트의 event_id/source_revision/body는 유지할 수 있으며, 새 session/request_id/sequence로 envelope를 다시 서명한다. request_id와 sequence는 동일 세션 내 멱등 식별자이므로 서로 다른 요청에 재사용하지 않는다. 이미 사용한 event_id를 변경된 event 본문에 붙이면 immutable conflict다.

재시작·재시도는 run_id 유지, 로컬 데이터셋 변경/soft reset은 새 run. 이전 run의 미충족 목표는 새 run으로 넘긴다. envelope.run_id는 nullable이나 campaign_generation이 있으면 run_id·manifest_version을 함께 지정한다. campaign 배치가 목록보다 먼저 와도 run으로 묶는다.

논리 content 키 = account_id + dataset_key + source_report_key + raw_sha256 + supplement_sha256 + content_revision. raw는 원문 UTF-8 바이트 SHA-256; supplement/observation은 canonical SHA-256. source_report_key는 기존 sourceReportKey 규칙을 유지한다. receipt는 당시 값을 보존하고 현재 raw/parsed 포인터와 일치할 때 현재 coverage다. 새 v2 revision은 이전 v3 증명을 상속하지 않는다. 물리 content ID는 이후 단계 6.5에서 이 의미를 보존하며 도입한다.

같은 원문 v3는 attestation_promoted. raw+supplement+목표 parser/rule의 **실제 성공 parsed**가 있을 때만 파싱 재사용. pending/failed/dead/행 없음/옛 parser는 큐가 필요하다. grant 변경은 공개 귀속을 다시 평가한다. stale_ignored는 더 새 revision의 동일 내용 coverage만 충족이며 다른 내용이면 superseded·재대조. 같은 신고는 이벤트 수와 무관하게 공개 고유 신고 한 건이다.

### 저개정 송신 복구

`report-state`는 활성 로그인 세션, 공식 계정, 동의 grant, 연결과 writer epoch에 결속된 신고를 조회한다. 각 신고는 현재 내용과 관측 해시에 대응하는 `adopt_receipt`, 물리적으로 없거나 존재하는 양쪽 head의 조상이 입증된 `reissue_allowed`, 또는 `hold`를 받는다. `reissue_allowed`의 최소 개정과 CAS 토큰은 조회 시점의 raw·fact에 결속된다.

복구 송신은 일반 upload 봉투의 이벤트에 `expected_state_token`을 넣고 서명한다. 토큰이 들어간 배치는 CAS 전용 RPC에서 처리된다. 커밋 시점의 head가 다르면 영수증 없는 `superseded`로 종결한다. 같은 요청은 저장 ACK를 재생하며 같은 이벤트의 내용이나 토큰을 바꾸면 `event_id_conflict`를 반환한다. 전용 RPC가 없는 DB에서는 503을 반환한다.

## 목적·상태

attestation 목적은 upload, consent, takeover다. 수신 목적은 upload, campaign, recovery다. recovery는 예약값이며 이번 출시 수신/복구 확인서 구현 없음(426).

| 요청 목적 | 이벤트 collection_purpose | 새 챌린지 |
|---|---|---|
| upload 평소 | sync, freshly_fetched=true | 확률 발급 가능 |
| upload 저장 원문 | stored_backfill | 불가 |
| campaign | 모든 event campaign | 불가 |
| recovery | recovery(예약) | 불가 |
| challenge 응답 | purpose=upload + 별도 route/ID/nonce | 불가 |

상위 writer_epoch와 event writer_epoch는 동일. metadata.collected_at/original_client_version을 모르면 null. ACK durable은 수신만 의미한다. parse/publication/receipt/completion은 별도다. rejected ACK의 content는 null 가능. receipt state unknown은 본인 receipt 없음; rejected는 수신 거절; stale_ignored는 동일 coverage; superseded는 다른 내용. 품질 격리·소유권 충돌은 동일 **not_public**, 동일 generic policy 사유로 보인다. 공개 불가를 기술 재시도 실패로 바꾸지 않는다.

서버 응답의 모르는 필드는 모든 중첩에서 무시한다(content-key 포함). 필수 필드 누락·타입 오류는 거부. 새 enum은 성공/완료로 추정하지 않고 unknown 대기 후 재조회. ACK challenge의 알 수 없는 키를 보존할 필요 없음. 요청은 닫힌 schema. 응답 시각은 UTC Z로 강제한다. errors.json은 errors.md에서 생성하는 단일 코드/HTTP/한국어 표다. 모르는 RPC 오류는 내부 내용을 숨긴 service_unavailable 503이다.

## 동의 proof·업로드 gate

nonce purpose=consent는 현재 policy_version/policy_sha256, connection_id/dataset_key=null. 업로드 동의·10건·writer 없이 JWT만으로 bootstrap한다. Google 검증 후 10분짜리 consent-proof 발급. auth `/community-account/consent`에 protocol=3, proof_id, policy_version, consent_text_sha256, via, accepted=true를 보낸다. policy_sha256=consent_text_sha256.

**private.consume_consent_proof** 하나가 proof 사용자·정책·미사용·만료 확인, 동의 grant 생성, proof 소비를 같은 DB 트랜잭션으로 처리한다. 동의 실패면 proof는 소비하지 않고 실패 횟수만 센다. 성공 재시도는 같은 grant 결과. auth는 proof 행만 소비하며 Google 키·decode/검증기 런타임이 필요 없다. session endpoint는 사용자당 시간당 12회 Google 검증 시도 한도(429), 동일 토큰/요청의 저장 결과 조회는 새 검증으로 세지 않는다.

재동의 성공 트랜잭션이 upgrade_reconsent_required/user_withdrawal 숨김 사유를 닫고 세션/consent epoch·자격/공개/dirty revision을 갱신한다. challenge_sanction은 유지. 이는 업로드 차단만 풀며 과거 미증명 v1/v2를 자동 재공개하지 않는다. 사용자 철회 tombstone도 자동 해제하지 않는다.

upload_allowed 네 작업은 runtime/uploadAllowed.ts·공용 벡터에 따른다. registration/rebind는 스스로 만들·복구할 연결을 선행 요건으로 삼지 않는다. 정책 게시 후 [게시,게시+14일)에는 2026-10-21.1 이상 미철회 grant 허용. status gate는 purpose=upload 기준, campaign.completed는 캠페인 세대 종료이며 사용자 완료가 아니다.

## 다른 기기로 공유 옮기기

현재 공유 기기의 `active_writer.target_token`은 계정 status 또는 `writer_conflict`의 409 응답에서 받는다. 이전 확인 시점의 값을 고정한다. nonce는 `purpose: "takeover"`, 해당 `dataset_key`, null 값의 `connection_id`·`policy_version`·`policy_sha256`, 그리고 `takeover_binding`을 받는다. 이 객체는 시도 UUID, 대상 비교값, 연결 시크릿의 SHA-256, 앱·실행 모드·플랫폼·정규화한 기기 라벨을 담는다.

서버는 계정·로그인 세션·유효한 동의 grant 및 epoch·공식 데이터셋·대상 writer와 이 등록 정보를 nonce의 canonical request hash에 묶는다. Play Integrity 검증 성공 시 10분짜리 `takeover-proof`를 돌려준다. 증명의 `attempt_id`는 nonce의 `takeover_binding.attempt_id`다. 세션 요청의 진단용 `attempt_id`는 기존대로 별개다.

auth `POST /community-account/connections`에 `protocol: 3`, `takeover: true`, `proof_id`, `attempt_id`, `expected_writer_token`, 기존 등록 필드와 연결 시크릿 원문을 보낸다. DB는 결속 정보를 다시 확인한 뒤 같은 거래에서 기존 연결을 교체하고 해당 연결의 유효한 업로드 세션만 해제한다. 대상이 달라지면 409와 최신 대상 정보가 오며, 만료된 미사용 증명은 503과 `retry_mode: "reattest"`를 받는다.

성공한 등록의 동일 요청은 24시간 안에 같은 영수증을 반환한다. 영수증을 받은 뒤 상태를 다시 조회해 그 연결이 아직 활성인지 확인한다. 구버전 이전은 서버의 `takeover_proof_required`가 true일 때 426을 받으며 플래그의 기본값은 false다.

## 챌린지

비교기 규격은 challenge-comparator.md. 앱은 실제 원값+extractor version만, 서버만 정규화. 발급 baseline/comparator/policy/mode/score generation을 고정한다. KST 하루 2개·미결 1개, 정상 fresh sync만, 동일 업로드 재시도는 같은 챌린지.

응답 gate는 can_upload_batch와 독립: 인증+유효 증명 세션+동일 사용자/키 계보를 확인한다. 연결/writer가 바뀌었으면 **중립 cancelled**로 마치며 timeout 점수를 주지 않는다. 기한 안 전체 접수/검증 대기는 timeout을 보류한다. received 없는 undelivered는 0점. 서버 확인 중지/장애 시간대는 infra_exempt; 단말 주장만으로 면제하지 않는다.

점수/초기화/철회는 사용자 advisory lock hashtextextended(user_id::text,3903)로 직렬화한다. 원장 sequence는 사용자 전체 단조·유일, 챌린지 발급 순번은 별도. 미결이 있으면 180일 자동 초기화 연기. 철회는 중립 취소 후 종료. 관찰 종료는 현재 시행 config mode/revision의 새 0점 구간. D4상 실제 제재·원문 삭제·복구 확인서는 비활성이다.

## manifest·대조·소유권

목록 키는 account/dataset/run/generation/version/page. 페이지는 0부터 연속, 각 페이지 및 전체 items는 source_report_key ASCII 오름차순, 중복 금지. page_sha256은 **state/exclusion_reason 포함 전체 items** canonical SHA-256. manifest_sha256은 페이지 순서대로 items를 하나의 배열로 합친 뒤 canonical SHA-256(페이지 문자열 연결 금지). 전체 페이지·항목 수/digest가 고정 값과 일치해야 commit. raw hash null은 미해결.

대상 = 기기 목록 ∪ 본인 서버 목록 ∪ 이전 run/writer 미충족 − 서버 승인 제외. 클라이언트 exclusion_requested는 승인 아님. takeover coverage 재사용, 빠진 이전 목표는 needs_source_device, 옛 writer는 superseded_waiting. 7일은 표시만.

coverage는 **본인 dataset의 같은 content 키 receipt가 파싱 단계를 마쳤는가**로 판정한다. 공개 여부는 coverage 조건 아님. 충돌도 covered, 승인 제외/completed_with_gaps로 보내지 않는다. typed 비대상은 covered, 재시도 가능한 parse_failed는 missing. reconcile missing에는 not_public이 없다. 공개 불가 수는 certificate.not_public_count 집계로만 표시한다. target_count=covered_count+approved_exclusion_count, unresolved=0, 실제 content 대조 후 서버만 certificate 생성. device 완료와 account 완료 구분, account는 active writer 고정 목록 기준이다.

`POST /community-ingest-v3/campaign/reconcile`은 서명된 `reconcile-request`를 받는다. 같은 generation/run/manifest의 commit과 header를 확인하며, 원문 현재 포인터가 v3이고 이번 캠페인의 같은 content·writer/grant receipt 및 성공한 목표 parser/registry 결과를 가리킬 때 covered다. receipt가 참조하는 run/manifest도 commit되어야 한다. writer 인계 전 같은 캠페인의 coverage는 재사용할 수 있지만 다른 캠페인·v2·다른 내용은 재사용하지 않는다. 같은 해시의 더 새 current revision은 옛 동일 내용 목표를 충족할 수 있다. 현재 동의 lineage와 원문 동의 lineage도 일치해야 한다.

최상위 결과는 account 합집합, 선택 `device`는 요청한 불변 manifest 항목 자체의 상태/건수/확인서다. account의 알려진 해시로 device의 null 원문을 채워 완료 처리하지 않는다. account pending + device complete, account complete + device pending 모두 가능하다. 밀려난 writer 또는 더 새 commit에 대체된 목록은 `superseded_waiting`/certificate=null. 제외 요청만으로는 승인되지 않으며, 승인된 content와 일치하는 서버 승인만 별도 분모로 센다. 일반 캠페인 확인서로 복구를 완료하지 않는다.

`target_sha256`은 source_report_key 순으로 정렬한 `{content_revision,raw_sha256,source_report_key,supplement_sha256}` 배열의 canonical SHA-256이다(기존 공용 target 벡터). Edge가 서명 후 서버 snapshot 배열을 정규화하고, DB는 잠금 안에서 배열의 현재값 일치와 전달된 바이트 해시를 검사한다. snapshot 경합이면 재시도 가능한 오류이며 확인서를 저장하지 않는다. parser/registry/current receipt의 내부 evidence fingerprint는 이 공개 digest와 별도로 보관한다. 확인서는 발급 시점의 역사적 증거다. 상태가 바뀐 뒤에는 새 request_id로 다시 대조하며, 동일 request_id 재생은 저장된 응답 그대로다.

`missing`은 source_report_key 오름차순 최대 500개, cursor는 마지막 키(hex64) 또는 null이다. 각 페이지 응답의 전체 건수는 해당 요청 시점의 전체 합집합 기준이다. 페이지 사이 변경 가능하므로 마지막 페이지에서 건수 합산으로 완료를 추정하지 않는다. 서버 certificate만 완료 근거다.

O3 시작은 `ops.v3_campaign_start(actor,request_key,reason)` 한 트랜잭션에서 계정/데이터셋·당시 모바일 writer·동의 상태를 고정한다. `snapshot_finalized_at`, `expected_participant_count`, `target_snapshot_revision`이 함께 저장된 세대만 확인서를 발급한다. 0명 확정과 미생성을 구분하며, 이후 참여자 삭제/철회로 고정 기대 분모를 다시 줄이지 않는다. `campaign_runtime_ready`는 기본 false로, 이 구현만으로 실제 캠페인 시작이나 O7/O12 전체 준비를 선언하지 않는다.

확인서 발급에는 `(generation, account_id, dataset_key)` participant가 존재하고 그 `target_revision`이 세대의 `target_snapshot_revision`과 같아야 한다. 시작 이후 새 계정을 자동 편입하거나 분모 밖에서 완료시키지 않는다. 미참여/스냅샷 불일치는 `campaign_not_participant`(409, 상태 재조회)다. 서버 승인 제외는 승인된 원문·보충값·revision에만 유효하다. 같은 키에 다른 current raw가 생기면 옛 승인 기록은 보존하되 제외 집계에서 빼고 미해결로 남긴다. 기기 확인서에도 같은 제한이 적용된다.

소유 충돌 raw는 foreign_hold로 비공개 보관하고 guard/통계/공개/챌린지 대상에서 제외한다. 정상 건과 같은 ACK/revision·queue 단계, 공개 조회 state/generic 사유. 본인 서버 목록에 포함한다. ops만 구체사유를 본다. 앱·확장에 '다른 사람이 공유' 문구 금지. 계정 KST 일일 신규 식별자 3,000 및 raw bytes 1GiB(잠정), 충돌과 무관한 429. 기존 식별자 재전송은 신규 수 제외, bytes는 별도 계산한다. 공개 집계 결과 차분 채널은 여전히 남는 위험이며 식별자 선점 대응은 D7에 따라 이번 범위 밖이다.

## 신호·호환·사본

Realtime `community-campaign:<JWT UUID>` private topic, event campaign_changed, payload `{generation}`만. 본인 authenticated SELECT만 허용, client INSERT 금지, 서버 send(private=true). 동의/10건 없이 수신 후 status 재조회, 주기 점검 fallback. 206 v2.134.10/messages RLS on·정책0개 확인, 실제 구독은 로컬 시험/승인된 선배포 뒤 검증한다.

parser compatibility community-v3-parser-1, schema/verifier/canonical ID는 compat.json. diagnostics는 ops `contracts/diagnostics-v1` 별도 함수 계약. auth는 v3 계약을 복사하되 Google 검증기를 실행하지 않는다. 각 소비자는 자기 소유 worktree에서 byte copy한다.

```
python3 scripts/integration/sync_contract_copy.py --manifest community-ingest-v3
python3 scripts/integration/sync_contract_copy.py --contract community-ingest-v3 --to <target>
python3 scripts/integration/sync_contract_copy.py --contract community-ingest-v3 --to <target> --check
```

보관 정의/공통 고지 문장은 retention.md 및 사용자 지정 `.team/privacy-text.md`. 계약 MANIFEST에 runtime·schema·vector 포함. 원본 사본 직접 수정 금지.

판정 우선순위 패치(play-integrity-v3.2): 요청 결합/신선도 검증 뒤 deviceRecognitionVerdict에 MEETS_DEVICE_INTEGRITY가 없으면 primary reason=device_integrity_failed. 빈 배열 또는 Google 규격상 필드 생략은 detailReasonCode=no_attested_device_labels. Basic/Strong은 선택적 라벨이므로 미제공을 별도 평가 실패로 단정하지 않는다. appRecognition=UNEVALUATED는 secondaryReasons=[app_unevaluated]로 별도 보존한다. 단말 주장으로 판정을 대체하지 않는다.

공개 사유 패치: 세션 error.reason_code는 device_integrity_failed/app_unrecognized/play_services_unavailable/attestation_temporary/attestation_configuration_error만 허용한다. Google 원판정 등급 배열과 내부 secondary/detail은 앱으로 보내지 않는다. D11 정정에 따라 서버는 Google 판정을 구조화 allowlist로 90일 보관한다(appRecognitionVerdict, deviceRecognitionVerdict 라벨, appLicensingVerdict, 패키지/요청해시 일치, timestampMillis, versionCode/인증서 digest, 제공자/판정 시각/attempt ID). 원본 토큰은 저장하지 않는다. 콘솔은 해당 구조화 필드와 상세 사유 코드를 읽지만 앱에는 공개 reason_code 5개만 전달한다. deviceRecognitionVerdict 생략은 Google 규격의 빈 판정으로 처리하고, 존재하는 비배열/null만 verdict_invalid다.

D11 운영 분류: build_not_allowed는 attestation_configuration_error(503), attestation_expired/request_binding_invalid는 attestation_unavailable+공개 attestation_temporary(503)다. Play 출시 전에 서버 허용 versionCode 목록을 먼저 배포하고, 허용되지 않은 versionCode 급증을 서버 설정 경보로 관찰한다.

만료 nonce 분리: nonce가 없거나, 이미 소비됐거나, 서명으로 묶이지 않았거나(`request_hash=''`), 유효 시간이 지난 경우는 HTTP 409 `attestation_nonce_expired`(`retryable: true`, `reason_code: attestation_temporary`, `retry_mode: reattest`, `retry_after_seconds: 1`, HTTP Retry-After 헤더 없음)다. 1분이 지나도 끝나지 않은 검증 요청, Google 장애, 설정 오류는 각각 기존 503 `attestation_unavailable` / `attestation_configuration_error`를 유지한다. nonce 발급은 사용자당 시간당 24회로 제한하며(429 `rate_limited`), 이미 발급된 같은 request_id 재시도는 이 상한에 걸리지 않는다.

증명 재시도: `/attestation/session`이 error.retry_mode=reattest를 반환하면 **기존 nonce/token/request/attempt를 폐기하고 nonce 발급부터 새 attempt·새 request ID·새 Google 토큰으로 다시 시작**한다. attestation_expired/request_binding_invalid/attestation_nonce_expired 및 명시적 일시/설정 검증 실패는 이 경로다. 설정 오류는 설정 복구·backoff 후 재준비한다. 같은 실패 토큰의 재전송은 저장된 실패를 반환하며 decode와 시간당 quota를 다시 쓰지 않는다.

error.retry_mode=same_request는 검증이 진행 중인 동일 요청에만 쓰며 Retry-After 뒤 같은 request를 확인한다. HTTP 응답 자체를 잃은 경우도 먼저 같은 request를 재전송해 저장된 성공/실패를 찾는다. 저장된 결과가 없고 검증 lease가 끝났으면 reattest로 전환한다. raw event_id/content identity는 세션 재준비 때문에 바꾸지 않는다. 공통 장애 집계는 **code만으로 판단하지 않고** 내부 reason_code가 Google/네트워크 장애인 경우만 센다. 만료/요청 결합 오류는 공통 장애·infra_exempt 자동 판단에서 제외한다.

서명 scope 공급: upload session 응답의 upload_scope(account_id,dataset_key,connection_id,consent_grant_id,consent_epoch,writer_epoch)는 서버가 증명에 결합한 값이다. 앱은 배치 서명에 이 값을 그대로 사용하고 새 status 값으로 임의 교체하지 않는다. status.account.consent_epoch도 제공하므로 정책/동의 변경을 감지해 세션을 새로 준비한다. auth consent protocol3 응답은 protocol3/grant 결과이며 기존 protocol1 요청은 그대로 protocol1이다.
