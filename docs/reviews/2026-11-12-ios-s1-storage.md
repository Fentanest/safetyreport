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
