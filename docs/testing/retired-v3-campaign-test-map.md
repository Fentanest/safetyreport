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
