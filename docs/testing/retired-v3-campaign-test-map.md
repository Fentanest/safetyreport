# Retired v3 campaign tests → retained normal requirements

D185/D206 remove campaign/requery products. CONTROL removal/wiring `aec58c30`,
`d3ce2091`; UPLOAD retired entry/import cleanup is preserved in branch history.
D211 explicitly prevents using campaign receipts as normal completion evidence.
The original three files are preserved byte-for-byte in
`test/community/v3/.reference/*.dart.reference` (not executable product tests).

The retained matrix still uses actual SQLite, production envelope signing and
normal V3Upload. It never invokes a retired producer to fabricate old history.
A retired entry is tested for **SQL state / session / sequence / signer / HTTP0**;
normal upload is then exercised to prove progress, independent identity, original
body/ACK/receipt preservation and restart without a second HTTP.

| Original cohort | Disposition / executable counterpart |
|---|---|
| I10e ambiguous batch+batch / batch+renewal / renewal+batch / renewal+renewal | Candidate selection ambiguity is retired. `campaign_ambiguity_test`: each stored pair stays immutable, old execution effects0, one healthy normal upload and restart additional0 |
| I10e tracking+renewal receipt admission | Active old receipt polling is retired. Same file checks stored ACK/receipt remains unchanged and only the new normal receipt request is allocated |
| I10f 3 pair shapes × first/next/restart (9) | Active campaign chunks are retired. `campaign_candidate_scope_test`: each boundary preserves old packets and executes independent normal work once |
| I10f normal bypass for 3 pair shapes (3) | Normal may send freshly observed same-source JSON but cannot adopt old campaign IDs/ACK. New normal identity and revision above retained floor are asserted |
| I10f unique active canonical / canonical-only / renewal | Campaign canonical adoption/reissue is retired. Canonical/batch/renewal bytes survive; no old packet is transmitted or signed as normal |
| I10f missing head/origin / reverse index loss / off-chunk tracking+renewal | Removed audit permission is never reconstructed. Old entries are inert and normal progress/reopen is independent; raw malformed/unknown normal origins stay covered by `upload_test` resume decode/ACK tests and readonly snapshot invalid/unsupported cases |
| I10f inactive canonical / unknown run / permission rebuild | No campaign restoration/permission exists. Inactive originals remain unchanged and retired execution is rejected before effects; normal scope remains independent |
| Headless cached/noncached × head-loss (4) | Old campaign replay is retired. `campaign_resume_test`: body+ACK/canonical/head-loss cases execute no old work, while same-source normal receives a NEW normal event exactly once |
| Legacy pending/tracking/finished-by-other worker | Original target adoption is retired. Stored request/ACK/receipt bytes survive normal execution and DB reopen |
| Unique renewal / quarantine / superseded | Old envelopes never renew or resurrect. The fixtures contain the actual corresponding stored body/marker shapes; normal crypto counts are independent |
| Changed grant / owner / manifest / run | Tests vary actual current issued scope/owner/dataset, retired manifest or current run. The original wire scope stays unchanged; normal payload uses actual new scope/run and no old identity |
| Original head loss / seeded restart sequence | Tests really drop the old head or perform repeated close/reopen+denied calls. Original packet bytes remain unchanged and normal resume adds HTTP0 |

Scheduling indexes are distinct from evidence: removal of retired `receipt_due`
work is permitted by product removal; full original ACK, receipt and signed body
remain immutable. Tests count receipt API requests so removing an index cannot
hide unintended old-product HTTP.

Normal replay/body/head-loss, monotonic revision, exact original ACK and
quarantine/floor semantics are additionally exercised by the retained
`upload_test`, `resume_review_regression_test`, `resume_state_machine_test`,
`normal_binding_recovery_test`, and `quarantine_barrier_projection_test`; those
requirements are not declared obsolete merely because a campaign vehicle is gone.

Execution status is reported in the UPLOAD status/logs; names in the additional
normal files above are requirement counterparts, not an assertion that every
old normal resume fixture has already been adapted. The broader normal resume
state-machine migration remains a separately tracked regression task.

## 정상 재개 state machine 대조 (2026-11-15)

`resume_state_machine_test.dart` 원문은 `.reference/resume_state_machine_test.dart.reference`에 보존했다.8개 요구 중 같은 grant epoch변경의 무조건 supersede/new ID 기대는 승인된 C 복구 규칙으로 대체했다: 원 ID·binding_recovery 원 receipt·old batch epoch7·fake ACK0·ingest추가0. lifecycle의 A→B 뒤 오래된 A alias는 binding변경으로 재발급되지 않고 head/observation/floor·원batch보존·unsettled를 단언한다.

두 campaign generation guard 차량은 정상 content A→B→A→B→A의 wire1/3/5와 journal10/21/32로 바꿨다.48 seed의 모든 전이·원 qbatch no-replace·repair·최대 wire/journal/time·raw-free bounded metadata를 유지한다. campaign_generation은 normal의 null이다. 뒤늦은 옛 quarantine가 summary를 낮출 수 없고, 더 큰 journal/시간만으로 guard가 풀리지 않는다. 실제 격리 뒤 다른 내용의 원 ACK/attested receipt가 생긴 경우에만 새 A intent를 허용한다.

원 lifecycle14개 recipe 모두 유지했다. test file8 +기존 resume review14 +normal binding recovery10=32 PASS/concurrency2(`OPTLINK-UPLOAD`의 `/tmp/optlink-normal-resume-contract-checked.txt`), 변경시험 analyze0. 제품 동작을 시험 편의로 바꾸지 않았다.

## 폐지 lane·join·catchup 시험 정리 (2026-11-15)

D185(캠페인·신고 유효성 검사 제거)·D206(동의 뒤 전체 동기화)·D211(옛 캠페인 수신은 완료 근거 아님) 및 서버 `20261114044343_retire_challenge_campaign.sql`(캠페인 retired·challenge off) 이후, 아래 시험은 폐지된 차량(join·campaign lane·옛 catchup lane)을 직접 돌려 `feature_retired`·`rejected`·`V3Failure` 또는 침묵된 join(chdisp null)으로 빨갛게 남았다. 원문은 각 디렉터리의 `.reference/*.dart.reference`에 byte 그대로 보존했고(cmp 확인), 요구는 아래 대응으로 값에 남아 있거나 결정으로 폐지됐다. 대응 시험을 지워서 통과시키지 않았다.

- `campaign/campaign_lane_test.dart` 21개 중 빨간 15개를 제거하고 6개·fixture helper(openLane·liveCtx·testSession·fakeDer·decodeBody)는 유지했다. 같은 파일이 `campaign_authorized_lane`·`control/slice_session_injection`·`control/product_registry`·`control/product_activation`의 fixture import이므로 파일 자체는 삭제하지 않았다. 21개 요구 전체의 대응표는 `docs/testing/normal-http-retained-contracts.md`(원 표21행→차량 자체 2행 폐지·18행+store_sql 1행 이식)이며, 대응 시험 `normal_http_resume_contract`·`resume_state_machine`·`upload_control`·`campaign_candidate_scope`·`v3_joint_transaction` 91건을 이 브랜치에서 직접 실행해 전부 통과했다. 차량 자체 2행(runCampaignLane 실행, campaign receipt due의 일반 due worker 인계)은 D185/D206/D211+CONTROL d3ce2091로 폐지됐다.
- `campaign/campaign_transport_test.dart` 12개를 제거하고 2개(`V3HttpCampaignTransport` 실제 route, `resume_atomic_transition_crash_matrix`)는 유지했다. 차량 요구 8개(purpose envelope·campaign head·M1c-A namespace·manifest target·lane 충돌 없음·normal lane에서 campaign batch 재개·head 재사용 규칙·stale override)는 D185/D206/D211+d9ad53b2(정상 업로드에서 폐지 제품 소비 중단)로 폐지됐다. `campaign pending batch 재개`는 D211과 정면으로 충돌하므로 대체 요구(`campaign_candidate_scope`의 옛 정체성 사용 금지 단언)가 반대 방향을 값으로 지킨다. 일반 불변 4개는 일반 대응이 있다: ACK-저장/batch-제거 중단 뒤 캐시 ACK finalize(`upload_test`의 `resume_cached_ack_finalizes_without_network_budget`, batch 제거·ACK 보존·tracking 불변까지 같은 값), 다이제스트 불일치 격리(`wrong ACK never commits`, `quarantine_barrier`), key_mismatch 격리+정상분 진행(`oversized raw is isolated`+`wrong ACK`+`frozen_body_validation`의 key_mismatch quarantine), finalize tracking 재개(`cached_ack_finalizes`+재개 100건 reopen). 대응 파일은 이 브랜치에서 통과했다.
- `campaign/campaign_target_recovery_test.dart` 원문 전체를 `.reference`에 보존하고 파일을 삭제했다. head 손실 뒤 target 보존·재서명 없음의 일반 요구는 `normal_http_resume_contract`의 head-floor 재개(같은 ID 복구·A-B-A 단조 증가)가 값으로 지킨다. frozen commit 필드·manifest/commit endpoint·`campaign_target:` 단언은 차량 전용이라 폐지됐다.
- `campaign/campaign_authorized_lane_test.dart`의 U-N lane 실행 1개를 제거하고 fence 시험 1개는 유지했다. U-N writer 자체는 harness의 다른 시험들이 계속 단언한다.
- `catchup/catchup_lane_integration_test.dart` 원문 전체를 `.reference`에 보존하고 파일을 삭제했다. 재동의 뒤 lane 전송 차량은 D206의 새 전체 동기화로 대체됐고, 대응은 `services/personal_sync_entry_test` 34건(이 브랜치 통과: 재동의 뒤 private backlog 정확 1회·재개 뒤 추가 0)이다.
- `challenge/m1e_join_test.dart` 10개를 제거하고 store 수준 5개(트랜잭션 원자성·비SQL 거부·write-once·S4'·qack)는 유지했다. V3Upload는 d9ad53b2부터 join을 받지 않으며(`Object? challenge` 무시), 대응은 `v3/retired_product_upload_test`(정상 ACK이 옛 challenge 바이트는 보존하되 소비·queue 0, 폐지 envelope는 효과 전 `feature_retired`)이다.
- `challenge/m1e_recovery_test.dart`의 온라인 경로 결합 1개만 제거하고 sweep 11개는 유지했다. sweep 운용자의 호출자 제거는 CONTROL의 폐지 runner 정리 몫이다.
- `campaign/control/product_activation_test` 3개·`product_registry_test` 2개는 손대지 않았다. `CampaignSliceWiring`·slice runner의 CONTROL 소유 동작이며, 폐지 lane 위에서 slice가 retry를 잡지 못해 실패한다. 통합에서 CONTROL이 판정한다.

## iOS v1 session flow 하네스 보존 (2026-11-15, D261)

이번 출시는 Android(Google Play)만이다. iOS native 제어 v2는 D227 iOS B와 같은 iOS 출시 차단 항목이다
(`contracts/campaign-control-v2/README.md` 「D227 iOS B — selected execution/release profile」의 DEFERRED_IOS 목록).
`test/native/ios_campaign/session_flow.dart`는 Swift host(`protocol 1`, `campaign_control_v1` 채널)를
`CampaignSliceWiring`(v1, `aec58c30`에서 폐지)으로 몰던 하네스라, Dart가 v2 채널만 쓰는 지금 설계로는 컴파일될 수 없다
(`flutter analyze` undefined_identifier 5건). 원문은 `test/native/ios_campaign/.reference/session_flow.dart.reference`에
byte 그대로 보존했고(cmp 확인), 이 파일만 부르던 `tool/ios_s2/run_review_host.py session-flow` 단계도 함께 뺐다.

| 원 시험 | 처리 / 대응 |
|---|---|
| iOS v2 session flow (Swift native 제어+실제 SQLite+합성 인증: 로그인 확정→refresh→계정 전환→logout, auth_authority logged_out) | iOS native를 v2로 옮길 때 `AuthControlWiring.invoker` 위의 v2 하네스로 다시 작성한다. 그 전까지 **iOS 출시 차단(DEFERRED_IOS)**. Android에서 같은 요구(로그인 확정·refresh·계정 전환·logout·보호 진입/종료)는 `test/community/auth/auth_session_producer_test.dart`(확정·refresh·계정 전환·disconnect), `test/services/community_auth_service_test.dart`, `test/community/auth/auth_reset_producer_test.dart`(logout 단계), 실제 Kotlin host 위의 `test/services/notification_auth_entry_test.dart`·`test/staging/staging_auth_product_test.dart`가 값으로 지킨다. Android 통과를 iOS 통과로 옮겨 세지 않는다 |

## 실스택 수직 시험 live_stack_test 정리 (2026-11-15)

`test/community/live_stack_test.dart`는 기본 실행에서 건너뛰는 실제 로컬 스택 시험이다(지도 레포
`scripts/integration/compose_supabase.mjs`로 만든 일회용 합성 Supabase `ci0926-int`+mock Kakao). 2026-11-15 일회용 스택으로
실행했다. 원문은 `test/community/.reference/live_stack_test.dart.reference`에 byte 그대로 보존했다(cmp 확인).

- 시험 2(동의문 정본·해시 동의·게이트 통과)와 시험 3(GoTrue identity의 카카오 회원번호·옛 세션 보충)은 유지했다. 4bc266f3이
  setUp에 인증 프로토콜 어댑터(MethodChannel 목)를 넣은 뒤 이 파일은 시험 바인딩을 초기화하지 않아 실행하면 바로 실패했다(기본
  skip이라 드러나지 않음). 바인딩을 초기화하고 바인딩의 HTTP 차단만 걷어 고쳤고, 일회용 스택에서 2/2 PASS.

| 원 시험 | 처리 / 대응 |
|---|---|
| standalone capture → upload ACK → public → manifest → remote revoke blocks | v3 전환 뒤 업로더는 `V3AppRuntime` 경로이고(Play Integrity 증명, `v3CloudProject` 설정 필요) 시험은 옛 원장 `private.community_ingest_events`를 단언해 요구 모양이 바뀌었다. 폐지. 앱 쪽 부분 요구는 기본 실행의 가짜 서버 시험이 지킨다: ACK·영수증·공개 = `v3/upload_test`('signed upload durable ACK/receipt and restart loss', 'wrong ACK never commits; wrong receipt cannot publish'), `v3/normal_app_runtime_test`('... obtains actual ACK and receipt'); 철회 뒤 차단 = `upload_background_test`('explicit refusal (consent revoked · re-login needed) is recorded and the context is turned off'). **실제 서버와의 끝단 연결(업로드 ACK → 공개 → manifest → 원격 철회 차단)을 v3 경로로 지키는 기본 실행 시험은 없다 → S20 실기기 E2E(스테이징, Play Integrity)에서 확인 — 출고 전 필수.** |
