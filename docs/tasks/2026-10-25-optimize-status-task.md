# DB 최적화 완료 표시가 계속 다시 뜨는 문제 작업서 (2026-10-25)

담당: Astra(Codex gpt-6-astra). 검수: Claude(Opus).
작업 폴더: `~/projects/safetyreport-wt/optimize-status`(branch `fix/optimize-status`, 기준 `7c6c4747` = 2.6.0+186).
Flutter 는 반드시 `~/development/flutter-3.47.5/bin/flutter`. 먼저 `AGENTS.md`, `PROJECT_RULES.md` 를 읽는다.
같은 시각에 다른 브랜치(`fix/detail-scroll`: `local_paged_report_list.dart`·`report_detail_sheet.dart`·`main.dart` 복귀 처리,
`feat/file-manager`: 파일 화면·`db_optimize.dart` 의 원본 파일 경로 몇 줄)가 진행 중이다. 이 작업은 표시·실행 조건만 고치고 위 파일의 다른 부분은 건드리지 않는다.
`db_optimize.dart` 를 고쳐야 하면 최소한으로(나중에 병합한다).

## 증상 (사용자 제보, 2.6.0, 데이터 없는 새 설치)
앱을 처음 켰는데 하단 상태 표시줄에 "DB 최적화 중입니다… 완료 · 재파싱 변경 0건"이 계속 남는다(눌러 펼치면
"DB 최적화 시작(대상 0건, 파서 mobile-parser-13)" / "완료(재파싱 변경 0건, 공유 재전송 0건)" 로그).
이 표시는 앱이 켜진 뒤 DB 에 바뀐 점이 있을 때 그 백그라운드 작업을 보여 주려는 것이다. 데이터도 없는 첫 실행에 보일 이유가 없다.

## 검수자가 확인한 원인 (직접 다시 확인하고 근거를 보고서에 쓴다)
1. 새 설치에는 최적화 메타가 없어 `DbOptimize.needsRun()`(`lib/services/db_optimize.dart:435`)이 true → 대상 0건으로 한 바퀴 돌고
   `DbOptimizeState.update(state: 'completed', message: '재파싱 변경 0건')` 를 남긴다(1590–1604행 부근).
2. `MaintenanceStatusBar`(`lib/widgets/maintenance_status_bar.dart`)는 완료 문구를 6초 보인 뒤 `_doneText` 를 지우지만,
   `DbOptimizeState` 는 계속 'completed' 이고 표시줄은 30초마다 `MaintenanceService.localJobs()` 를 다시 읽는다.
   `_apply` 가 `jobs.any(completed)` 이고 `text != _doneText(null)` 이라 같은 완료를 다시 띄운다 → 30초마다 반복, 앱 복귀 때마다 반복.

## 고칠 것
1. 대상이 0건인 최적화(새 설치·빈 DB·바뀔 것이 없는 경우)는 메타만 완료로 기록하고 상태 표시줄에 아무것도 보이지 않는다(로그 시트에도 남기지 않음).
   실제로 처리할 대상이 있었던 회차만 진행·완료를 보인다. 서버와 같은 메타 모양·round 규칙은 그대로(교환 무결성 — PROJECT_RULES 의 DB 교환 규칙).
2. 같은 완료(같은 `finished_at`)는 한 번만 잠깐 보이고 다시 뜨지 않는다. 다음 회차가 새로 끝났을 때만 다시 보인다.
   사진 촬영 시각 작업(`photo_capture_time`) 완료도 같은 규칙. 오류·보류(partial) 표시를 다음 상태 변화까지 유지하는 기존 규칙은 그대로.
3. 서버(Client) 표시 경로(`jobsFromServer`)도 같은 표시줄을 쓴다 — 같은 완료 반복이 생기면 같이 막는다(동작 바꾸는 범위는 보고).
4. 시험: (a) 메타 없음 + 대상 0건 → 표시 없음, 메타 done; (b) 대상 있는 완료 → 한 번 표시 후 6초 뒤 사라지고 30초 주기·앱 복귀 뒤에도 다시 안 뜸;
   (c) 새 회차 완료 → 다시 보임; (d) 오류·partial 유지 기존 시험 그대로 통과.

## 공통
- `docs/releases/unreleased.md` 고친 점에 한 줄(예: "처음 설치한 앱에서 'DB 최적화 완료' 표시가 계속 다시 나타나던 문제"). 다른 브랜치도 이 파일을 고치니 기존 형식대로 고친 점 절에만.
- `CHANGELOG.md` 기록. 필요하면 `docs/architecture/` 정정.
- `flutter analyze` 0건, 전체 `flutter test` 통과(기준 2,949 통과 / 50 건너뜀 — 다시 재지 않는다).

## 금지
commit·push·태그, 메인 레포 쓰기, worktree 밖 쓰기(Flutter·pub 캐시 제외), 의존성·Manifest·Gradle·VERSION 변경, adb·에뮬레이터·실기기, 운영 API,
골든 갱신으로 실패 숨기기, 시험 삭제, 레포 전체 `dart format`.

## 보고
`docs/implementation/optimize-status/ASTRA-REPORT.md`: 원인 근거(파일:줄), 바꾼 점, 시험, 실행 증거, 검수자 확인 필요.
