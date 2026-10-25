# 스크롤 버그 2건 작업서 (2026-10-25)

담당: Astra(Codex gpt-6-astra). 검수: Claude(Opus).
작업 폴더: `~/projects/safetyreport-wt/detail-scroll`(branch `fix/detail-scroll`, 기준 `7c6c4747` = 2.6.0+186).
Flutter 는 반드시 `~/development/flutter-3.47.5/bin/flutter`. 먼저 `AGENTS.md`, `PROJECT_RULES.md` 를 읽는다.
이 작업 뒤 검수자가 `feat/file-manager`(새 파일 화면)와 합쳐 프로덕션으로 낸다 — `lib/screens/file_manager_screen.dart`·`file_browser_screen.dart`·`raw_detail*` 는 건드리지 않는다.

## A. 공개 이슈 19 — 신고내역 스크롤 위치가 맨 위로 돌아감
제보(2.5.2 빌드 184, Android 17, SM-S931N): 신고내역에서 스크롤해 신고를 열고 상세 시트의 "안전신문고 앱에서 보기"를 누른 뒤
앱으로 돌아오면 목록이 맨 위로 올라가 있다. 이슈 원문: https://github.com/Fentanest/safetyreport-mobile/issues/19 (공개 레포, 읽기만).

검수자가 본 후보(확정 아님 — 직접 확인하고 근거를 보고서에 쓴다):
- `lib/main.dart` `didChangeAppLifecycleState(resumed)` → `ReportProvider.checkAutoSyncOnResume()` → `_drainAndRefresh()` → `refreshAll()`.
- `lib/widgets/local_paged_report_list.dart` `didUpdateWidget` 이 조건이 바뀌면 `_invalidate` 후 `_scrollController.jumpTo(0)`.
  복귀 새로고침이 이 경로나 데이터 세대 변경·로딩 표시 교체·키 변경으로 목록을 처음부터 다시 그리는지 본다.
- 상세 시트가 열린 상태에서 다른 앱으로 갔다 오는 경로와, 시트를 닫은 뒤 다시 돌아오는 경로 모두.

고칠 것:
1. 앱 복귀 새로고침(데이터가 바뀌지 않았거나 일부만 바뀐 경우)에서 신고내역 6개 분류 탭·신고관리 목록의 스크롤 위치를 유지한다.
   사용자가 직접 필터·분류·정렬을 바꾼 경우의 "맨 위로" 동작은 그대로 둔다.
2. 복귀 새로고침으로 실제로 새 신고가 들어왔어도, 보던 위치가 튀지 않게 한다(보던 항목이 그대로 보이면 충분 — 판단 근거를 쓴다).
3. 다른 원인으로 같은 증상이 나는 경로(알림 탭 복귀, 탭 전환 후 복귀 등)가 있으면 같이 본다. 범위를 넓히는 수정은 근거와 함께.
4. 위젯 시험: 목록을 스크롤 → (상세 열기) → 앱 생명주기 paused→resumed + refreshAll 호출 → 스크롤 위치 유지. 필터 변경 시 맨 위로는 유지.

## B. 상세 시트 동영상 로딩 중 버벅임
증상(사용자 제보, 2026-10-25): 신고 상세 시트에서 아래로 빠르게 내린 뒤, 동영상이 로딩되는 동안 다시 위로 올리려고 하면 화면이 버벅인다.
관련 코드: `lib/widgets/report_detail_sheet.dart` `_VideoPlayer`(1524행 부근), `_VideoLoadQueue`. 9월 24일에 비슷한 멈춤을 고친 이력이 주석에 있다
(스크롤이 멈췄을 때만 시작, 한 번에 하나, 16:9 고정 칸). 기능 보존표 DETAIL-08: "스크롤 후 복귀 시 재생 유지 정책(1.3.5) 회귀 금지", 자리표시 탭 시 즉시 로딩.

할 일:
1. 원인을 코드로 찾는다. 후보: `initialize()` 완료 뒤 `setState` 로 `VideoPlayer`(텍스처) 위젯이 붙는 순간의 프레임 비용, 스크롤 재개 중의 `_maybeAutoLoad`
   (`isScrollingNotifier` 가 멈춤→시작을 오갈 때 새 플레이어가 줄줄이 요청되는지), 미디어 헤더 조회·컨트롤러 생성이 UI isolate 를 막는지, 시트 전체 rebuild,
   이미지와 동영상 동시 디코딩, keep-alive 로 화면 밖 플레이어가 계속 그려지는지 등.
2. 스크롤 중에는 무거운 일(텍스처 연결·컨트롤러 생성·첫 프레임 표시 전환)을 미루고, 스크롤이 멈춘 뒤 적용하는 식으로 고친다. 진행 중인 로딩을 버리지는 않는다.
   보이는 높이는 그대로(레이아웃 흔들림 없음). 재생 중 스크롤·복귀 정책과 자리표시 탭 즉시 로딩은 유지.
3. 동영상 여러 개(3~5개)인 상세에서도 같은 원칙.
4. 시험: 가짜 컨트롤러 팩토리(`ReportDetailSheet.videoControllerFactory` 등)로 "스크롤 중 initialize 완료 → 스크롤이 멈출 때까지 무거운 전환을 미룸", "멈춘 뒤 적용",
   "자리표시 탭 즉시", "keep-alive 유지"를 단언한다. 실제 프레임 시간은 검수자가 기기에서 잰다 — 보고서에 검수자가 볼 측정 방법(어떤 화면·어떤 조작)을 써 둔다.

## 공통
- `docs/releases/unreleased.md` 고친 점에 사용자 관점 두 줄(예: "안전신문고 앱에서 보기 뒤 돌아오면 신고 목록이 맨 위로 올라가던 문제", "신고 상세에서 동영상을 불러오는 동안 스크롤이 버벅이던 문제").
  다른 브랜치가 같은 파일에 "달라진 점"을 추가했으니 기존 형식 그대로 고친 점 절에만 넣는다.
- `CHANGELOG.md` 기록, 필요하면 `docs/architecture/` 와 `docs/design/feature-matrix.csv`(DETAIL-08·목록 스크롤) 정정.
- `flutter analyze` 0건, 전체 `flutter test` 통과(기준: 2,949 통과 / 50 건너뜀).

## 금지
commit·push·태그, 메인 레포 쓰기, worktree 밖 쓰기(Flutter·pub 캐시 제외), 의존성·Manifest·Gradle·VERSION 변경, adb·에뮬레이터·실기기, 운영 API,
골든 갱신으로 실패 숨기기, 시험 삭제, 레포 전체 `dart format`.

## 보고
`docs/implementation/detail-scroll/ASTRA-REPORT.md`: 원인(파일:줄 근거), 바꾼 점, 시험, 실행 증거(명령·종료 코드), 검수자 확인 필요(기기 조작 순서).
