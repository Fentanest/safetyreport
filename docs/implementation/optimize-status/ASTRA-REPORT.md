# DB 최적화 완료 표시 구현 보고서

작업서: `docs/tasks/2026-10-25-optimize-status-task.md`  
작업 위치: `fix/optimize-status`, 기준 `7c6c4747`  
상태: **구현 완료 / 전체 시험 통과 조건 BLOCKED**

## 원인 근거

기준 코드(`git show HEAD:<파일>`)와 현재 코드를 직접 대조했다.

- `lib/services/db_optimize.dart:435`: 메타가 없으면 `needsRun()`이 true다. 이는 빈 DB에도 완료 메타를 남겨야 하므로 유지했다.
- 기준 코드의 같은 파일 2041–2058행: `_maybeStartAsync()`가 DB 전체 건수를 조회하고, 0건이어도 `running/starting`과 시작 로그를 먼저 남겼다. 1253행에서는 `processAll()`도 실제 처리 목록이 빈 경우를 구분하지 않고 running을 기록했다.
- 기준 코드의 같은 파일 1569–1606행: 공통 완료 경로에서 메타 기록 뒤 대상 유무와 관계없이 완료 로그와 `completed`를 남겼다. 현재 `lib/services/db_optimize.dart:1255`, `:1601`에서 실제 처리 목록으로 표시를 제한한다.
- 기준 `lib/widgets/maintenance_status_bar.dart:112`, `:156`, `:231`: 비활성 작업을 30초마다 다시 확인하고, completed가 있으면 완료 문구를 만들었다. 6초 타이머는 `_doneText`만 비우므로 같은 completed가 다음 확인에서 새 표시처럼 취급됐다. 완료 식별자인 `finishedAt`은 이미 모델에 있었지만 비교에 쓰지 않았다.
- `lib/services/maintenance_service.dart:213`: 사진 작업의 completed 생성에는 완료 시각이 없었다. 현재 220행에 완료 시각을 추가했다.

## 구현 범위

- **빈 회차**: 커서 뒤 꼬리·보류·재시도를 합친 `sweep`이 비었으면 시작·완료 표시와 로그를 만들지 않는다. 빈 DB 및 신고는 있지만 마지막 커서까지 이미 처리한 경우 모두 해당한다. 실제 대상이 있으면 변경 0건이어도 표시한다.
- **메타/실행 보존**: 빈 회차도 기존 공통 완료 경로를 그대로 사용한다. `target/cursor/done/total/stats/attempts/holds/round` 모양, 완료 시 `round + 1`, 오류 메타 정리, 처리 중 표식 정리, 완료 훅과 영속 보류 요청 배출을 유지한다. 원본 파일 경로·DB 스키마·변환 계약은 변경하지 않았다.
- **시작 표시 위치**: 외부 시작 함수의 무조건적인 starting/로그를 실제 처리 목록 판정 뒤로 옮겼다. 재시도 회차도 대상이 있을 때 시작 로그를 남긴다. 실행 자체를 생략하거나 메타 완료를 위조하지 않는다.
- **완료 소비**: `lib/widgets/maintenance_status_bar.dart:36`에서 `(작업 key, finished_at)`을 기억한다. 현재 6초 동안 표시하는 완료와 이미 소비한 완료를 구분한다. 주기 확인·앱 복귀·늦은 로그가 같은 완료를 다시 띄우거나 타이머를 연장하지 않는다. 문구·건수가 같아도 새로운 완료 시각이면 다시 표시한다.
- **사진/Client**: 사진 작업과 최적화 작업은 소수 초를 포함한 UTC ISO8601 완료 시각을 생성한다. Client의 `jobsFromServer` 계약과 서버 코드는 그대로이며, 동일 표시줄에서 두 작업 모두 같은 소비 규칙을 적용한다. 완료 시각 없는 구서버는 새 running/paused를 관측했을 때만 다음 완료를 허용한다.
- **오류/보류**: 기존 지속 표시와 로그 시트를 유지한다. 다른 작업의 완료와 함께 있으면 6초 뒤 완료만 제거한다. 보류 중단으로 숨긴 완료도 나중에 같은 응답이 와서 되살아나지 않는다.
- 변경 기록은 `CHANGELOG.md`, 사용자용 문구는 `docs/releases/unreleased.md`의 고친 점, 표시 계약은 `docs/architecture/data-contracts.md`의 코드 대조 정정에 반영했다.

## 시험 및 실행 증거

검수자가 제공한 기준 **analyze 0건 / test 2,949 통과·50 건너뜀**을 그대로 사용했다. 변경 전 기준 시험은 실행하지 않았다.

- 관련 시험 7개 파일: **83 통과, 종료 코드 0**. `.agent-runs/optimize-status/targeted-test.log`.
- 변경 후 첫 analyze: **문제 0건, 종료 코드 0**. `.agent-runs/optimize-status/analyze.log`.
- 표시줄 최종 시험: **10 통과, 종료 코드 0**. `.agent-runs/optimize-status/completion-final-test.log`.
- 두 번째 analyze: **문제 0건, 종료 코드 0**. `.agent-runs/optimize-status/analyze-final.log`.
- 모든 시험 종료·임시 파일 정리 뒤 최종 analyze: **문제 0건, 종료 코드 0**, 18.0초. `.agent-runs/optimize-status/analyze-verified.log`.
- 중간 전체 실행: **2,958 통과 / 50 건너뜀 / 4 실패, 종료 코드 1**. `.agent-runs/optimize-status/full-test.log`을 보존했다. 실행을 시작한 뒤 보류 중단 경계의 소비 기록 정리와 시험을 추가해, 이 실행에서는 그 경계 시험이 실패했다. 최종 소스의 표시줄 시험 10개는 별도 실행에서 통과했다.
- 나머지 중간 실패는 기존 쿨다운 복구 단언, 대량 이벤트 집계의 30초 시간 초과, 20,000건 backfill의 3분 시간 초과였다. 쿨다운 복구는 코드·시험 변경 없이 단독 실행 **1 통과**(`.agent-runs/optimize-status/cooldown-recheck.log`). 시간 초과는 자원 경합 가능성이 있어 정적 분석과 겹치지 않고 동시 실행 수 2로 전체 시험을 다시 실행했다. 이들 기존 시험·시간 제한은 변경하지 않았다.
- 최종 전체 시험(`--concurrency=2`): **2,961 통과 / 50 건너뜀 / 1 실패, 종료 코드 1**, 10분 27초. `.agent-runs/optimize-status/full-test-final.log`. 이번 변경의 회귀 시험 13개 및 기존 최적화/표시 시험은 통과했다. 첫 전체 실행에서 실패한 쿨다운·대량 집계·20,000건 backfill도 이 실행에서는 통과했다.
- 남은 실패 파일을 수정 없이 단독 재실행: **5 통과, 종료 코드 0**. `.agent-runs/optimize-status/rebuild-scope-recheck.log`. 단독 통과로 전체 실패 기록을 덮지 않는다.
- 최종 실행 전후 소스 체크섬은 `.agent-runs/optimize-status/final-source.sha256`과 모두 일치한다. `git diff --check`도 통과했다. 시험 임시 DB/생성 Dart 파일은 종료 뒤 지웠고 로그와 체크섬은 보존했다.

추가 회귀 시험:

- `test/services/db_optimize_test.dart:185`: 메타 없는 빈 DB의 모든 상태 알림이 null인지, 정확한 완료 메타·round 1·재기동 noop·보류 요청 배출을 확인한다.
- 같은 파일 230행: PC 형식 메타의 커서가 마지막 신고라 대상이 없으면 표시 없이 완료하고 round 3→4, 커서·누적 통계를 보존한다.
- 같은 파일 261행: 실제 처리 대상이 있던 변경 0건 회차는 running→completed와 시작 로그·완료 시각을 남긴다.
- `test/widgets/maintenance_status_bar_completion_test.dart`: 로컬/서버 × 최적화/사진, 6초 숨김·30초 반복 확인·백그라운드 복귀·새 완료 시각, 같은 문구의 새 회차, 늦은 로그, 작업별 식별, 오류/partial과 완료 혼재, 보류 중단 후 재수신, 완료 시각 없는 구서버를 실제 Flutter 위젯으로 확인한다.
- 기존 오류 지속 표시, partial 표시·로그, 서버형 메타 round/재개 시험을 삭제하거나 완화하지 않았다. 사진 서비스 기존 시험에 완료 시각의 파싱 가능 단언을 추가했다.

실행 명령은 모두 이 worktree에서 사용했다. 임시 시험 파일도 worktree 안에 두도록 `TMPDIR="$PWD/.agent-runs/optimize-status/tmp"`를 지정했다.

```sh
~/development/flutter-3.47.5/bin/flutter analyze --no-pub
~/development/flutter-3.47.5/bin/flutter test --no-pub --concurrency=2 --reporter expanded
git diff --check
```

SQLite 네이티브 훅의 최초 컴파일 중 Visual Studio 탐색 경고가 있었지만 Linux clang으로 컴파일을 마쳤고 관련 시험은 통과했다. 의존성/빌드 설정 변경으로 우회하지 않았다.

## BLOCKED — 전체 시험 통과 조건

`test/community/rebuild_scope_generation_test.dart:157`의 “paused 상태로 멈춘 run 자동 재개”가 최종 전체 실행에서 `Expected: completed / Actual: running`으로 실패했다. 같은 파일 154–156행은 최대 20회 × 5ms 동안 완료를 기다린다. 해당 파일은 이 작업에서 수정하지 않았고 단독 재실행은 5개 모두 통과했다.

전체 실행에서만 실패한 정확한 원인은 미확정이다. 100ms 대기와 실행 부하의 관계는 가능성이며 확정 원인으로 보고하지 않는다. 관련 없는 재빌드 코드·시험·시간 제한을 수정하거나 이 실패를 제외하지 않았다. **작업서의 “전체 flutter test 통과”를 달성했다고 보고할 수 없어 검증 완료가 BLOCKED다.** 검수자가 실패 재현과 시험의 완료 대기 방식을 검토해야 한다.

## 검수자 확인 필요

1. 위 BLOCKED 항목의 전체 실행 실패를 확인하고, 안정적인 완료 대기 검증 및 전체 통과 여부를 판단할 것.
2. `db_optimize.dart`의 표시 관련 변경과 다른 브랜치의 원본 파일 경로 변경을 병합할 때 양쪽을 보존할 것. 이번 변경은 원본 경로를 건드리지 않았다.
3. 시작 표시를 실제 처리 목록 판정 뒤로 옮긴 점, 빈 회차의 기존 메타·round 및 보류 배출 보존을 확인할 것.
4. Client의 완료 시각 없는 구응답은 새 진행 상태를 놓치면 새 회차를 구분할 수 없다. 같은 완료의 반복 방지를 우선하며 이 제한을 문서화했다.
5. 완료 소비 기록은 표시줄 State 수명 안에서 유지한다. 일반 앱 복귀·재빌드는 해당하며, 위젯을 완전히 제거 후 새로 생성하는 경우의 전역/영속 소비 저장은 추가하지 않았다. 새 프로세스의 로컬 completed 상태는 복원하지 않는다.
6. 기기·운영 API 시험은 작업서 금지에 따라 **NOT_RUN**. 검수자가 허용된 별도 절차로 새 설치와 실제 앱 복귀 표시를 확인할 수 있다.

커밋·push·태그·릴리스·기기 조작·운영 API 호출 없음. 의존성·Manifest·Gradle·VERSION·main.dart·타 브랜치 담당 화면 파일 변경 없음. 작업 시작 시 이미 있던 미추적 작업서는 수정하지 않았다.
