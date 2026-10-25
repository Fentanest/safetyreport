# 상세 동영상 파일 토큰 구현 보고서

작업서: `docs/tasks/2026-10-25-video-token-task.md` · 작업 위치: `fix/video-token` worktree.
기준 시험은 검수자 제공값(analyze 0건, 3,037 통과 / 50 건너뜀)을 사용했고 다시 측정하지 않았다.

## 원인 근거

- 읽기 전용으로 확인한 공식 디컴파일본 `~/projects/safetyreport/kr.go.safepeople-328/resources/assets/res/www/js/ui/M_MY_01_S0002.js:989`는
  원본 주소 배열과 `tokens`를 연결한다. 처리·결과·결과2·보완의 대응 키는 같은 파일 1017, 1041, 1064, 1108행이다.
- 같은 파일 1284~1285행은 `|`로 나눈 토큰 중 **주소 배열 인덱스**의 값을 동영상 쿼리에 붙인다. 1303행에서 네이티브 플레이어로 전달한다.
- `lib/services/safepeople_adapter.dart:117`의 `sanitizeNative`는 token/tokens로 끝나는 키를 제거한다(157~158행).
  저장용 envelope의 `result`와 `native` 모두 정제된다(534~535행). 따라서 저장된 원본에서 재생 토큰을 얻을 수 없다.
- 기존 플레이어는 저장된 주소와 쿠키·UA만 전달했다. 검수자가 관측한 403과 공식 소스는 파일 토큰 누락 설명에 부합한다.
  이번 작업에서 실제 서버 응답이나 403 해소를 직접 측정하지는 않았다.

## 구현

| 경로 | 변경 및 경계 |
|---|---|
| `lib/services/native_video_tokens.dart:44` | 원본, 답변 행별 처리/결과/결과2, 보완 행별 토큰을 추출한다. 빈 슬롯과 주소 인덱스를 유지하고, 조회 대상 신고 ID를 검사한다. 사진·다른 호스트·쿼리/fragment가 있는 원본 주소에는 새 토큰을 붙이지 않는다. |
| `lib/services/safepeople_adapter.dart:342` | 기존 이름-주소 1:1 짝짓기를 `nativeAttachmentIndices`로 추출해 저장용 정규화와 재생용 조회에서 함께 쓴다. 마지막 경로 조각 우선, 유일한 포함 일치만 허용한다. 정제 규칙은 변경하지 않았다. |
| `lib/services/native_video_tokens.dart:104` | 저장 주소 전체가 일치하는 파일에만 URL 인코딩한 토큰을 붙인다. 모호한 짝, 중복 주소, 없는 토큰은 원래 주소로 반환한다. |
| `lib/services/safepeople_api_service.dart:768` | 시트 소유 `SafepeopleVideoSession`이 첫 영상 로딩 때 기존 `_read`/`_session`/`_gate`로 `mySingoDetail`만 읽는다. 차량·기관·보완 전용 API나 저장용 fetch 경로를 호출하지 않는다. 성공·실패 Future를 공유하고 수동 재시도에서 갱신한다. |
| `lib/services/safepeople_api_service.dart:263` | 영상 조회는 429를 받으면 공유 관문에 Retry-After를 남기고 즉시 오류로 끝낸다. 명시적 재시도도 그 대기 시간을 지킨다. 기존 일반 조회의 429 동작, 401 세션 갱신, 유한 네트워크 재시도는 유지한다. |
| `lib/widgets/report_detail_sheet.dart:175` | 시트가 상태를 소유해 닫힘·신고 ID 변경 때 토큰 캐시를 폐기한다. 계정·epoch·generation 검사를 재사용하며 Client 모드는 resolver에서 제외한다. |
| `lib/widgets/report_detail_sheet.dart:1698` | 기존 영상 대기열 안에서 토큰 주소를 얻은 뒤 기존 헤더를 붙인다. 스크롤 idle 대기, 한 번에 하나 초기화, 자리표시 탭 즉시 시작, 16:9 칸, keep-alive를 유지한다. 재시도는 토큰도 다시 조회한다(1806행). |
| `lib/widgets/report_detail_sheet.dart:675` | 외부 앱 열기도 같은 resolver·헤더로 다운로드한다. 네트워크 예외 원문에는 자격 주소가 들어갈 수 있어 일반 오류 문구만 표시한다. 다운로드 실패 후 다시 누르면 토큰을 갱신한다. |

토큰은 시트 메모리와 재생·다운로드 요청에만 존재한다. Report 필드·위젯 키·파일명·정규화 원본·신고 DB·원본 파일에 대입하지 않는다.
DB 백업/교환·커뮤니티 업로드 경로는 변경하지 않았다. 기존 다운로드 캐시는 콘텐츠와 해시 기반 메타데이터를 기록하며 주소 원문은 저장하지 않는다.
회원 세션의 기존 보안 저장과 일시적인 첨부 토큰을 구분했다.

`CHANGELOG.md`, `docs/releases/unreleased.md`, `docs/architecture/official-app-read-api.md`에 반영했다.
아키텍처 문서의 요청 식별값 회전 허용 문구는 `PROJECT_RULES.md` 및 실제 관문과 반대여서 금지로 정정하고 “코드 대조 정정”에 남겼다.

## 시험과 실행 증거

모든 새 응답·파일·자격은 합성 값이다. 실제 계정·주소·토큰·쿠키를 fixture나 보고서로 가져오지 않았다.
임시 시험 디렉터리는 `TMPDIR="$PWD/.agent-runs/video-token/tmp"`로 worktree 안에 두었다.
Flutter는 `~/development/flutter-3.47.5/bin/flutter`만 사용했다.

| 시험 | 확인 내용 |
|---|---|
| `test/services/native_video_tokens_test.dart` (8개) | 5개 묶음, 복수 답변, 재정렬·빈 슬롯, URL 인코딩, 정확 파일명 우선, 유일한 포함 일치, 모호한 이름·중복 주소·없는 토큰·다른 신고 거부 |
| `test/services/safepeople_api_service_test.dart` (7개 추가) | 동시·순차 영상 상세 요청 1번, 불필요한 API 없음, 같은 헤더, 파일 토큰의 보안 저장 혼입 없음, 403/429/500 실패 공유와 재시도, Retry-After, 재생 실패 갱신, 시트 폐기·계정 세대·Client 경계 |
| `test/services/safepeople_adapter_test.dart` (1개 추가) | 실제 격리 SQLite의 신고/파서 원본 열과 상세 원본 BLOB, 원본 JSON 파일, 공유용 정규 원본 바이트에 파일 토큰이 없음을 확인. 기존 파서/DB 동등성 시험도 유지 |
| `test/widgets/report_detail_video_tokens_test.dart` (7개) | 실제 Flutter 위젯에서 2개 영상 조회 공유·헤더·오류/재시도·시트 종료·Client 제외·외부 다운로드를 확인. HTTP/플레이어/외부 앱 실행만 가짜로 바꾸고 다운로드 파일 캐시는 실제 실행 |
| 기존 동영상·상세·정제 시험 | 스크롤 중 지연, 순차 초기화, 수동 탭, 화면 밖 재생 보존과 종료, 상세 표시, 원본 정제 회귀를 포함 |

새 시험을 만드는 과정에서 URI 비교와 fixture 자료형, Provider·fake async·파일 I/O 시험 환경 오류를 수정했다.
임시 진단 출력은 제거했고 시험 삭제·골든 갱신·기존 시간제한 완화는 하지 않았다.
최초 SQLite 네이티브 빌드의 Visual Studio 탐색 메시지는 이후 Linux clang 빌드 완료로 이어졌으며 의존성·빌드 설정은 바꾸지 않았다.

최종 실행 결과: **구현·자동 검증 완료. 실기기 확인은 아래 검수자 항목으로 남김.**

| 최종 검증 | 결과 | 종료 코드 |
|---|---|---|
| `flutter analyze --no-pub` | `No issues found! (ran in 118.1s)` — 0건 | 0 |
| 전체 `flutter test --no-pub --concurrency=2 --reporter=expanded` | `12:46 +3060 ~50: All tests passed!` — 3,060 통과 / 50 건너뜀 / 실패 0 | 0 |
| `git diff --check` | 공백 오류 없음 | 0 |
| 기준 코드와 정제 함수 대조 | `sanitizeNative` 본문 완전 동일 | 0 |
| 금지 대상 변경 검사 | 의존성·Android 설정·VERSION·Provider·테마·main.dart 변경 없음 | 0 |

제공받은 기준보다 통과 시험이 23개 늘었고 건너뜀은 동일하다. 전체 시험 실패가 없어 시간 민감 시험의 별도 재실행은 필요하지 않았다.
정적 분석과 전체 시험은 이번 변경 후 수행했으며 기준 시험을 다시 잰 결과가 아니다.

실행 명령(변경 후 검증):

```sh
TMPDIR="$PWD/.agent-runs/video-token/tmp" ~/development/flutter-3.47.5/bin/flutter analyze --no-pub
TMPDIR="$PWD/.agent-runs/video-token/tmp" ~/development/flutter-3.47.5/bin/flutter test --no-pub --concurrency=2 --reporter=expanded
git diff --check
```

로컬 실행 로그: `.agent-runs/video-token/analyze-final.log`, `.agent-runs/video-token/full-test.log`.
정제 함수·금지 파일·공백 검사 증거는 `.agent-runs/video-token/final-checks.log`다.
외부 다운로드 단독 최종 실행은 `.agent-runs/video-token/external-3.log`에서 1개 통과·종료코드 0이다.
이전 신규 시험 수정 과정의 로그도 같은 로컬 디렉터리에 남겼다.

## 검수자 확인 필요 / BLOCKED

**실제 공식 서버 왕복과 Android 재생 성공 판정은 BLOCKED(작업서상 검수자 전용) / NOT_RUN이다.**
기기·에뮬레이터·adb·운영 API는 호출하지 않았다. 소스 근거와 합성 시험만으로 실기기 403 해소를 확정하지 않는다.
검수자는 허용된 시험 기기·계정에서 아래 순서로 읽기만 확인한다.

1. 앱을 열고 보존 기간 안의 사진과 동영상이 함께 있는 기존 신고 상세를 연다. 영상이 화면 밖에 있거나 스크롤 중일 때 먼저 불러오지 않는지 확인한다.
2. 영상이 보이는 위치에서 스크롤을 멈춘다. 순서대로 로딩되고 재생되는지, 기존 403 오류가 사라졌는지 확인한다. 자리표시를 누르면 idle 대기 없이 시작되는지도 확인한다.
3. 같은 상세의 다른 영상도 재생한다. 필요하면 요청 **건수·상태 코드만** 확인해 성공 경로의 상세 조회가 1번인지 검수한다. 전체 URL·쿼리·헤더·본문·로그캣 원문은 저장하지 않는다.
4. 스크롤로 영상을 화면 밖으로 보냈다가 돌아와 재생 위치·컨트롤러가 유지되는지 확인하고, 전체화면·탐색·사진 표시를 함께 확인한다.
5. 동영상의 ‘다른 앱으로 열기’를 눌러 다운로드 후 외부 앱에서 재생되는지 확인한다. 같은 시트에서 불필요한 상세 재조회가 없는지 함께 확인한다.
6. 네트워크를 끊은 상태에서 새 상세를 열어 영상 로딩 실패와 ‘재시도’를 확인한다. 연결을 복구하고 한 번 재시도해 새 조회로 회복하는지 확인한다. 제한을 일부러 만들거나 반복 호출하지 않는다. 429가 관측되면 대기/중단하고 우회하지 않는다.
7. 시트를 닫았다 다시 열어 새 자격 조회가 일어나는지 확인한다. 토큰 유효기간을 추정해 기다리기보다는 실제 만료가 관측될 때 재시도의 회복을 확인한다.
8. 가능한 기존 자료에서 처리·결과·보완 첨부도 확인한다. 현재 앱에 표시되는 주소가 신선한 상세의 어느 묶음과도 정확히 맞지 않으면 토큰 없이 시도하므로, 그런 사례는 위치·상태만 안전하게 기록해 별도 검토한다.
9. 원본 JSON 보기/파일 내보내기와 DB 원본에 파일 토큰 키·쿼리가 추가되지 않았는지 값 자체를 복사하지 않고 확인한다. 네이티브 플레이어 측 진단에도 자격 주소가 출력되지 않는지는 기기 검수 범위다.

커밋·push·태그·릴리스는 하지 않았다. 의존성·Manifest·Gradle·VERSION·Provider·테마·main.dart는 변경하지 않았다.
공식 디컴파일본 및 메인 레포는 읽기만 했으며, 작업서의 기기/API 금지에 대한 추가 승인을 요청하지 않았다.
