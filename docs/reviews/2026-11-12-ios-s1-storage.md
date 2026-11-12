# IOS-S1 저장 계층 시험 증거

검증 범위는 Mac host와 iOS 26.5 x86_64 Simulator다. 요청된 S1c 시험·Demo 캡처는 완료했다. 실기기, Apple 로그인/서명, 최소 지원 OS runtime, Linux host 및 Android 기기 실행은 **NOT_RUN**이다. SDK의 arm64/iOS15 object compile은 해당 OS/device/AOT 실행 증거가 아니다. 구현자와 대척점 모델의 고정 커밋 검수는 별도다.

## 실행 결과

| 실행 | 결과 | 로컬 원본 증거 (`.agent-runs/ios-s1/`) |
|---|---|---|
| Mac 기존 저장 전수, 실제 Darwin 파일 IO/OFD + 원래 helper/ledger fixture | 64파일 **443 PASS**, 실패/skip 0 | `storage-host-final-verified.jsonl`, `host-suite-results.json` |
| iPad 제품 backend, 기존 변환·복원·격리·교환 assertions 그대로 | 최신 소스 9파일 **88 PASS**, 실패/skip0 | `ios-product-r5-final.log`, `generated-r5-final.log` |
| 같은 최신 실행의 제품 core | **12 PASS**, 합계100/실패0/skip0 | `ios-product-r5-final.log` |
| 추가 부모 journal/actual archive path/query-close + FULL VFS 오류 | 최신 core12+VFS1 **13 PASS** | `ios-product-r5-final.log`, `ios-vfs-r5-final.log` |
| 실제 두 Flutter engine destroyContext, txn/cursor/raw와 독립 fstat 관측 | **1 PASS**, 최신 재실행 | `engine-xctest-r5-final.log` |
| 실제 두 engine, published 교환의 borrowed transaction close→exchange adopt | **1 PASS**, borrowed close receipt 이후 adopt·dataset·반복 복구 | `engine-xctest-r5-final.log` |
| 외부 앱 SIGKILL 14경계, 재시작 | **14 PASS**, 각 경계 카나리아 PASS | `simulator-kills-r5-verified-final.log`, `simulator-kills/results.json`, `r5-guard.jsonl` |
| iPhone/iPad 실제 main→Demo→대시보드 및 framebuffer | **각1 PASS**, 합성100건/integrity=ok/실제캡처 | `demo-iphone-r5-third.log`, `demo-ipad-r5.log`, `demo/*-proof.json` |
| native C ASan/UBSan·SDK compile·ABI/errno/OFD/receipt/claim/owned tree | 앞선 실행 PASS; r4 후속 실행은 U 중단, r5 재실행 없음 | `ios-owned-scope-native-final.log`, `native-sdk-final.log` |
| 실제 파일 worker/creator kill·독립 inode/FD 관측·orphan FD close | PASS | `processed-stage-worker.log` |
| Android/Linux 구현·SQLite C bytes 비교 | **121파일 동일**, 기준0e4f0010 | `r5-platform-bytes-final.json` |

부모 family의 pending journal/quarantine 보호는13개 제품 시험으로 확인했다. r5는 해당 보호가 포함된 최신 소스에서 원래9파일88개를 다시 생성해 전부 통과했다. lock 키 정규화 뒤 최신 재실행에서 core12개도 같은 로그로 통과했다. 추가 VFS1개는 별도 실행 증거다.

Mac late-request fixture는 FULL sync가 helper의 정상 idle grace를 넘기는 경우가 있어 그 시험 동안 일반 ping으로 같은 endpoint를 유지한다. assert/lease/receipt/retire 정책은 변경하지 않았다. 보강 전 재실행의442 PASS/1 FAIL도 `storage-host-final-regression.jsonl`에 남긴다. 보강 후 해당8 PASS(`late-endpoint-host.jsonl`), 전체443 PASS다.

## 원래 시험 ↔ Darwin 대응

원래 `test/storage` 각 파일의 Mac 결과와 제품 대응을 구분한다. Android channel mock인 원래 B2 시험이 통과했다는 이유로 제품 iOS coordinator가 검증됐다고 세지 않는다.

| 원래 파일 (`test/storage/`) | Mac PASS | 제품 iOS 대응/관측 |
|---|---:|---|
| `account_change_guard_test.dart` | 33 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `account_owner_test.dart` | 11 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `agency_registry_wiring_test.dart` | 10 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `b21_c97_family_alias_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b21_c97_retry_takeover_review_test.dart` | 2 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b21_fd01_review_test.dart` | 10 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b21_fix1_test.dart` | 7 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b21_reclaim_test.dart` | 12 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b22_4032_review_test.dart` | 12 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b22_raw_worker_test.dart` | 6 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_0dcb_review_test.dart` | 8 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_c781_community_owner_review_test.dart` | 4 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_c781_delayed_raw_review_test.dart` | 7 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_c781_recovery_completion_review_test.dart` | 2 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_fix1_test.dart` | 3 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_fix2_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b23_native_branch_review_test.dart` | 2 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24_self_cleanup_test.dart` | 7 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r2_fix_test.dart` | 4 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r3_concurrent_bootstrap_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r3_early_bootstrap_failure_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r_cold_ordinary_guard_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r_observer_bootstrap_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r_partial_release_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r_prune_barrier_review_test.dart` | 7 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b24r_raw_release_receipt_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2_gate7_handover_test.dart` | 1 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `b2g_concurrent_reclaim_test.dart` | 4 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2g_exchange_incomplete_record_test.dart` | 4 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2g_exchange_stage_test.dart` | 6 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2g_late_old_response_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2g_live_engine_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `b2g_open_boundary_test.dart` | 9 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `backup_restore_test.dart` | 12 | 동일 본문/assertions 12 PASS (`test/.generated_ios_s1/backup_restore_scenarios.dart`) |
| `bundled_sqlite_test.dart` | 1 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `connection_test.dart` | 4 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `crawl_parity_test.dart` | 9 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `db_copy_test.dart` | 4 | 동일 본문/assertions 4 PASS (`test/.generated_ios_s1/db_copy_scenarios.dart`) |
| `db_lease_recovery_test.dart` | 1 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `detail_raw_test.dart` | 3 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `exchange_recovery_test.dart` | 9 | 동일 본문/assertions 9 PASS (`test/.generated_ios_s1/exchange_recovery_scenarios.dart`) |
| `ffi_helper_outlives_owner_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `file_storage_c2_coordination_test.dart` | 5 | 제품 core/kernel + VFS fault/trace; 해당 원본 전체 제품 실행은 위88개에 포함된 경우만 |
| `file_storage_c2_interruption_test.dart` | 5 | 외부 `run_simulator_kills.py` 14경계 PASS |
| `file_storage_c2_p3_test.dart` | 6 | 제품 core/kernel + VFS fault/trace; 해당 원본 전체 제품 실행은 위88개에 포함된 경우만 |
| `file_storage_c2_quarantine_test.dart` | 3 | 동일 본문/assertions 3 PASS (`test/.generated_ios_s1/file_storage_c2_quarantine_scenarios.dart`) |
| `file_storage_c2_snapshot_test.dart` | 2 | 동일 본문/assertions 2 PASS (`test/.generated_ios_s1/file_storage_c2_snapshot_scenarios.dart`) |
| `known_defects_test.dart` | 5 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `migration_test.dart` | 15 | 동일 본문/assertions 15 PASS (`test/.generated_ios_s1/migration_scenarios.dart`) |
| `official_account_binding_test.dart` | 20 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `onboarding_db_open_test.dart` | 3 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `orphan_lease_open_test.dart` | 3 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `orphan_reclaim_test.dart` | 4 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `orphandb_cursor_review_test.dart` | 1 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `orphandb_scope_review_test.dart` | 3 | 아래 owner/helper/receipt/claim 대응 계약 + 실제2engine; 개별 원본을 제품 native로 그대로 실행한 것은 아님 |
| `override_geo_test.dart` | 1 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `parity_audit_test.dart` | 5 | 동일 본문/assertions 5 PASS (`test/.generated_ios_s1/parity_audit_scenarios.dart`) |
| `parser_vectors_test.dart` | 41 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `registry_vectors_test.dart` | 44 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `same_isolate_db_lock_test.dart` | 4 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `server_import_test.dart` | 34 | 동일 본문/assertions 34 PASS (`test/.generated_ios_s1/server_import_scenarios.dart`) |
| `sqlite_contention_test.dart` | 7 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |
| `storage_contract_test.dart` | 4 | 동일 본문/assertions 4 PASS (`test/.generated_ios_s1/storage_contract_scenarios.dart`) |
| `user_data_test.dart` | 3 | 공통 Dart 회귀(제품 iOS 전수 실행으로 합산하지 않음) |

### Coordinator·helper의 대응 경계

- `b21_*`/`orphan_reclaim`의 family별 claim 경쟁·중단 인계·결과 누적·late ACK는 `native/test/recovery_contract.inc`의 같은 C 구현 계약에 대응한다. owner detach/barrier와 SQLite-close를 분리하고 잘못된 host/resource/옛 pending receipt를 거절하며 claim 인계 시 operationId를 유지한다.
- `b22_*`/`ffi_helper_outlives_owner`/cursor 계열은 제품 `ios_storage_core_test.dart`의 worker actual-exit receipt/owner barrier 및 `RunnerTests.testRealTwoEngineDetachReclaimsTxnCursorAndRawOnlyAfterClose`로 대응한다. 실제 열린 FD가 관측된 상태에서 A.destroyContext, raw가 남으면 Busy와 독립 fstat FD>0, 정상 raw close 후 exact receipt·native slots0·FD0·미커밋 rollback을 검사한다. raw worker의 종료를 helper 종료로 대신하지 않는다.
- `b23_*`의 borrowed close·exchange 인계는 native `recovery_contract.inc`가 OFD를 닫지 않고 owner만 옮기는 계약을 확인한다. 실제 published journal+borrowed transaction의 두 engine 제품 시험도 최신 실행에서 통과했다.
- `b24*`의 creator-exit bootstrap/observer/부분 회수는 실제 OwnerHelperPortServer와 creator-exit listener/독립 observer를 쓰는 제품 engine/worker 시험 및 Mac 원래 시나리오에 대응한다. 관측기 종료·missing/late ACK·timeout은 성공 receipt가 아니며, 원래 모든 per-case 제품 execution을 했다고 주장하지 않는다.
- `OpenFdProbe`의 Mac 구현은 독립 libproc+fstat로 모든 descriptor를 열거하고, 한도를 다 채운 목록은 늘려 재시도한다. unlink된 inode도 기억해서 fstat로 구분한다. iOS 전용 observer는 getrlimit 범위 전체 fstat/inode scan이며 registry의 closed 값이나 F_GETPATH 실패를 근거로 닫혔다고 하지 않는다. libproc는 제품 iOS에 링크하지 않는다.

## 재현

```sh
export PATH="$HOME/.local/bin:$PATH"
sh packages/app_file_storage/native/test/run_storage_host.sh
python3 tool/ios_s1/generate_storage_suite.py
flutter test --no-pub -d C6CB8F44-CE1C-4DF4-8A0C-606027DB788D integration_test/.generated_ios_s1/main_test.dart
python3 tool/ios_s1/run_simulator_kills.py
python3 tool/ios_s1/capture_demo.py --device E0B0988D-387A-4ED9-BD73-0E8F1FCFA49A --name iphone
python3 tool/ios_s1/capture_demo.py --device C6CB8F44-CE1C-4DF4-8A0C-606027DB788D --name ipad
```

시험 fault dylib는 전용 시험 앱에만 설치한다. 제품에는 링크/환경 주입이 없다. `--reuse-verified-test-app`은 전용 entrypoint·현재 import된 Dart 원문 bytes가 kernel에 그대로 있고 native 입력이 링크 결과보다 오래된 경우에만 재사용하며 증명을 기록한다. stale source를 허용하거나 시험/무결성 검사를 생략하는 옵션은 없다.

외부 중단 경계는 journal_sync, prepared, deactivate 직후, publishing, metadata rotate 직후, copy_chunk, file_sync, rename 직전/직후, parent fsync 직전/직후, published, backup/journal cleanup이다. 각 실행은 정확한 old/new 파일 hash·모든 NULL/빈값/한글/줄바꿈/수치/시각/blob 값·dataset 일치·PRAGMA integrity_check·반복 복구를 모두 요구한다.


## r5 호스트 조사와 최종 판정

사용자 승인 07:33 KST 재부팅 후 15분 이내 읽기 조사에서, 호스트 전체 실행 정지의 원인은 **미확인**이다. 첫 RTLD_NEXT 재귀는 시험 앱 내부 현상을 설명하며 이미 direct original 참조로 수정됐다. 주입 환경은 simctl child 전용, SIGKILL은 설치 앱 경로/PID 확인 후 적용하며, Mac FD probe는 자기 PID의 FD만 열거·fstat한다. 무관한 gh까지 U 상태가 된 인과관계는 입증하지 못했다. 이전 exec 진단 로그는 헤더뿐이다. 종료 stall 보고서의 읽기 변환(`r5-shutdown-stall.txt`)도 최초 멈춤의 원인을 확정하는 증거로 쓰지 않는다.

최종 제품 코드(0561d1f5의 Documents lock 키 정규화 포함)에서 generated88+core12 **100 PASS**, 별도 FULL VFS **1 PASS**, 두 실제 engine XCTest **2 PASS**, 외부 실제 SIGKILL **14 PASS**, iPhone/iPad Demo **각1 PASS**다. 최신 실행 실패/skip0이며 앞선 실패를 성공이나 skip으로 치환하지 않았다. 전체 analyze 지적0(`analyze-r5-final.log`), Android/Linux/SQLite121파일 hash동일(`r5-platform-bytes-final.json`).

외부kill 최종14개는 독립 live FD/protection class3, exact old/new hash·모든 값·dataset·integrity·반복 복구를 모두 통과했고 rename/parent fsync 네 경계는 native gate=true다. `--reuse-verified-test-app`의 현재 Dart원문/native입력 검증은 `simulator-kills/reused-app-proof.json`에 남긴다. 매경계 및 각 시험 종료 뒤 gh가5초 내 종료했고, 시간 제한/U60초 감시의 wrapper도 최종 종료0이다(`r5-guard.jsonl`).

실패·진단 증거는 다음과 같이 구분한다. 수정한 시험 제어나 제품 보호를 우회하지 않았다.

| 증거 | 판정·대응 |
|---|---|
| `simulator-kills-r5.log`, `r5-runner-unified.log`, `r5-runner-sample.txt` | 첫 prepare 설정 누락. 전용 Dart 설정을 libc getenv로 읽도록 수정 |
| `simulator-kills-r5-second.log`, `r5-kills-partial-before-ack.json` | host unlink와 아직 진행 중인 checked matches 경쟁. 모든 await 후 별도 완료 ACK를 요구 |
| `engine-xctest-r5.log` | fixture prepared 복사의 exchange 권한 누락. 정상 WAL checkpoint/DELETE+withExchange로 구성 |
| `demo-iphone-r5.log` | 감시 ps5초 timeout. gh정상 확인 후 자기 그룹 중단; 감시 실패도 정리·기록하도록 보강 |
| `demo-iphone-r5-second.log`, `r5-demo-iphone-sqlite-failure.log` | Documents 직하 `./name` 대 `name` 예약 키 불일치. 파생 키만 normalize하며 root/owner/host/resource/role/kind/dbCheck 모두 유지. 후자는 실패 요약이며 재실행으로 덮인 내부 iphone.log의 원문이 아님 |
| `simulator-kills-r5-final.log`, `r5-json-poll-regression.log` | 보조 결과 polling의 부분 JSON. 부분 쓰기는 재조회하고 완료 ACK·완성된 실패 전파 유지, 별도 회귀PASS |

## 실제 Demo 캡처

두 Simulator 모두 실제 main과 Demo 버튼으로 기본 Documents 경로의 Demo DB를 열었다. 합성 신고100건과 integrity=ok를 확인한 후 host가 실제 framebuffer를 캡처했고 두 이미지를 직접 확인했다.

[iPhone 대시보드](assets/2026-11-12-ios-s1/iphone-dashboard.png) · [iPad 대시보드](assets/2026-11-12-ios-s1/ipad-dashboard.png)


## r6 Sonnet 검수 보완 (2026-11-12)

정식 검수 고정 커밋 `14d642e2`, 기준 `3d00f9a1`의 pass(P1 0/P2 1/P3 5)에 대한 한정 보완이다. 이번 자체 검증을 새 정식 검수로 세지 않는다.

### P2 디렉터리 내구성

- Darwin 전용 C `sr_sync`는 파일/디렉터리에 모두 fsync 뒤 F_FULLFSYNC를 요구한다. `sr_mkdir`의 새 디렉터리와 부모, `sr_rename`의 양쪽 부모, `sr_unlink`의 부모가 같은 함수를 사용한다. EINTR만 재시도하고 ENOTSUP 등 다른 오류는 그대로 반환한다. 약한 sync로의 fallback은 없다.
- Mac 임시 디렉터리의 O_RDONLY fd와 일반 파일 fd에서 fsync/F_FULLFSYNC 명령(51)을 직접 실행해 둘 다 0을 확인했다. native 계약 시험에서 FULLFSYNC=ENOTSUP 주입 시 파일·디렉터리 sync/mkdir/rename/unlink가 모두 ENOTSUP임을 확인했다. namespace 변경 뒤 sync 실패는 이미 일어난 변경을 취소했다는 뜻이 아니며, 성공 ACK 없이 기존 교환/복구 판단을 유지한다.
- SQLite VFS `xDelete(syncDir)`도 기본 VFS 성공 뒤 checked 부모 fd의 `sr_sync`를 요구한다. 실패는 SQLITE_IOERR_DELETE로 전파된다. Android/Linux 구현과 공유 SQLite C 소스는 수정하지 않았다. simulator 성공은 실기기 전원 손실 시험이나 iOS15 runtime 증거가 아니다.

### 세 거절 함수의 제품 호출처 전수 대조

`lib/`, `packages/app_file_storage/lib/`, `third_party/sqflite_common_ffi/lib/`에서 함수명·상위 API명·method 상수·onDowngrade를 검색했다(`db-api-callers-r6.txt`). 제품 lib의 일치는 Darwin handler 정의 3개뿐이고, deleteDatabase/readDatabaseBytes/writeDatabaseBytes API 호출이나 동적 method 전송, onDatabaseDowngradeDelete 설정은 없다.

| 함수 | 직접 호출하는 FFI 경로 | 일반 iOS 제품 도달 여부와 동작 |
|---|---|---|
| deleteDatabasePlatform | `sqflite_ffi_impl.dart:handleDeleteDatabase` → handler | (a) 제품 호출 없음. 일반 화면/동기화는 SQL open/query/insert/update/delete만 사용. `LocalDbService.clearAll`은 report_raw/report_detail_raw/geocode_cache/중복 projection/reports/sync_meta 테이블 SQL DELETE이며 DB 파일 삭제 API가 아니다. |
| writeDatabaseBytesPlatform | `handleWriteDatabaseBytes` → handler | (a) 제품 호출 없음. 복원은 `replaceFromBackup` → checked snapshot/staging → `LocalDatabaseExchange.publish`; PC DB 가져오기도 같은 교환 계층을 거친다. raw bytes 쓰기 API를 사용하지 않는다. |
| readDatabaseBytesPlatform | `handleReadDatabaseBytes` → handler | (a) 제품 호출 없음. 백업은 `exportBackup` → `copyDatabaseConsistent`, 외부 DB 검사는 `_prepareExternalDbSnapshot` → `copyReadOnlyDatabaseSnapshot`이다. |

로그아웃은 `ReportProvider.resetConfig` → 세션·설정 정리 + `LocalDbService.closeDb`이며 세 거절 함수를 부르지 않는다. 알림 초기화는 NotificationHistoryProvider 저장 경로, 합성 Demo 초기화는 위 clearAll이다. 그러므로 이번 조사에서 (b) 도달하는 호출처는 없다. 이는 **이 세 거절 API 때문에 막히지 않는다**는 판정이며, iOS 제품 화면·동기화·공유·백업·복원 전체가 출시 가능하다는 판정이 아니다. 해당 기능의 다른 플랫폼 채널/제품 연결은 후속 iOS 제품 통합 갈래에서 별도 검증해야 한다.

FFI 공개 API 자체는 남아 있다. 미래에 직접 호출하면 읽기/쓰기는 StateError가 전파되고, 삭제는 기존 공통 handleDeleteDatabase의 catch 때문에 거절이 삼켜져 파일이 남을 수 있다. 현재 제품에서 도달하지 않는 이 API를 지원 기능으로 표시하지 않는다. 후속 제품 통합에서 새 호출을 추가할 때 checked snapshot/교환을 사용해야 하며, 현재 거절을 우회해서는 안 된다.

### P3 처리와 남은 한계

- base xOpen 성공 뒤 후검사가 예외를 내면 SQLite에 실패를 반환하기 전에 실제 xClose를 호출하고 pMethods를 비운다. wrapper의 실제 close가 FD/family lease를 정리한다. close 실패는 health uncertain을 유지하며 성공 receipt를 만들지 않는다. 시험 전용 base xOpen callback에서 열린 파일을 rename+symlink로 교체해 후검사 실패를 강제하는 회귀를 추가했다.
- drain 등록 future를 admission에서 기다린다. 등록 실패와 handler의 동기/비동기 예외는 FlutterError로 보고하고 실패를 저장해 이후 admission에 명시 오류를 낸다. 포트 등록 충돌 회귀는 오류 보고·admission 거절·기존 포트 유지 여부를 확인한다. 빈 catch로 handler 오류를 삼키지 않는다.
- 보호 목록 121개는 전체 Android/Linux 동작의 증명이 아니다. 기존 JSON의 기준은 `0e4f0010`이며, 이번에 `14d642e2`와 비교한 121개는 모두 byte 동일이다. `3d00f9a1`과 비교하면 119개 동일, `linux_storage_platform.dart`는 당시 존재하지 않고, `database_file_kernel.dart`는 어노테이션 등의 차이가 있다(`r6-platform-bytes-*.json`). 공용 Dart/VFS 변경은 보호 목록 밖이며 diff 검토와 회귀 결과가 근거다.
- root_bindings는 경로별 device/inode를 기억하는 프로세스 수명 영구 목록이며 free하지 않는다. 제품의 고정 OS root 사용에서는 작지만, 서로 다른 root를 계속 등록하면 늘고 코드상 상한은 없다. 수가 강제로 제한된다고 주장하지 않는다. 이번에는 회수 정책을 바꾸지 않았다.

검증 최종 수치는 아래 확정 기록을 따른다. 모든 로그는 로컬 비추적 `.agent-runs/ios-s1/`에 보존한다.

### 실행 중 발생한 실패의 보존

- `native-r6.log`: 추가한 fault 시험의 디렉터리를 정리하지 않아 마지막 rmdir 단언 실패. 시험 정리 코드를 수정한 `native-r6-second.log`는 ASan/UBSan 전 계약 및 두 SDK object compile PASS다.
- `host-r6.jsonl`: 검증자가 둔 전체 600초 제한으로 종료(342개 성공/시험 오류0 시점). 이는 전체 묶음 통과가 아니다. 다음 전체 실행은 1800초 제한이며 assertion/시험 목록은 동일하다.
- `product-r6.log`: 기본 시험별 30초 제한에서 복수 복원·되돌리기 시나리오가 timeout, 계속 실행 중인 작업과 tearDown이 겹쳐 DATABASE_BUSY 및 후속 No element가 발생했다. generated 최종87 성공/실패2(정리 포함)이며 core 빌드 중 전체900초 제한도 만났다. 성공으로 치환하지 않는다. 최종 재실행은 CLI `--timeout 2m`, 전체2400초로 실행하며 FULLFSYNC/무결성 단언/시나리오는 그대로다.
- analyze 중 첫 brace lint, 새 FFI callback의 타입 누락, 테스트 import lint는 각각 수정했다. 최종 `analyze-r6-last.log`는 No issues found다. 동일 미해결 오류를 세 번 고친 사례는 없다.

### b23 10회 비교 확정

동일 SDK·동일 Android mock 9파일/14개 묶음·기본30초·같은 파일 순서로 각10회 실행했다. 기준은 분리된 detached worktree의 `3d00f9a1`, 현재는 제품 코드 `aaf377b2`와 동일 bytes다.

| 대상 | b23_native_branch_review 실패 실행 수 | 묶음 전체 실패 실행 수 | 관측 원인 |
|---|---:|---:|---|
| 기준 3d00f9a1 | 10/10 | 10/10 | 첫 borrowed raw 시험의 `/proc/self/fd` Directory.listSync → PathNotFoundException(기준의 Linux 전용 FD 열거). 매회13성공/1실패. |
| 현재 aaf377b2 | 0/10 | 1/10 | 8회차에 별개 `b23_fix2`가 기본30초 timeout(13성공/1실패). 나머지9회는 각14성공이며 마지막10회차도14성공. |

근거 `android-{baseline,current}-r6-{01..10}.log`, `b23-repetitions-r6.json`; 기준 카나리아 로그는 `baseline-guard-r6.jsonl`로 회수했다. 이번에 만든 baseline worktree만 시험 후 제거했다. 기준의 실패는 재현했지만 검수자가 본 단1회 실패와 같은 원인이었는지는 원본 실패 로그 없이 단정하지 않는다. 현재의 별개 timeout 역시 숨기지 않으며, mock 경로에는 이번 Darwin 수정이 실행되지 않는다. CPU 부하가 원인이라는 확정 증거도 없으므로 timeout 관측 사실로 남긴다.

### r6 확정 검증

| 검사 | 결과 | 증거 |
|---|---|---|
| native ASan/UBSan + iOS15 simulator/device SDK object compile | PASS(실기기 runtime 아님) | `native-r6-second.log` |
| Mac host, interruption 제외63파일 | **438 PASS / 실패0 / skip0**, 종료0/카나리아PASS | `host-r6-final.jsonl`, `r6-guard.jsonl` |
| flutter analyze --no-pub | **No issues found**, 종료0/카나리아PASS | `analyze-r6-last.log` |
| Android 채널 mock 9파일 | 마지막10회차 **14 PASS**, 반복 전체 결과는 위10회 비교 참조 | `android-current-r6-10.log` |
| 제품 simulator generated88 + core12 | **100 PASS / 실패0 / skip0**, 종료0/카나리아PASS, CLI --timeout 2m | `product-r6-final.log`, `generated-r6-final.log` |
| FULL VFS + 후검사 실패 close + drain 등록 충돌 | **3 PASS / 실패0 / skip0**, 종료0/카나리아PASS | `vfs-r6.log` |
| 외부 SIGKILL rename 관련4경계만 | **4 PASS**, actual_sigkill/native_gate/all_columns/idempotent=true, 독립 live FD 각5/class3, rename_before=old·나머지=new | `kills-r6.log`, `simulator-kills/results.json` |

네 경계는 rename_before/rename_after/parent_sync_before/parent_sync_after다. SIGKILL은 전원 손실 시험이 아니며 parent sync 경계는 기존 native fsync gate 기준이다. 이번에는 약한 sync 성공을 허용하지 않는 실제 FULLFSYNC 구현을 링크해 재빌드했다(reuse 옵션 없음). 이전 r5의 14경계 JSON·재사용 증명·build 로그는 `simulator-kills/*-before-r6.*`로 보존했다. 각 단계/kill경계 gh5초 카나리아 및 마지막 wrapper 종료0을 확인했으며 Mac 차단은 없었다.

요청된 r6 보완과 검증은 완료했다. 실기기/최소OS runtime/서명/push는 하지 않았다. ledger·decisions·HANDOFF는 수정하지 않았다. 실기기 전원 손실·보호 class 강제와 첫 잠금 해제·최소 OS 검증은 기존의 미검증으로 남는다.


## r7 dev 병합 준비 — blocked (2026-11-12)

### 완료한 변경과 범위

- `git fetch origin` 후 `origin/dev=99f7e87f2cc74a3a5f9f7c219f08fc2de5d5e613`을 **merge**한 커밋 `f11168b5`. 기존 S1 HEAD `9dd31719` 대비 upstream 51파일 변경을 받았다. CHANGELOG 충돌은 양쪽 기록을 모두 보존했고, `test/flutter_test_config.dart` 자동 병합 결과는 Darwin host 설정과 status cache의 test별 invalidate를 함께 유지한다. rebase/push 없음.
- P3-A 수정 `7d22da12`: `_drainRegistrationFailure`는 포트/owner 등록 실패에서만 설정한다. handler 예외는 기존 FlutterError 보고를 유지하되 admission을 영구 차단하지 않는다. 실패 시 기존 DB/lease 소유권을 임의 해제하거나 성공 close receipt로 바꾸지 않으며 다음 drain이 실제 close를 수행한다.
- 제품 VFS 회귀에 handler 오류 보고 → 같은 엔진 INSERT → 다음 drain 실제 close → exchange → 재open/4행/integrity 확인을 추가했다. 기존 등록 충돌의 보고·admission 거절·기존 포트 보존 단언도 유지했다. **새 회귀는 아직 실행하지 못했으므로 P3-A 검증 완료 판정은 보류**한다.
- `70f5e050`은 테스트 전용 외부 SIGKILL harness에 `drain_close_before/after`를 추가한다. 실제 열린 target DB를 drain handler가 닫기 직전/직후에 정지시키고, 독립 inode/FD 관측에서 각각 target FD>0/FD=0을 요구한다. 기존 class3·live FD·exact old/new·모든 컬럼·dataset·integrity·반복 복구 단언을 보존했다. 두 경계 모두 old가 정답이다. **미실행**이며 이전 14경계/4경계 결과를 r7 결과로 재사용하지 않는다.

### P3-B 호출처 판정

동일 엔진의 두 번째 isolate가 `DarwinStoragePlatform.listen`을 호출하는 제품 경로를 찾지 못했다. `DatabaseStorage._listen`은 isolate별 `_listening`으로 한 번만 등록하고, 호출 지점은 open/withExchange/withAdoptedExchange다. `LocalDbService._open`은 그 엔진의 onDrain을 closeDb에 연결한다. sqflite helper와 managed raw worker는 내부 FFI SQL을 수행하며 제품 DatabaseStorage.open/listen을 다시 호출하지 않는다. `PlateGroupSql._selectUnmanaged`는 바깥 isolate의 readActivity 안에서 Isolate.run의 raw select/closeAll만 수행한다. 파일 스캔·JSON decode·기관 snapshot·엑셀·중복 계산 worker도 데이터 계산/IO이며 listener를 등록하지 않는다. Android CommunityBackgroundWorker는 **새 FlutterEngine**으로 `communityBackgroundMain`을 실행한다. 이는 같은 엔진의 두 번째 listener가 아니다. 미래에 두 번째 제품 DB isolate를 추가하면 현 등록 충돌은 명시 실패하므로 별도 설계가 필요하다. P3-B 때문에 제품 코드를 바꾸지는 않았다.

### dev의 새 경로와 후속 iOS 범위

| 경로 | 코드 판정 / iOS 후속 범위 |
|---|---|
| `attestation/upload_session_cache.dart` → `v3/app_runtime.dart` | 캐시 자체는 Dart이며 기존 증명 경로에서 세션/발급 대기/거절 키를 재사용한다. provider.key/sign/token/nextSequence/deviceInfo는 기존 `com.fentanest.mysafetyreport/attestation` Android 채널이다. iOS 기기 증명/전송은 S2~S5에서 연결할 경계이며 이번에는 우회하지 않았다. |
| `v3/persistence.dart` SecureAttestationPending | 새 세션 키도 FlutterSecureStorage를 사용한다. AndroidOptions는 Android 설정이며 Darwin 플러그인이 있는 공용 API다. 새 Android 전용 저장소 호출은 아니다. iOS keychain의 실제 운영 세션 저장은 이번에 검증하지 않았다. |
| `gate/status_read_cache.dart`와 계정/V3/캠페인 소비자 | 30초 프로세스 메모리 캐시와 진행 중 요청 합류. 자체 native 채널/파일 저장 없음. 기존 하위 API·인증·소유권 경계는 그대로다. |
| diagnostics_delivery / WorkLog | 계정별 15분 전송 시도 간격은 기존 WorkLog의 `attestation` 채널(workLogClaim/Owns/Ack/Release/Probe 등)에 이른다. iOS에서 구현되지 않은 기존 진단 경계이며 S1 저장소 연결로 해결됐다고 보지 않는다. |
| CommunityBackgroundWorker.kt | 진단 예약/엔진 시작에도 15분 하한. Android Kotlin/WorkManager의 새 엔진 경로이며 iOS에서 이 Kotlin이 실행되지는 않는다. iOS 작업 예약/백그라운드 통합은 후속 범위다. |

코드상 새 Demo 차단 설계 문제는 찾지 못했지만, **병합 후 iOS 빌드·Demo 실행을 하지 못했으므로 런타임 호환은 미검증**이다.

### 실행 결과와 중단 근거

`.agent-runs/ios-s1/`에 원본 보존. 각 시작/종료와 수동 중간 gh 5초 카나리아는 통과했다. gh 실패를 관측했다고 보고하지 않는다.

| 단계 | r7 실제 결과 |
|---|---|
| `bash tool/verify_refactoring.sh`, verify.yml 기본 조건 | pinned Flutter 3.47.5, pub get --enforce-lockfile 성공, analyze 지적0. 기본 CI 태그 제외(`v3-external || perf`)로 전체 test 진입. **끝까지 완료하지 못함**: 마지막 진행 집계 4,338 PASS / 753 FAIL / 20 기존 skip, 112 실패 파일. 이 수치는 최종 완료 집계가 아니다. |
| 호스트 중단 | `r7-guard.jsonl`의 `monitor_timeout: ps 15s`로 guard 종료82. 실제 경과 약30분, 외부 3600초 제한 도달은 아님. guard가 검증 process group에 SIGTERM하여 test runner의 SIGTERM·정리 PathNotFound 예외가 뒤따름. Mac/bash3 cleanup의 `created_wrappers[@]: unbound variable`도 원문 기록. |
| 실패의 현재 근거 | 다수는 libc.so.6 부재, 일부 /proc·경로·파생 assertion·timeout. **origin/dev 대조 미실행**이므로 모든 실패가 baseline이라고 단정하지 않는다. `verify-r7.log`, `failed-files-r7.txt` 참고. |
| perf | 대기 driver가 guard82를 놓쳐 별도 perf를 시작한 실행기 실수. 약2분 후 해당 Flutter PID93017의 U 상태를 직접 관측해 즉시 후속 중단. 완료/통과 아님(`perf-r7.log`). |
| Gradle unit/lint | 직접 동일 task 명령 시도는 wrapper 부재로 exit127. CI script는 test 단계 이전 중단 때문에 wrapper 생성 단계에 도달하지 못함. Android SDK·Java Runtime도 없음. **NOT_RUN**. |
| Mac host 저장소 묶음 | **NOT_RUN** |
| 제품 generated88+core12 / FULL VFS+drain 회귀 / 두 engine XCTest | 모두 **NOT_RUN** |
| 새 close 전후 외부 SIGKILL / iPhone·iPad Demo 재캡처 | 모두 **NOT_RUN** |
| 최종 `flutter analyze --no-pub` | **NOT_RUN**. 앞선 CI analyze0은 harness 추가 이전 결과이며 최종 analyze로 세지 않음. |
| Python harness 문법 | py_compile 성공. 실제 kill 실행 증거는 아님. |

대기 driver는 `blocked` 문자열만 확인해 monitor_timeout(82)을 놓쳤다. 잘못 이어진 perf까지 포함해 결과를 보존하며 향후에는 guard의 종료코드를 직접 받아 비정상 종료 시 후속 발주를 막아야 한다. 작업자 대기 driver 2개와 monitor를 종료하고 **자신이 시작한 process group93017/83531에만 SIGTERM**했다. 다른 에이전트/daemon/기기는 건드리지 않았다. 재부팅·공용 프로세스 조작·실기기·서명·push 없음. 비교용으로 만든 깨끗한 r7-dev worktree만 정리했다.

**판정: blocked.** 사용자의 Mac 재차 막힘 중단 조건에 따라 무거운 시험을 더 실행하지 않는다. 병합 자체와 수정 커밋은 있으나 dev 병합 준비 완료가 아니다. 재개 시 먼저 호스트 상태를 확인하고, 전체 test를 실제 끝까지 완료 및 dev 실패 대조, 누락된 모든 r7 단계, 최종 analyze를 수행해야 한다. r6 Sonnet pass를 r7 변경/미실행 검증의 승인으로 확대하지 않는다. `.team` ledger/decisions/HANDOFF는 수정하지 않았다.


## r7 iOS 한정 재개 — 완료 (2026-11-12, 시험 HEAD a147cd38)

**이 절이 직전 r7 blocked 판정과 재개 지침을 대체한다.** 총괄의 11:22 KST 확인/범위 변경을 반영했다. 당시 U 프로세스0·gh 정상·Paseo health200·메모리 여유55%였고 load14/66/72(CPU8)였으므로, 직전 ps 지연/일시 U를 재발한 영구 정지로 확정하지 않는다. 재개 후에는 Linux CI 전체를 Mac에서 돌리지 않았다. 이전 Mac 실행의 753 실패/기존 skip/미완료 집계는 Android·Linux 회귀 판정 근거에서 제외한다. `0ce7e73a`의 Linux CI는 총괄이 Linux PC에서 수행하는 별도 판정이며, 여기서는 그 결과를 대신 주장하지 않는다.

### 재개 방식과 코드 범위

- 각 단계 전에 `uptime`과 load1<8을 확인하고 하나씩 실행했다. 중간 gh5초 카나리아를 유지했다. ps 지연은 중단 조건에서 제외하고, gh5초 실패 또는 자신의 프로세스가 SIGKILL 후60초 넘게 잔류할 때만 Mac 정지로 판단하도록 로컬 guard를 바꿨다.
- 시뮬레이터 부팅 직후 load가 크게 상승했지만 시험을 시작하지 않고 기다렸다. S1의 두 시뮬레이터를 동시에 켜지 않고 iPad→iPhone 순서로 사용했으며 끝나면 각각 내렸다. 시스템 서비스·다른 작업자·daemon은 건드리지 않았다.
- Flutter 시험에 `--concurrency=2`를 지정했다. host는 실제2로 실행한다. Flutter3.47.5는 integration test에서 이 옵션을 지원하지 않아 무시한다는 안내를 출력했다. 한 기기/한 실행만 유지했고 XCTest도 `-parallel-testing-enabled NO`다.
- `3012f18b`: 실제 Darwin listener/native admission barrier를 사용하는 Mac host 회귀2개와 Demo 캡처 concurrency 인자. `a147cd38`: root-zone drain callback에서는 경로를 기록하고 같은 경로 단언을 test zone에서 수행하도록 회귀를 정정했다. **0ce7e73a 뒤 제품 Dart/native/Android/iOS 코드는 변경하지 않았다.** 추가 변경 파일은 테스트2개·캡처 도구1개뿐이다. 등록 실패만 latch하는 P3-A 제품 수정은 기존 `7d22da12`다.

### 최종 실행 증거

모든 경로는 `.agent-runs/ios-s1/` 기준. 최종 시험에는 새 skip/단언 축소/약한 sync/무결성 우회가 없다.

| 검증 | 최종 결과 | 로그/증거 |
|---|---|---|
| 시작/최종 `flutter analyze --no-pub` | **No issues found**, 종료0 | `analyze-r7-ios-final.log`, `analyze-r7-ios-last.log` |
| Mac host 저장소, interruption 제외63파일 + 추가 drain1파일 | **440 PASS / 실패0 / skip0**, 64파일 전체를 마지막에 재실행하여 종료0 | `host-r7-ios-final.jsonl` |
| iOS simulator main 앱 빌드 | **PASS**, debug/서명 없음, VERSION과 같은2.7.2+215 | `build-r7-ios.log` |
| 제품 generated88 + core12 | **100 PASS / 실패0 / skip0**, 종료0 | `generate-r7-ios.log`, `product-r7-ios.log` |
| FULL VFS·후검사 실패 close·drain 등록 충돌·handler 오류 뒤 실제 DB 복구 | **3 PASS / 실패0 / skip0**, 종료0 | `vfs-r7-ios-final.log` |
| 실제 두 engine XCTest | **2 PASS / 실패0**, 종료0 | `engine-r7-ios.log` |
| close 직전/직후 외부 실제 SIGKILL | **2 PASS**, 두 경우 exact old 파일+dataset, all_columns/integrity/idempotent/source_preserved | `kills-r7-ios.log`, `simulator-kills/results.json` |
| iPad 실제 main→Demo→대시보드/host framebuffer | **1 PASS**, 합성100건/integrity=ok, 이미지 직접 확인 | `demo-ipad-r7-ios.log`, `demo/ipad-proof.json`, `demo/ipad-dashboard.png` |
| iPhone 실제 main→Demo→대시보드/host framebuffer | **1 PASS**, 합성100건/integrity=ok, 이미지 직접 확인 | `demo-iphone-r7-ios.log`, `demo/iphone-proof.json`, `demo/iphone-dashboard.png` |
| 순차 실행·load·gh 감시 | 단계 겹침0, 모든 단계 시작 load1<8, **gh 카나리아156 PASS**, 재개 후 정지 조건0 | `r7-ios-guard.jsonl`, `r7-ios-run-summary.json` |

XCTest 이름은 `testRealTwoEngineDetachReclaimsTxnCursorAndRawOnlyAfterClose`와 `testRealTwoEngineBorrowedExchangeAdoptAfterCloseReceipt`다. 실제 원본 FD가 닫힌 뒤의 receipt/인계를 검사하며 모델 종료 메시지를 성공 증거로 쓰지 않았다.

### P3-A와 close 경계의 소유권/FD 확인

- host는 첫 handler 예외를 보고하면서 열린 FD를 그대로 유지하고 같은 owner의 native admission으로 내용을 저장한다. 다음 drain에서 FD를 닫고 닫힌 FD 접근 거절·저장 내용 읽기를 확인한다. teardown의 native detach 성공은 남은 admission ticket이 없음을 확인한다. 별도 회귀는 이름 등록 충돌이 계속 보고/거절되고 기존 포트를 보존하는지 검사한다.
- 제품 VFS 회귀는 첫 handler 예외 후 **같은 engine/연결에 INSERT 성공**, 두 번째 drain의 실제 close, exchange 획득, 재open 뒤4행 및 integrity=ok, 두 요청 경로 일치를 확인했다. 실패 drain에서 소유권을 임의 반환하거나 FD가 닫혔다고 가장하지 않는다.
- 외부 harness는 열린 target을 drain으로 닫기 직전/await close 직후에 정지한다. 독립 inode/FD 관측에서 **target FD1→0**, 전체 live FD4→3, 보호 class 오류0을 요구하고 통과했다. 이 두 경계는 Dart callback gate라 `native_gate=false`가 정상이며, 이전 native rename/fsync gate 시험을 재실행했다고 주장하지 않는다. 각 프로세스의 실제 SIGKILL과 재시작 후 exact old bytes·dataset·모든 값·integrity·반복 복구를 확인했다.
- 이전 결과는 `kill-evidence-before-r7-ios/`, 이전 Demo 캡처는 `demo-before-r7-ios/`에 보존했다. 기존14경계를 재실행하거나 옛 결과를 이번 결과로 합산하지 않았다.

### 중간 실패와 정정 (숨기지 않음)

1. 추가 host 회귀의 첫 분석: test harness 의존성 lint와 미정의 예외 matcher. app의 harness로 실행한다는 import 주석/해당 lint 지시를 붙이고 동일 FileSystemException 단언의 matcher를 고쳤다. 제품 의존성은 변경하지 않았다.
2. 첫 host 합동 실행은 기존438 성공/새2 실패였다. mock owner를 signed64 값에서 단순 radix 변환해 `storage_owner_missing`이 난 시험 설정 문제로, 제품과 같은32비트 두 조각 표현으로 정정했다. 다음 targeted 실행은 등록 충돌 성공/handler 본문 뒤 teardown 이중 close1 오류였다. 실제 close 완료 여부를 기록해 정리의 이중 close를 고쳤다. targeted2 PASS 뒤 **64파일 전체440 PASS**로 다시 확인했다.
3. 첫 제품 VFS 실행은 기존2 성공/새 handler 회귀1 실패였다. root-zone callback 안의 `expect`가 OutsideTestException을 내므로, callback은 경로를 기록하고 같은 `[expected, expected]` 단언을 test zone으로 옮겼다. 재실행3 PASS다. 제품 drain/SQLite 코드를 성공에 맞춰 바꾸지 않았다. 동일 미해결 오류를3회 고친 경우는 없다.

### P3-B 및 dev 새 경로 판정

앞 r7의 호출처 판정과 경로 표는 유지한다. 동일 engine 두 번째 isolate에서 제품 `listen`을 호출하는 경로는 찾지 못했다. 제품 진입 isolate의 open/exchange가 listener를 한 번 등록하며, helper/raw/파일 스캔/계산 worker는 재등록하지 않고 Android background worker는 별도 FlutterEngine이다.

후속 iOS 목록은 다음과 같다.

- 새 upload session cache의 소비 경로는 기존 AndroidAttestationProvider의 `attestation` key/sign/token/nextSequence/deviceInfo에 연결된다. iOS 기기 증명은 S2~S5 범위다.
- SecureAttestationPending의 새 세션/대기/거절 키는 공용 FlutterSecureStorage이며 Darwin 플러그인이 빌드에 포함된다. Android 전용 저장소 추가로 판정하지 않는다. 실제 계정 세션의 iOS keychain 동작을 검증한 것은 아니다.
- status30초 공유 캐시 자체에는 native 채널/파일 저장이 없다. Kotlin CommunityBackgroundWorker의 진단15분 하한은 Android WorkManager/새 engine 경로다.
- 진단 WorkLog는 기존 `attestation` workLog 계열, 계정/캠페인 시작은 `campaign_control_v1` 등 미구현 경계가 남는다. **두 Demo 실제 로그에서 startup status의 missing_plugin→native_Unavailable 결과를 관측**했다. 이 미지원 경계가 Demo 진입을 막지 않았고, 새 묵살 우회나 임의 성공 응답을 넣지 않았다. iOS 기기 증명·작업 예약·진단 전체 구현 완료를 뜻하지 않는다.

### 판정과 한계

**r7의 조정된 Mac/iOS 범위는 done.** origin/dev=99f7e87f는 merge 커밋f11168b5를 통해 포함돼 있고 rebase하지 않았다. dev 병합 후 simulator build와 두 폼팩터의 실제 Demo 경로가 유지된다. Android/Linux의 최종 CI 판정은 총괄의 별도 실행에 맡긴다. 이 자체 검증을 새로운 Sonnet 정식 검수로 세지 않는다.

실기기 APFS/전원 손실/첫 잠금 해제/보호 class 강제/최소 지원 OS runtime 및 운영 keychain·인증·백그라운드 통합은 기존 미검증 범위다. 무결성 보장 축소·약한 FULLFSYNC fallback·시험 skip 추가 없음. push·실기기·서명·배포·재부팅 없음. `.team`은 지정 status만 갱신하며 ledger/decisions/HANDOFF는 수정하지 않았다.
