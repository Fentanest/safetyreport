# 폐지 campaign lane의 남는 HTTP 요구 대조

2026-11-15. 원 시험 `test/community/campaign/campaign_lane_test.dart`는 이식 갈래가 보존한 원문을 기준으로 대조했다. 제품 campaign 차량의 새 실행·manifest/commit/due 소비는 D185/D206/D211 및 CONTROL 삭제 커밋 d3ce2091로 폐지됐다. 일반 전송의 current·lease·revision·예산·재개 요구는 폐지하지 않았다.

원 표21행 중 차량 자체2행(`runCampaignLane` 실행, campaign due worker 소비)은 폐지로 따로 두고, 같은 caller-current 거절을 적은2·9행을 한 요구로 묶으면 남는18행이다. 아래 PASS는 실제 실행한 이 브랜치 결과이며 통합 브랜치의 consent_catchup 로드 실패가 고쳐졌다는 주장은 아니다.

실행 근거:
- A: `/tmp/optlink-port-lane-retained-final.txt`: 정상 HTTP 계약11 +candidate scope21 +원 SQL joint8 +upload_control43 =83 PASS, 표준 concurrency2.
- B: `/tmp/optlink-normal-resume-contract-checked.txt`: resume state8(48 seeded guard sequences +14 lifecycle recipes 포함) +resume review14 +normal binding recovery10 =32 PASS.
- C: `/tmp/optlink-cloud-d239-final-suite.txt`: Cloud/common writer/HTTP lifetime/uploader 등117 PASS.
- D: `/tmp/optlink-port-retired-scope-final.txt`: 원 scope/namespace/floor 보존을 더 강하게 확인하는 retired data3파일42 PASS.

약칭 H=`test/community/v3/normal_http_resume_contract_test.dart`, R=`test/community/v3/resume_state_machine_test.dart`, U=`test/community/upload_control_test.dart`, F=`test/community/v3/campaign_candidate_scope_test.dart` + `retired_campaign_fixture.dart`.

| # | 원 시험 요구 | 현재 대응 시험 파일:이름 | 같은 값·실행 |
|---|---|---|---|
| 1 | 시작 거부·완료·지연(P2-B) | H:`normal start refusal and missing token consume no HTTP; same original resumes after permission`; U:`cooldown holds for every trigger and survives a restart` | 거절 actual0/budget0/sequence0, 원 요청 허용 뒤1회·완료 추가0; A/C PASS |
| 2 | 실제 전송 횟수로 예산 집계(P2-D) | H:`normal total budget one retains exact original and resume polls once without another ingest` + `bounded/queued`의 모든 pass | 실제 sink 수=business+control committed, outstanding0, total 상한; A PASS |
| 3 | 401 재시도 실제 전송 셈 | H:`normal 401 consumes two actual attempts and retry keeps original signed bytes` | raw2/같은 signed body/서버 ingest효과1, 재개 receipt1; A PASS |
| 4 | ingest 전 upload lease 상실(P2-C) | H:`normal lease change while JWT is awaited stops raw and budget consumption`; U:`losing the lease mid-run stops new batches` | 실제 lease release 뒤 raw0/예산0, 원 batch 보존; A PASS |
| 5 | normal→campaign→normal source revision 단조(P2-A) | F:`I10f normal cannot adopt retired ... identities even for newly observed same source` | 실제 옛 signed campaign body/rev21·22 유지, 새 normal은 정확히 원 floor+1; A/D PASS |
| 6 | 호출자 대역 거부·허용·재개 | H:`normal start refusal and missing token consume no HTTP; same original resumes after permission` | 폐지된 callback 차량 대신 production V3Http/egress current·token gate; 원body로 허용 재개1회; A PASS |
| 7 | V3Http/caller current 끊김(원2·9행) | H:`normal caller change while JWT is awaited stops raw and budget consumption` | token await 중 caller 변경, raw0/예산0/ACK0/원batch1; A PASS |
| 8 | 진행 중 caller 취소 | H:`caller cancellation after actual raw sends no following envelope and preserves original batch` | raw1 뒤 취소, 다음 envelope0·late ACK0·원batch 불변; A PASS |
| 9 | maxRequests=1 뒤 중단 | H:`normal total budget one retains exact original and resume polls once without another ingest` | 정상 shared SliceSendBudget의 maxTotal=1(ingest/receipt 모두 실제 요청), pass당1·재개후추가ingest0; A PASS |
| 10 | JWT 대기 중 grant 교체 | H:`normal grant change while JWT is awaited stops raw and budget consumption` | 실제 CommunityStore.context grant 교체+production v3QueueFence, raw0/예산0/ACK0/원batch 유지; A PASS |
| 11 | JWT 대기 중 lease 상실 | H:`normal lease change while JWT is awaited stops raw and budget consumption` | token await 안 실제 upload lease release, raw0·미소비; A PASS |
| 12 | JWT 대기 중 epoch 교체·늦은 쓰기 금지 | H:`normal epoch change while JWT is awaited stops raw and budget consumption`; 기존 normal_app_runtime의 binding late ACK 시험 | 실제 context writer_epoch8 교체, raw0/ACK0/원batch1. 응답 뒤 쓰기 보호는 원 common authority runtime 별도 값 시험; A/C PASS |
| 13 | head 저장 뒤 floor 쓰기 중단·재개 | H:`normal interrupted head-floor write recovers same ID then A-B-A strictly raises revision` | 실제 SQL head durable/floor 없음 →reopen 같은 ID/floor1복구 →B2/A3; A PASS |
| 14 | 작은 slice가 완료 receipt 반복 없이 전진 | H:`normal total budget one retains exact original and resume polls once without another ingest` | 두 total1 pass로 ingest1/receipt1, 다음 pass raw0; A PASS |
| 15 | 100건 +total4 재개 | H:`100 normal sources complete across total-four resumes without duplicate ingests or receipts` | actual durable source queue·20개 창·SQLite reopen, pass총raw≤4, ingest100/unique100/receipt100개 각각1회·pending0·최종추가0; A PASS |
| 16 | published/pending/failed/unknown 혼합100 전진 | H:`100 mixed historical receipts do not monopolize bounded fresh normal progress` | 각상태25 보존, total4 반복에서 새5건 전진, 총ingest105/unique105·옛parse결과 성공으로 변경0; A PASS |
| 17 | 복구 batch 첫 receipt의 원 namespace | H:`normal total budget one retains exact original and resume polls once without another ingest`; F의 원 metadata 보존 | normal 원 receipt `_head_namespace=''` 유지. 과거 campaign receipt는 원 namespace/bytes 보존·소비0(D211)이며 normal 전송 새1회; A/D PASS |
| 18 | resume_guard_allows_verified_new_intent | R:`fix2_late_older_quarantine_cannot_lower_guard`; `fix2_seeded_guard_sequences_check_every_transition` | 늦은옛격리가 최대 wire/journal/time 낮춤0, clock/journal만으로해제0, 실제 다른 attested 관측 뒤 새A 허용; B PASS |
| +1 | store_sql lease-in-tx | `test/community/v3_joint_transaction_test.dart:upload lease acquire renew and owner-scoped release join the original normal writer tx` | acquire/renew/다른owner release0/자기release 원 AuthWriteContext·원tx, native begin/end1·열린permit0·최종lease0; A PASS |

새 계약 시험은 실제 CommunityStore/SqlV3State/V3SourceQueue/V3Upload/V3Http/OwnershipEgress/SliceSendBudget와 MockClient HTTP를 쓴다. JWT 경합은 서로 다른 test 이름만 둔 동일 bool 대체가 아니라 실제 context grant·writer_epoch·lease를 바꾸고 production v3QueueFence가 읽는다. Native/기기/서버/정부/push/배포는 이 표의 검증 범위가 아니다. Native 원 writer 합류는 별도 joint/common-authority host 시험의 fake port로 확인한다.
