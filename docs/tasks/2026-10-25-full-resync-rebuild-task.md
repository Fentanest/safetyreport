# 전체 재동기화 뒤 "신고 내역 다시 불러오기"가 또 뜨는 문제 작업서 (2026-10-25)

담당: Astra(Codex gpt-6-astra). 검수: Claude(Opus).
작업 폴더: `~/projects/safetyreport-wt/full-resync`(branch `fix/full-resync-rebuild`, 기준 `7c6c4747` = 2.6.0+186).
Flutter 는 반드시 `~/development/flutter-3.47.5/bin/flutter`. 먼저 `AGENTS.md`, `PROJECT_RULES.md`, `docs/architecture/` 의 rebuild 관련 문서를 읽는다.
이 작업 뒤 검수자가 `feat/file-manager`·`fix/detail-scroll`·`fix/optimize-status` 와 합쳐 2.6.1 로 낸다. 다른 브랜치가 고친 파일
(`local_paged_report_list.dart`, `report_detail_sheet.dart`, `maintenance_status_bar.dart`, `maintenance_service.dart`, `db_optimize.dart`, 파일 화면)은 건드리지 않는다.

## 증상 (사용자 제보 + 검수자 시험용 실기기 재현, 2026-10-25)
설정의 "전체 재동기화"를 한 번 하면(끝까지 하든 중간에 멈추든) 다음 앱 시작 때 `StandaloneRebuildGate` 가
"신고 내역 다시 불러오기 — 이번 업데이트로 신고 분류가 … 바뀌었습니다 … 확인 – 초기화 동기화 시작" 화면을 다시 띄운다.
사용자는 "왜 자꾸 다시 불러오기가 뜨냐"고 했다. 이미 다시 불러오기를 끝낸 계정인데 전체를 또 받으라고 하고, 문구도 상황과 맞지 않는다.

## 검수자가 확인한 원인 (다시 확인하고 근거를 보고서에 쓴다)
1. `lib/services/sync_engine.dart:575`·`:666` — 전체 재동기화(`fullSync && !isRebuild && !preserveDataset && offline_capture 없음`)가
   `community.store!.rotateDataset('full_resync')` 로 `local_dataset_id` 를 새 UUID 로 바꾼다(`community_store.dart:273`).
2. `lib/community/rebuild/community_rebuild.dart:314` `_scope()` 는 `required_version`·`local_dataset_id`·`source_account_namespace` 로 범위를 잡고,
   `required()`(353행)·`guideAcknowledged()`(294행)가 그 범위의 `rebuild_jobs`/안내 확인 meta 를 본다. 새 dataset id 에는 기록이 없으므로
   새 설치·PC 가져오기 예외에 해당하지 않으면 `required()==true`, 안내 미확인 → `main.dart` `StandaloneRebuildGate`(1114·1130행)가 화면을 띄운다.

## 고칠 것
1. 전체 재동기화로 dataset 을 바꿀 때, **바꾸기 전 dataset 이 같은 `required_version` 의 다시 불러오기를 이미 끝냈으면(terminalOk 또는 기준선 기록)**
   새 dataset 범위에도 완료 기준선을 남긴다(기존 `_recordFreshBaseline`/`communityRebuildPcImportBaseline` 와 같은 방식, 새 baseline 이름 예: `full_resync_carry`).
   바꾸기 전 dataset 이 아직 다시 불러오기를 안 끝냈으면 지금처럼 다시 불러오기가 필요하다(전체 재동기화가 다시 불러오기를 대신한다고 가정하지 않는다 — 근거가 있으면 보고서에 쓰고 판단).
2. 이미 이 문제로 막혀 있는 기기(2.6.0 에서 전체 재동기화를 해서 dataset 이 바뀐 상태)도 업데이트만으로 풀려야 한다:
   `required()` 판단 때 현재 dataset 이 `dataset_history` 의 `reason == 'full_resync'` 회전으로 생겼고, 바로 앞 dataset 이 같은 범위(required_version·account namespace)에서
   완료였다면 같은 기준선을 기록하고 false. 계정이 다르거나 앞 dataset 이 미완료면 지금처럼 true.
3. 회전 사유가 전체 재동기화가 아닌 경우(계정 변경·DB 교체·PC 가져오기 등)는 동작을 바꾸지 않는다.
4. 다시 불러오기가 실제로 필요한 경우의 안내 문구는 그대로 둔다.
5. 서버(PC) 쪽 계약·중앙 manifest·업로드 규칙은 바꾸지 않는다. DB 교환 무결성 규칙(PROJECT_RULES)에 걸리는 메타 형식을 바꾸면 이유와 호환성을 보고서에 쓴다.

## 시험
- 다시 불러오기 완료 계정 → 전체 재동기화(완료) → 다음 시작: 화면 안 뜸.
- 같은 계정 → 전체 재동기화 중간 중지 → 다음 시작: 화면 안 뜸.
- 2.6.0 상태 재현(완료 기록은 옛 dataset 에만, 현재 dataset 은 full_resync 회전으로 생김) → 시작: 화면 안 뜸, 기준선 기록됨.
- 다시 불러오기 미완료 계정 → 전체 재동기화 → 여전히 필요(화면 뜸).
- 다른 사유 회전·다른 계정 → 기존 동작 유지. 기존 rebuild·gate 시험 전부 통과.

## 공통
- `docs/releases/unreleased.md` 고친 점에 한 줄(예: "전체 재동기화를 한 뒤 앱을 다시 열면 '신고 내역 다시 불러오기'를 또 하라고 나오던 문제"). 다른 브랜치도 고치니 고친 점 절에만.
- `CHANGELOG.md`, 관련 `docs/architecture/` 정정.
- `flutter analyze` 0건, 전체 `flutter test` 통과(기준 2,949 통과 / 50 건너뜀 — 다시 재지 않는다). 시간에 민감한 시험이 다른 실행과 겹쳐 실패하면 단독 재실행 결과를 함께 적는다.

## 금지
commit·push·태그, 메인 레포 쓰기, worktree 밖 쓰기(Flutter·pub 캐시 제외), 의존성·Manifest·Gradle·VERSION 변경, adb·에뮬레이터·실기기, 운영 API,
골든 갱신으로 실패 숨기기, 시험 삭제, 레포 전체 `dart format`.

## 보고
`docs/implementation/full-resync-rebuild/ASTRA-REPORT.md`: 원인 근거(파일:줄), 바꾼 점, 시험, 실행 증거, 검수자 확인 필요(시험용 실기기에서 볼 순서 포함).
