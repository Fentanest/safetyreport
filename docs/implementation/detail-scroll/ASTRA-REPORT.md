# 신고 목록·상세 동영상 스크롤 구현 보고

- 담당: Astra
- 작업 위치: `safetyreport-wt/detail-scroll`, 브랜치 `fix/detail-scroll`, 기준 `7c6c4747`
- 범위: `docs/tasks/2026-10-25-detail-scroll-task.md`의 A·B
- 기준 시험: 검수자 제공 analyze 0건 / test 2,949 통과·50 skip. 변경 전 기준 시험은 다시 실행하지 않았다.
- 상태: **2차 수정·자동 검증 완료**. 최종 정적 분석 0건, 전체 시험 **2,965 통과 / 50 skip / 0 실패**(제공 기준 대비 16개 추가). 기기 프레임 측정은 **BLOCKED — 작업서에서 기기 실행을 금지하고 검수자에게 배정한 항목**이다.

## 원인과 판단 근거

### A. 신고내역 복귀 위치

공개 [신고내역 스크롤 제보](https://github.com/Fentanest/safetyreport-mobile/issues/19)는 GitHub 읽기 API로 확인했다. 제보는 빌드 184이다.
아래는 현재 기준 빌드 186 코드에서 확인한 경로이며, 제보 기기에서 동일 원인을 실측했다고 주장하지 않는다.

1. `lib/main.dart:1407`의 resumed 처리 → `lib/providers/report_provider.dart:1169`의 `checkAutoSyncOnResume()` → `:1188`의 `_drainAndRefresh()` → `:1976`의 `refreshAll()`이다.
2. `report_provider.dart:2005`부터 DB stamp를 비교하므로 **이미 stamp가 확정됐고 DB가 그대로인 복귀는 revision을 올리지 않는다**. 따라서 모든 복귀마다 `didUpdateWidget.jumpTo(0)`가 실행된다는 가설은 맞지 않는다. 처음 stamp를 읽는 경우나 실제 DB 쓰기·명시적 변경 통지는 revision을 올릴 수 있다.
3. 변경 전 `local_paged_report_list.dart:139`~`:159`는 revision까지 한 문자열로 묶어 비교하고, `_reports=[]`, `_page=0`으로 바꿨다. 빈 로딩 행으로 바뀌면 스크롤 범위가 작아져 Flutter가 offset을 보정한다. 변경 전 `:185`의 명시적 `jumpTo(0)`는 필터·정렬 등의 변경 경로이며 그대로 필요한 동작이다.
4. 목록 state에 keep-alive가 없어 먼 분류 탭으로 갔다 돌아오면 현재 페이지와 컨트롤러가 재생성되는 경로도 있었다. 중복 신고 관리 패널은 공용 페이지 목록을 쓰지 않아 별도로 상태를 유지했다.
5. 하단 화면은 `main.dart:2148`의 `IndexedStack`으로 유지된다. 하단 탭 이탈 시 공용 검색 조건을 비우는 기존 `_clearSharedFilterOnLeave` 정책은 유지했다. **실제로 검색 조건이 해제된 경우는 새 조건이므로 맨 위로 돌아가는 것이 의도된 결과**다.

### B. 상세 동영상

- 변경 전 `report_detail_sheet.dart:1572`의 `_maybeAutoLoad()`만 스크롤을 확인했다. `:1598`의 대기열에서 차례가 오거나 `:1601`의 헤더 await가 끝나는 시점에는 다시 확인하지 않고 컨트롤러를 만들었다.
- 변경 전 `:1611`은 `initialize()` 완료 즉시 `_initialized=true`로 바꾸었다. 그 뒤 build에서 `VideoPlayer`가 붙어 스크롤 중 텍스처 연결·첫 표시 전환이 발생할 수 있었다.
- 헤더 조회는 비동기이고 초기화 완료의 `setState`는 개별 `_VideoPlayerState`에 한정된다. 헤더 조회의 동기 CPU 비용, 시트 전체 rebuild, 이미지 동시 디코딩이 실기기 버벅임의 주원인이라고 단정할 증거는 없다. 이번 수정은 코드로 확인되는 생성·연결 시점의 보호 누락을 고친 것이다.

## 구현

### 목록

- `local_paged_report_list.dart:162`: 자료 revision과 자료 세대·공통 제외 설정을 분리한다. revision 새로고침 동안 기존 행·현재 페이지를 남긴다. 숨은 하단 탭은 기존 TickerMode 조건으로 복귀 시 다시 읽는다.
- `:90`, `:237`, `:574`: 화면에 걸친 첫 신고의 ID와 실제 y 좌표를 기준으로 lazy sliver를 앞뒤로 나눠 배치한다. 가변 카드 높이를 추정하지 않는다. 내용 변경으로 앞 카드 높이가 달라지는 경우도 같은 방식으로 처리한다.
- 새 신고 때문에 기준 신고가 페이지 경계를 넘으면 인접 페이지부터 찾아 해당 페이지를 표시한다. 최대 3페이지 캐시·기존 SQL/Client 조회 계약은 유지하며 전체 Report 목록을 메모리에 쌓지 않는다. 접근성 순번도 원래 목록 순서를 따른다.
- 기준 신고가 없어졌으면 현재 유효 페이지로 대체한다. 이 경우 사라진 신고의 위치는 보장할 수 없다. 1차 구현의 전체 페이지 순회는 아래 **2차 수정**에서 현재 페이지 ±1 탐색으로 제한했다.
- `:200`: 필터·정렬·분류 등의 명시적 변경은 첫 페이지·맨 위로 돌아간다. 자료/계정 변경도 이전 자료를 유지하지 않는다. 명시적 페이지 이동·당겨서 새로고침은 해당 페이지의 위에서 시작한다.
- `:547`: 진행 표시 공간을 4px로 유지해 조회 시작·끝에 viewport 높이가 흔들리지 않게 했다.
- `:64`와 `duplicate_management_screen.dart:29`: 분류/관리 목록 및 중복 관리 패널의 탭 왕복 상태를 유지한다. 중복 관리 그룹 조회 자체는 기존 명시적 로드·수동 갱신 정책을 유지한다.
- Provider·main·DB 계약·집계·필터 의미는 수정하지 않았다.

### 동영상

- `report_detail_sheet.dart:1581`: 스크롤이 120ms 멈춘 뒤 자동 로딩과 대기 작업을 진행한다. 짧은 idle 신호 사이에 자동 요청이 연달아 시작되지 않도록 타이머를 취소·재설정한다.
- `:1630`: 대기열 진입과 비동기 헤더 조회 뒤에 다시 idle을 확인한다. 자리표시 탭/재시도는 즉시 로딩을 요청하는 기존 동작을 유지한다.
- `:1649`, `:1782`: 시작한 초기화는 버리지 않고 완료 상태를 보관한다. idle이 될 때 화면에 연결하며, idle 완료 콜백과 실제 build 사이에 다시 스크롤을 시작하는 경우도 보호한다.
- 한 번 연결한 플레이어는 스크롤 때문에 제거·정지하지 않는다. 기존 재생/일시정지·seek·전체 화면·다른 앱 열기, 16:9 고정 슬롯, keep-alive와 닫기 시 dispose를 유지한다.
- `:1676`: 닫을 때 idle 타이머·대기 completer·리스너도 정리한다. 기존 직렬 큐와 30초 대기 상한은 보존한다.

### 문서

- 미출시 노트의 `고친 점`에 사용자 관점 두 줄을 추가했다. 이 worktree의 원본 파일은 주석만 있었으므로 다른 브랜치의 `달라진 점`을 가져오거나 덮어쓰지 않았다.
- `CHANGELOG.md`, `docs/architecture/bounded-reads.md`, `docs/architecture/overview.md`, 기능표 LIST-01·DETAIL-08에 반영했다.

## 시험

실제 Flutter 위젯 렌더와 합성 데이터만 사용했다. 기기·운영 API·운영 계정은 사용하지 않았다.

- `test/widgets/detail_scroll_resume_test.dart` — 새 위젯 시험 11개.
  - 합성 SQLite + 실제 `ReportProvider.refreshAll()`과 demo의 `checkAutoSyncOnResume()` 사용. `main.dart`와 같은 resumed 호출을 observer에 연결한다. 네이티브 로그인·동기화는 호출하지 않는다.
  - inactive→hidden→paused→hidden→inactive→resumed 수명주기를 전달한다. 변경 없는 복귀는 revision·offset이 그대로임을 확인한다.
  - 신고내역 5개 분류·중복차량, 별점·감시 목록에서 새 신고·기존 내용 변경 뒤 같은 카드 y 좌표를 확인한다. 가변 높이 카드를 사용한다.
  - 상세 열린 상태/닫은 상태 복귀, 2페이지, 중복 묶음의 다른 페이지 이동, 새 신고 206건으로 일반 페이지 경계를 넘는 경우를 포함한다.
  - 숨은 하단 탭의 revision 변경 후 복귀, 필터 변경 시 맨 위, 실제 신고내역 탭 왕복, 실제 중복 관리 패널 탭 왕복을 검증한다.
  - 맨 위 새로고침의 12px 여백과 새 항목 삽입 뒤 불필요한 복귀 애니메이션도 검증한다.
- `test/widgets/report_detail_video_test.dart` — 기존 시험 유지 + 새 시험 4개.
  - 스크롤 중 초기화 완료 → 텍스처와 다음 컨트롤러 생성 보류 → 멈춘 뒤 연결.
  - 자동 로딩 debounce 전에 자리표시 탭 → 즉시 컨트롤러 생성.
  - 동영상 5개를 오가도 컨트롤러 재생성·재생 중단이 없고 시트를 닫으면 모두 dispose.
  - 초기화가 idle에서 완료된 뒤 실제 build 전에 스크롤이 재개돼도 연결 보류.
  - 기존 직렬 로딩·16:9 높이·컨트롤 위치 단언 유지.
- `report_sort_paging_test.dart`: 기존 정렬 변경 시험을 유지하고 실제 viewport 타입만 `CustomScrollView`로 맞췄다.
- `client_page_admission_test.dart`: 이전의 revision→1페이지 리셋 단언을 요구사항에 맞춰 현재 페이지 유지로 바꿨다. 미리 받기·중복 요청 방지 단언을 유지하고 현재 페이지 번호·다음 페이지 재조회도 확인한다.

개발 중 시험에서 발견한 가변 높이 카드 25px 오차는 기준 카드 변경 시 기존 sliver의 레이아웃 캐시를 재사용하지 않도록 고쳐 해결했다.
맨 위 경계 시험에서 발견한 [수정 전 12px 오차](top-anchor.log)도 top padding을 좌표 변환에 반영하고 이전 scroll bounds의 복귀 애니메이션을 취소해 수정했다. 이 변경을 반영하기 위해 진행 중이던 두 번째 전체 실행은 중단(종료 코드 130)하고 최종 전체 시험을 새로 실행했다([중단 로그](full-test-interrupted.log)).
초기 생명주기 시험의 잘못된 paused→resumed 직접 전환, fake clock 안에서 미완료 SQLite prefetch를 기다리던 fixture 종료도 수정했다.
중단한 개발 시험은 통과 증거로 세지 않는다. 골든은 갱신하지 않았고 시험을 삭제하지 않았다.

## 실행 증거

모든 Flutter 명령은 `~/development/flutter-3.47.5/bin/flutter`를 사용했다.
시험 임시 경로는 `TMPDIR="$PWD/.dart_tool/detail-scroll-tmp"`로 지정했다. 의존성 재해석 없이 `--no-pub`로 실행했다.

| 명령 (위의 Flutter 절대 경로·TMPDIR 사용) | 종료 코드 | 결과 / 증거 |
|---|---:|---|
| `flutter analyze --no-pub` | 0 | No issues found — [analyze-final.log](analyze-final.log) |
| 최종 코드 `flutter analyze --no-pub lib test` | 0 | No issues found — [analyze-code-final.log](analyze-code-final.log) |
| `flutter test --no-pub --reporter expanded test/widgets/detail_scroll_resume_test.dart test/widgets/report_detail_video_test.dart test/widgets/report_sort_paging_test.dart test/widgets/local_page_prefetch_test.dart` | 0 | 16개 통과(마지막 build 직전 재스크롤 보호 추가 전) — [targeted-16.log](targeted-16.log) |
| 첫 전체 `flutter test --no-pub --reporter expanded` | 1 | 2,961 통과 / 50 skip / 2 실패 — [full-test-initial.log](full-test-initial.log) |
| `flutter test --no-pub --reporter expanded test/widgets/client_page_admission_test.dart test/widgets/report_detail_video_test.dart test/community/fresh_session_reset_test.dart` | 0 | 14개 통과 — [recheck.log](recheck.log) |
| `flutter test --no-pub --reporter expanded test/widgets/detail_scroll_resume_test.dart test/widgets/report_detail_video_test.dart test/widgets/client_page_admission_test.dart test/widgets/report_sort_paging_test.dart test/widgets/local_page_prefetch_test.dart` | 0 | 마지막 맨 위 경계 수정 포함 22개 통과 — [targeted-final.log](targeted-final.log) |
| 최종 전체 `flutter test --no-pub --reporter expanded` | 0 | **2,964 통과 / 50 skip / 0 실패**, 4분 37초 — [full-test-final.log](full-test-final.log) |

첫 전체 실패 중 Client 페이지 단언은 이번 요구와 충돌하는 옛 리셋 기대를 수정했다. 다른 한 건은 변경하지 않은
`fresh_session_reset_test.dart`의 `same session S1 revoked still disconnects`에서 종료된 community DB에 늦은 조회가 도착한 오류다.
해당 파일은 이번 수정 파일을 직접 import하지 않으며, 코드를 고치지 않고 재검증했을 때 통과했다. 최종 전체 실행에서도 해당 세션 시험을 포함해 모두 통과했다. 최초 실패는 위 로그에 보존한다.
실기기 재현 성공이나 프레임 시간 개선 수치는 자동 시험 결과에 포함하지 않았다.

## 검수자 확인 필요 — BLOCKED / 기기 실행 금지로 미실행

1. **공식 앱 왕복**: 6개 분류 각각 목록 중간/2페이지에서 신고 열기 → `안전신문고 앱에서 보기` → 돌아오기. 상세를 그대로 둔 경우와 닫은 경우 모두 같은 신고가 같은 위치에 보이는지 확인한다. 변경 없음·답변 갱신·새 신고 추가를 구분한다.
2. **탭/필터**: 신고내역→알림→신고내역, 먼 분류 탭 왕복, 신고관리 별점/감시/중복/데이터 수정 왕복. 조건이 그대로면 위치 유지, 실제 필터·정렬·분류 조건 변경이면 맨 위인지 확인한다. 공용 필터가 탭 이탈 때 해제되는 기존 정책과 혼동하지 않는다.
3. **동영상 프레임 측정**: 승인된 시험 자료 중 영상 3~5개가 있는 상세에서 빠르게 아래로 이동한다. 자동 로딩이 시작되면 초기화 완료 전에 곧바로 위로 드래그/플링한다. 아래↔위를 반복해 로딩 완료와 스크롤이 겹치도록 한다. 자리표시 직접 탭도 반복한다.
4. 동일 기기·주사율·네트워크 조건의 profile 빌드에서 Flutter DevTools Performance의 UI/raster 프레임 시간과 느린 프레임 수를 전후 비교한다. 60Hz면 16.7ms, 120Hz면 8.3ms 예산을 기준으로 기록한다. 첫 로딩과 캐시가 있는 재방문을 분리하고 재생 중 화면 밖으로 갔다 돌아와도 재생 위치가 유지되는지 본다. 초기화 완료 순간의 텍스처/디코더 native 비용은 위젯 시험으로 수치화하지 않았다.
5. 큰 글꼴·좁은 폭에서 새 카드 삽입 전후 기준 카드 위치, 스크롤 맨 위/아래의 여백, 당겨서 새로고침, 선택/상세 열기 동작을 확인한다. 새 파일 화면 브랜치와 병합 후 같은 경로를 다시 확인한다.

커밋·push·태그·릴리스·빌드/배포 스크립트는 실행하지 않았다. `file_manager_screen.dart`, `file_browser_screen.dart`, `raw_detail*`, 의존성·Manifest·Gradle·VERSION은 변경하지 않았다.

## 2차 수정

- `lib/widgets/local_paged_report_list.dart:261`: 기준 신고 탐색을 현재 페이지의 다음/이전 한 페이지로 제한했다. 조건에서 빠졌거나 한 페이지보다 멀리 밀린 신고는 기존 현재 유효 페이지 대체 규칙을 적용한다. `_readPage`와 `_remember`의 최대 3페이지 캐시·진행 중 조회 공유·취소 조건은 그대로 쓴다.
- `test/widgets/client_page_admission_test.dart:125`: 가짜 페이지 응답 5만 건(250페이지)에서 두 번째 페이지의 기준 신고를 제외한다. 현재 페이지 재조회 외 추가 읽기 ≤2회, 실제 offset `[200, 400, 0]`, 현재 페이지 유지, 제외된 신고 대신 다음 신고 표시를 단언한다. 앞뒤 페이지 왕복과 다음 페이지 prefetch가 캐시를 재사용하는 것도 확인한다. 운영 API는 호출하지 않는다.
- 수정 전 같은 시험은 추가 읽기 **250회**로 실패했다(종료 코드 1, [수정 전 재현](second-anchor-before-retry.log)). 첫 실행은 SQLite 네이티브 컴파일 단계에서 중단했다(종료 코드 130, [중단 로그](second-anchor-before.log)). 재실행 후 실패 원인을 확인하고 구현을 수정했다.
- 기존 `detail_scroll_resume_test.dart`의 새 신고 206건 경계 이동 시험은 수정하지 않았고 그대로 통과했다. 두 대상 파일의 시험 **16개 통과**(종료 코드 0, [대상 시험](second-targeted.log)).
- `docs/architecture/bounded-reads.md`의 전체 페이지 순회 설명을 제한된 탐색과 현재 페이지 대체 규칙으로 정정했다.

검증 명령은 모두 `~/development/flutter-3.47.5/bin/` 아래 도구를 사용했다. 임시 경로는 `TMPDIR="$PWD/.dart_tool/detail-scroll-tmp"`이며 `--no-pub`로 의존성 재해석을 피했다.

| 명령 | 종료 코드 | 결과 / 증거 |
|---|---:|---|
| `dart format lib/widgets/local_paged_report_list.dart test/widgets/client_page_admission_test.dart` | 0 | 수정한 Dart 파일 2개만 확인, 추가 포맷 변경 0개 |
| `flutter test --no-pub --reporter expanded test/widgets/client_page_admission_test.dart test/widgets/detail_scroll_resume_test.dart` | 0 | 16개 통과 — [로그](second-targeted.log) |
| `flutter analyze --no-pub` | 0 | **No issues found** — [로그](second-analyze.log) |
| `flutter test --no-pub --reporter expanded` | 0 | **2,965 통과 / 50 skip / 0 실패**, 3분 44초 — [로그](second-full-test.log) |

`git diff --check`도 종료 코드 0이다. 커밋·기기·운영 API 실행 없이 완료했으며, 의존성·Manifest·Gradle은 변경하지 않았다. 소스·문서·로그·시험 임시 파일은 worktree 안에 기록했다(허용된 Flutter 캐시 사용).
