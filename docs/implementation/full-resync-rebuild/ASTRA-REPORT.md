# Astra 구현 보고 — 전체 재동기화와 다시 불러오기

작업서: `docs/tasks/2026-10-25-full-resync-rebuild-task.md`  
작업 위치: `~/projects/safetyreport-wt/full-resync`  
기준: `7c6c4747` / `fix/full-resync-rebuild`

## 상태

구현 및 로컬 자동 검증 완료. 변경 후 analyze **0건**, 전체 test **2,985 통과 / 50 건너뜀 / 실패 0**, 종료 코드 0.
기준 시험(analyze 0건, 2,949 통과 / 50 건너뜀)은 검수자 제공값을 사용했으며 재측정하지 않았다.
실기기·운영 API 검증은 작업서 금지에 따라 **NOT_RUN**이다.

## 원인 근거

아래 줄 번호는 수정 후 파일 기준이다. 기존 회전 두 지점은 수정 전 `sync_engine.dart:575`, `:666`이었다.

| 근거 | 확인한 동작 |
|---|---|
| `lib/services/sync_engine.dart:570`, `:662` | 빈 목록과 일반 목록 모두 `fullSync && !isRebuild && !preserveDataset && offline_capture 없음`에서 `full_resync` 회전한다. |
| `lib/community/community_store.dart:279` | 새 UUID를 만들고, 이전 ID·회전 사유·시각을 `dataset_history`에 추가한 뒤 현재 ID를 바꾼다. 이력의 `dataset_id`는 목적지가 아니라 **이전 ID**다. |
| `lib/community/rebuild/community_rebuild.dart:317`, `:443` | 필요 판정은 버전·현재 ID·공식 계정 namespace의 완료 행을 확인한다. 회전 전 기록만 있으면 새 범위에는 완료 행이 없었다. |
| `lib/community/rebuild/community_rebuild.dart:297` | 안내 확인 meta와 기존 job 유무도 같은 범위로 조회한다. 새 ID에는 안내 확인도 없었다. |
| `lib/main.dart:1114`, `:1131` | `_prepare()`가 `required()`를 확인하고, 필요할 때 `_decideOnce()`가 안내 확인 여부에 따라 화면을 연다. 이 코드는 변경하지 않았다. |

전체 재동기화는 공유 사본을 새로 시작하는 동작이다. 과거 분류 갱신 완료 사실을 무효화할 이유는 없지만,
반대로 일반 전체 동기화가 미완료 rebuild의 manifest·checkpoint·영구 누락 승인·commit 검증을 대신했다는 근거도 없다.
따라서 **이미 완료된 같은 범위만 승계**한다.

## 구현

- `SyncEngine`의 두 회전 지점이 `CommunityRebuild.rotateForFullResync`를 사용한다.
  공식 계정 namespace는 기존 headless rebuild와 같은 `AppPrefsKeys.standaloneUsername` → `datasetKeyForOfficialId`로 구한다.
- `CommunityStore.rotateDataset`에 트랜잭션 안에서 호출하는 선택적 `onRotate`를 추가했다.
  기존 호출자는 그대로 동작한다. `full_resync` 호출만 이를 사용해 이전 ID의 같은 버전·계정 `terminalOk`를 확인하고
  새 범위에 `full_resync_carry` 기준선을 기록한다. 실패하면 ID·이력·기준선이 함께 롤백된다.
- 완료 근거는 `completed`, `completed_with_gaps` 및 이 상태로 저장된 기존 새 설치·PC 가져오기·승계 기준선이다.
  실제 전체 동기화가 끝나기 **전** 기록하므로 중간 중지에도 이미 끝낸 분류 갱신을 잃지 않는다.
- `required()`에 구버전 복구를 추가했다. 현재 ID와 마지막 이력을 한 트랜잭션에서 확인하고,
  마지막 사유가 `full_resync`인 경우 바로 전 ID의 같은 버전·계정 완료 기록만 사용한다.
  반복 판정·동시 판정에서도 새 기준선은 한 번만 기록한다.
- 현재 범위에 미완료 작업이 이미 있으면 그 checkpoint를 가리지 않고 기존 재개 동작을 유지한다.
  더 먼 과거의 완료를 찾거나 다른 사유 회전을 건너뛰지 않는다. 완료 기준선이 없는 구버전 연속 회전도 임의로 완료 처리하지 않는다.
- 안내 문구·게이트 UI·기존 rebuild 수집 및 업로드 규칙은 변경하지 않았다.
  `docs/releases/unreleased.md`는 원래 안내 주석만 있었으므로 `고친 점` 절과 요청한 한 줄만 추가했다.
  변경 이력과 구조 설명을 `CHANGELOG.md`, `docs/architecture/data-contracts.md`, `community-upload.md`에 반영했다.

## 저장 형식과 호환성

DB 스키마/마이그레이션이나 `dataset_history` 형식을 바꾸지 않았다. 기존 `rebuild_jobs`에 다음 값을 쓴다.

```text
state = completed
phase = done
confirmed_at = full_resync_carry
list_complete = 1
counts_json = {"baseline":"full_resync_carry"}
run_id = baseline-<UUID>
```

기존 새 설치·PC 가져오기 기준선과 같은 행 구조다. `list_complete`는 기준선 표기 관례이며, 중단된 전체 동기화를
성공했다고 기록하는 수집 run이 아니다. 기존 코드도 `state=completed`를 해석한다. run ID는 밀리초 시각 대신 UUID를 써
다른 범위의 기준선이 같은 밀리초에 생성될 때 `INSERT IGNORE`로 유실될 가능성을 제거했다.
개인 DB·PC 교환 표/컬럼/값·중앙 manifest·공유 payload·journal·outbox는 변경하지 않았다. PC 레포 수정은 필요하지 않다.

## 시험 및 실행 증거

SDK 실행 경로: `~/development/flutter-3.47.5/bin/flutter`만 사용했다.
임시 파일도 worktree 안에 두기 위해 모든 Flutter 검증에 다음 환경을 사용했다.

```sh
TMPDIR="$PWD/.dart_tool/full-resync-validation/tmp"
```

| 실행 | 결과 | 로그 |
|---|---|---|
| `flutter test --no-pub test/community/rebuild_full_resync_test.dart test/services/sync_inventory_safety_test.dart` | PASS: 54개, 종료 코드 0 | `.dart_tool/full-resync-validation/targeted.log` |
| 첫 `flutter analyze --no-pub` | 새 시험 코드의 중괄호 스타일 info 1건. 수정 완료 | `.dart_tool/full-resync-validation/analyze.log` |
| 수정 후 `flutter analyze --no-pub` | PASS: No issues found, 종료 코드 0 | `.dart_tool/full-resync-validation/analyze-final.log` |
| `flutter test --no-pub --reporter expanded` | PASS: 2,985 통과 / 50 건너뜀 / 실패 0, 종료 코드 0 | `.dart_tool/full-resync-validation/full-test.log` |
| `git diff --check` | PASS | 출력 없음 |

최종 로그 발췌:

```text
No issues found! (ran in 23.4s)
00:06 +54: All tests passed!
04:37 +2985 ~50: All tests passed!
```

제공된 기준보다 통과 수는 36개 증가했고 건너뜀 수는 동일하다. 전체 실행에서 시간 민감 시험을 포함해 실패가 없어 단독 재실행은 하지 않았다.
기존 rebuild·gate 시험은 전체 실행에 포함됐다. 금지 파일 변경 검사와 안내 문구의 HEAD 대비 동일성 검사도 PASS다.

새 시험은 총 36개다.

- `test/community/rebuild_full_resync_test.dart`: 31개. 완료/누락 승인 완료/새 설치/PC 가져오기/기존 승계의 즉시 회전과
  2.6.0 복구, 저장소 재열기, 반복/동시 판정, 미완료 상태, 다른 계정·버전·빈 계정, 다른 사유, 바로 전 ID만 사용,
  연속 새 회전, 현재 미완료 작업 보존, 기준선 기록 실패 시 트랜잭션 롤백.
- `test/services/sync_inventory_safety_test.dart`: 5개 추가. 실제 `SyncEngine.start`에 가짜 목록·상세 API를 주입하여
  빈 목록 완료, 일반 완료, 상세 중간 중지, 이전 미완료, `preserveDataset`을 검사한다.
  상세 응답 전에 기준선이 저장됐는지 검사하고, 동기화 뒤 저장소를 다시 열어 `required()`와 기준선을 확인한다.
  기존 offline capture·rebuild run·개인 자료 보존 시험도 관련 54개에 포함된다.

첫 시험 준비 시 native toolchain이 Visual Studio 탐색 경고를 출력했지만 실제 대상은 Linux이고 SQLite를 clang으로
컴파일한 뒤 테스트 54개가 정상 통과했다. 의존성이나 빌드 설정을 우회·변경하지 않았다.

## 검수자 확인 필요

실기기 작업은 **NOT_RUN**이며 검수자가 허용된 시험용 기기에서 다음 순서로 확인한다.

1. 같은 기준 버전으로 다시 불러오기를 완료한 계정에서 수정 빌드를 실행한다. 설정 → 전체 재동기화 → 끝까지 완료 → 앱 완전 종료 → 재실행.
   안내 화면이 나오지 않고 현재 데이터셋의 `full_resync_carry` 기준선이 존재하는지 확인한다.
2. 같은 계정에서 전체 재동기화를 시작하고 상세 수집 중 중지 → 종료 → 재실행한다. 중지는 중지로 표시되면서 다시 불러오기 안내는 없어야 한다.
3. 2.6.0에서 완료 기록은 이전 ID에만 있고 마지막 이력이 `full_resync`인 상태를 준비한다. 안내를 확인해 새 rebuild를 시작하지 않은 채
   수정 빌드로 업데이트 → 실행한다. 추가 전체 수집 없이 진입하고 새 기준선이 한 번 기록되는지, 한 번 더 재실행해도 반복 안내가 없는지 확인한다.
4. 이전 범위가 미완료인 합성/시험 상태, 다른 계정, 다른 기준 버전, DB 교체·계정 변경 등 다른 회전 사유에서는 기존 필요 판정을 유지하는지 확인한다.
   원래 필요한 안내 문구도 그대로인지 본다. 개인 실자료를 편집하거나 별점/신고 변경 API로 상태를 만들지 않는다.
5. 구버전 안내를 이미 확인하여 **현재 데이터셋에 미완료 rebuild가 생긴 경우**는 완료로 덮지 않고 기존 재개가 유지되는 정책을 확인한다.
   이 경우나 여러 구버전 회전으로 바로 전 완료 근거가 없는 경우까지 자동으로 해제할지는 별도 판단이 필요하다.
6. 다른 2.6.1 브랜치와 합친 뒤 `sync_engine.dart`의 두 호출 지점과 미출시 노트 충돌을 확인하고 통합 analyze/test를 수행한다.

## 범위 준수 / BLOCKED

구현 또는 로컬 자동 시험을 막는 **BLOCKED 항목 없음**. 실기기·운영 API 검증은 금지에 따른 NOT_RUN이며 완료로 주장하지 않는다.
커밋·push·태그·배포·의존성·Manifest·Gradle·VERSION·타 브랜치 지정 파일·main.dart·Provider는 변경하지 않았다.
원래 있던 미추적 작업서 파일은 수정하지 않았다. 변경한 Dart 파일 5개만 format했으며 레포 전체 format은 하지 않았다.
