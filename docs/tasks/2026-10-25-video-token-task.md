# 신고 상세 동영상 403 작업서 (2026-10-25)

담당: Astra(Codex gpt-6-astra). 검수: Claude(Opus).
작업 폴더: `~/projects/safetyreport-wt/video-token`(branch `fix/video-token`, 기준 `release/2.6.1` = `697db755`, 2.6.1 출시 후보 — 파일 화면·목록 위치·동영상 로딩 시점·최적화 표시·전체 재동기화 수정이 이미 합쳐져 있다).
Flutter 는 반드시 `~/development/flutter-3.47.5/bin/flutter`. 먼저 `AGENTS.md`, `PROJECT_RULES.md`,
`docs/architecture/official-app-read-api.md`, `docs/architecture/official-app-request-identity-and-session.md` 를 읽는다.

## 증상 (검수자가 시험용 실기기에서 확인)
신고 상세 시트의 동영상이 모두 "동영상을 불러오지 못했습니다". logcat: `ExoPlaybackException: Source error — HttpDataSource$InvalidResponseCodeException: Response code: 403`.
같은 신고의 사진(jpg)은 정상. 사진·동영상 모두 `https://m.safetyreport.go.kr/fileDown/…` 이고, 같은 헤더(`SafepeopleApiService.officialFileHeaders` → 앱용 세션 쿠키·UA)를 쓴다.
요청 경로 코드는 2.6.0 과 같다 — 2.6.0(앱용 API 일원화) 이후 모든 사용자에게 있는 문제로 보인다.

## 검수자가 확인한 원인
1. 공식 앱(디컴파일본, 메인 레포의 추적되지 않는 폴더 `~/projects/safetyreport/kr.go.safepeople-328/` — 읽기만)의 상세 화면
   `resources/assets/res/www/js/ui/M_MY_01_S0002.js:1281-1303` 은 동영상 확장자(avi/mp4/wav/wmv/mov…)면
   `link + "?token=" + arrTokens[fileIdx]` 로 **파일별 토큰을 붙여** 네이티브 플레이어(`playVideo`)에 넘긴다.
   토큰 필드: 원본 첨부 `tokens`(989행), 처리 첨부 `cManageFileTokens`, 결과 첨부 `cResultFileTokens`·`cResultFile2Tokens`(1017·1041·1064행), 보완 `splmntTokens`(1108행). `|` 구분, 파일 순서와 같은 인덱스.
2. 우리 앱은 원본을 저장하기 전 `sanitizeNative`(`lib/services/safepeople_adapter.dart:117-165`)가 키 이름이 `token`/`tokens` 로 끝나면 모두 지운다.
   그래서 저장된 원본·DB 의 첨부 주소에는 토큰이 없고, 동영상 요청이 403 이다. 사진은 토큰이 필요 없다.
3. 네이티브 플레이어 쪽 요청 방식(Range 등)은 원인으로 보지 않았다 — 토큰을 붙인 요청으로 직접 확인할 것.

## 고칠 것
1. **토큰은 원본 JSON(`report_detail_raw`·원본 파일 사본)·신고 DB 열·DB 백업/교환·커뮤니티 업로드·로그에 넣지 않는다.** `sanitizeNative` 의 token 제거 규칙은 그대로 둔다.
2. 동영상을 불러올 때(자동 로딩 또는 자리표시 탭) 그 신고의 토큰을 **그때 받아 쓴다**: 앱용 상세 API 를 기존 서비스(`SafepeopleApiService.fetchDetail` 등)·기존 관문(요청 간격·429 대기·세션)으로 한 번 불러
   sanitize 전에 해당 첨부 묶음의 토큰만 꺼낸다. 메모리에만 신고별로 잠시 보관(시트가 열린 동안, 또는 짧은 시간)해서 같은 상세의 여러 동영상이 요청을 한 번만 쓰게 한다.
   요청 식별정보 규칙(공식 앱과 같은 UA·head·쿠키, 회전 금지, 429 에는 멈춤)을 지킨다.
3. 첨부 주소와 토큰의 짝: 동영상 주소가 어느 묶음(원본/처리/결과/보완)의 몇 번째인지 기존 짝짓기 규칙(`fetchDetail` 의 "첨부 이름-주소 1:1 정확 짝짓기", 440행 부근)과 같은 방식으로 정확히 맞춘다.
   못 맞추면 토큰 없이 시도(지금과 같음)하고 추측으로 다른 파일의 토큰을 붙이지 않는다.
4. 토큰을 붙인 주소에도 지금 헤더(앱용 쿠키·UA)를 그대로 쓴다. "다른 앱으로 열기"(내려받아 외부 앱)도 동영상이면 같은 토큰 주소로 받는다.
5. 실패 처리: 토큰 조회 실패·세션 거부·429 는 지금처럼 "동영상을 불러오지 못했습니다 · 재시도" 로 보이되, 재시도가 토큰을 다시 받는다. 무한 재시도 없음.
6. 동영상 로딩 시점 수정(스크롤 중 미룸·한 번에 하나·자리표시 탭 즉시)과 keep-alive 는 그대로 유지한다.
7. Client(PC) 모드 매체 경로는 바꾸지 않는다.

## 시험
- 가짜 상세 응답(합성 값)으로: 묶음별 토큰 추출·인덱스 짝, 토큰 붙인 주소, 토큰이 원본/DB/로그에 남지 않음, 같은 상세 여러 동영상 = 상세 요청 1번, 실패 → 재시도 때 다시 받음, 짝 못 맞춤 → 토큰 없이.
- 기존 동영상·상세·sanitize 시험 전부 통과.
- 실제 공식 서버 왕복은 검수자가 시험용 실기기에서 확인한다 — 보고서에 조작 순서를 쓴다.

## 공통
- `docs/releases/unreleased.md` 고친 점에 한 줄(예: "신고 상세의 동영상이 '동영상을 불러오지 못했습니다'로 나오며 재생되지 않던 문제"). 기존 형식 그대로.
- `CHANGELOG.md`, `docs/architecture/official-app-read-api.md` 에 첨부 토큰 규칙(받는 시점·저장하지 않음) 기록.
- `flutter analyze` 0건, 전체 `flutter test` 통과(기준: 이 브랜치 시작점 3,037 통과 / 50 건너뜀). 시간 민감 시험이 부하로 실패하면 단독 재실행 결과를 함께 적는다.

## 금지
commit·push·태그, 메인 레포 쓰기(디컴파일본은 읽기만), worktree 밖 쓰기(Flutter·pub 캐시 제외), 의존성·Manifest·Gradle·VERSION 변경, adb·에뮬레이터·실기기, 운영 API 호출,
골든 갱신으로 실패 숨기기, 시험 삭제, 레포 전체 `dart format`. 토큰·쿠키·실제 주소를 로그·보고서·시험 고정값에 남기지 않는다.

## 보고
`docs/implementation/video-token/ASTRA-REPORT.md`: 원인 근거(파일:줄), 바꾼 점, 시험, 실행 증거, 검수자 확인 필요(실기기 조작 순서).
