# 새 파일 화면 + 원본 JSON 앱 내부 저장 작업서 (2026-10-25)

담당: Astra(Codex gpt-6-astra). 검수: Claude(Opus).
작업 폴더: `~/projects/safetyreport-wt/file-manager`(branch `feat/file-manager`, 기준 `7c6c4747` = 2.6.0+186).
Flutter 는 반드시 `~/development/flutter-3.47.5/bin/flutter`(PATH 의 `flutter` 는 3.41.6이라 `pub get` 이 실패한다).
먼저 `AGENTS.md`, `PROJECT_RULES.md` 를 읽는다.

## 0. 왜 하는가 (검수자가 확인한 원인)
사용자 폴드 8(최신 Android)에서 동기화 중 원본 JSON 사본 쓰기가 모두 실패했다:
`원본 파일 쓰기 실패 — DB 저장은 유지합니다 (ID): PathAccessException: Cannot rename file to '/storage/emulated/0/Documents/mysafetyreport/raw_details/ID.json', path = '….json.tmp' (OS Error: Operation not permitted, errno = 1)`.

- 원인: Android 11+ 공용 저장소는 파일마다 만든 앱이 주인이다. 앱을 지웠다 다시 설치하면 예전 설치본이 만든 `raw_details/*.json` 이 남고,
  새 설치본은 그 파일을 **읽기·덮어쓰기·삭제 모두 못 한다**. `writeRawDetailFile`(`lib/services/raw_detail.dart`)의 `.tmp` 쓰기는 되지만 `rename` 이 EPERM.
- 검수자가 Android 15 에뮬레이터에서 앱 프로세스로 재현: 자기 파일 덮어쓰기 OK / 다른 주인·이전 설치본 파일은 rename EPERM, 읽기·직접 쓰기 EACCES, 삭제 ENOENT(안 보임). 실패한 `.tmp` 는 남는다.
- DB(`getDatabasesPath()`, 앱 내부)는 영향 없다.

## 1. 사용자 결정
1. 원본 JSON 사본은 **앱 내부 저장소**에 저장한다. PC 에 USB 로 꺼내 보는 경우는 고려하지 않는다.
2. 기존 파일 화면(`lib/screens/file_browser_screen.dart`)이 낡아서 **새 파일 화면을 만든다**. 시안은 `.agent-runs/file-manager-design/`
   (`file_manager_light.png`·`file_manager_dark.png`, 원본 크기 `shots/*.png`, 시안 코드 `zz_file_manager_design_test.dart`).
   시안 코드는 앱 테마(`AppTheme`·`SrColors`·`SrRadius`·`SrTextStyles`)로 그린 것이다 — 모양·간격·문구의 기준으로 쓰되 그대로 복사하지 말고 실제 구조로 다시 짠다.
3. 시안에서 바꾼 점: **복사·이동은 "기기 저장소로 내보내기" 하나로 단순화**한다. 시안 5번 화면(앱 내부 폴더 고르기·새 폴더 만들기·"여기로 이동")은 만들지 않는다.
   앱 안에 사용자 폴더를 만드는 기능도 없다.
4. "이 신고 열기"(원본 JSON 에서 그 신고의 상세 시트를 연다)는 넣는다.
5. 나머지는 시안대로.

## 2. 할 일

### A. 원본 JSON 저장 위치 → 앱 내부
1. 위치: `getApplicationSupportDirectory()` 아래 `raw_details/`. 경로를 정하는 함수는 한 곳(`AppStoragePaths` 에 비동기 함수 추가 등)에 두고,
   `writeRawDetailFile` 기본값, `DbOptimize.ensureRawFile`·`processAll` 의 기본값(`lib/services/db_optimize.dart`), 원본 보기 화면의 "파일로 다시 쓰기",
   설정의 "원본 응답 폴더" 진입이 모두 그 함수를 쓴다. 시험용 `dir`/`rawFileDirForTest` 주입은 유지.
2. 백그라운드 엔진(WorkManager·알림 처리 FlutterEngine, `docs/architecture/android-runtime.md`)에서도 원본을 쓴다. 그 엔진에서 `path_provider` 가 등록돼 동작하는지
   코드로 확인하고 보고서에 근거(파일:줄)를 쓴다. 경로를 못 얻으면 **파일 쓰기만 건너뛰고 로그를 남긴다 — DB 저장은 절대 막지 않는다**(지금 규칙과 같음).
3. `writeRawDetailFile`: `rename` 이 실패하면 `.tmp` 를 지우고(실패해도 무시) 예외를 다시 던진다. 남는 `.tmp` 가 없게.
4. 예전 위치 `Documents/mysafetyreport/raw_details`(또는 Download 대체 경로)는 **건드리지 않는다**(읽기·이동·삭제 시도 없음). 새 화면에도 보이지 않는다.
5. 기존 사용자는 새 내부 폴더가 비어 시작한다. 원본 JSON 폴더가 비었거나 DB 원본보다 적으면 빈 상태/폴더 메뉴에
   **"저장된 원본으로 파일 만들기"**(DB `report_detail_raw` → 없는 파일만 생성, 진행 표시·취소, 끝나면 "N개 만들었습니다")를 둔다.
   만드는 내용은 지금 동기화·"파일로 다시 쓰기"가 쓰는 것과 **바이트 단위로 같아야** 한다(같은 sanitize·같은 인코더 재사용). UI 를 멈추지 않게 나눠서 처리.

### B. 새 파일 화면 (Standalone)
기존 `FileBrowserScreen` 은 Client(서버 파일) 경로용으로 **지우지 않고 남긴다**(Client 진입은 막혀 있지만 코드는 보존 — PROJECT_RULES §1).
`AppRoutes.openFiles` 는 Standalone 이면 새 화면, Client 면 기존 화면. `AppRoutes.openRawDetails` 는 새 화면의 원본 JSON 폴더를 바로 연다.
네이티브 딥링크 옛 인덱스 5 → `openFiles` 그대로.

**B-1. 홈(시안 1번)**
- 앱바 "파일" + 검색(모든 폴더 파일 이름 검색) + ⋮(새로고침 정도).
- 보관 중인 파일 카드: 전체 용량·개수, 폴더별 비율 막대와 범례.
- "엑셀로 내보내기" 카드: 지금 `FileBrowserScreen._exportExcel` 동작을 **그대로** 옮긴다(옵션 묻기·진행·취소·저장 위치·완료/실패 문구 의미). FILE-07.
- 폴더 목록: 아래 분류. 각 행에 아이콘 타일·이름·꼬리표(**앱 내부**/**문서 폴더**)·설명·개수·용량·›.
  - 원본 JSON — 앱 내부 `raw_details/*.json`.
  - DB 백업 — 문서 폴더 루트의 `*.db` 와 짝 파일(`*.db-wal`·`*.db-shm`·`*.db-journal`). 짝 파일은 따로 세지 말고 본 파일에 묶어 보이거나, 보인다면 본 파일 바로 아래.
    이름이 시각인 백업(`backup_data_<ms>.db`, `standalone_backup_<ms|µs>.db`, `server_db_<ms>.db`)은 제목을 "2026년 9월 27일 17:00 백업"처럼, 원래 파일 이름은 부제로.
  - 엑셀 내보내기 — 문서 폴더의 `*.xlsx`(엑셀 내보내기가 실제로 저장하는 곳을 코드로 확인).
  - 지역 순위 — 문서 폴더 `sunwi/`.
  - 기타 — 위에 안 맞는 문서 폴더 루트의 파일·하위 폴더. **비어 있지 않을 때만** 보인다. 어떤 파일도 조용히 숨기지 않는다(예전 탐색기에서 보이던 것은 새 화면 어딘가에서 보여야 한다).
- 최근 파일: 모든 폴더에서 최근 수정 3개 + "모두 보기".
- 문서 폴더 쪽에는 짧은 안내 한 줄: 다른 앱이나 예전 설치본이 만든 파일은 이 화면에 보이지 않을 수 있고, 백업 복원은 설정 > DB 복원에서 파일을 직접 고른다.

**B-2. 폴더 화면(시안 2번)**
- 앱바: 폴더 이름 + "N개 · 용량" 부제, 선택 모드 버튼, ⋮.
- 원본 JSON 폴더 안내(시안 문구 그대로): "신고 상세를 받을 때마다 자동으로 저장됩니다. 앱을 지우면 함께 지워지니, 남겨 둘 파일은 내보내기 하세요."
- 검색칸(원본은 "신고번호로 찾기", 다른 폴더는 "파일 이름으로 찾기") + 정렬(최근순·이름순·크기순, 오름/내림). 고른 정렬은 기기에 기억.
- 최근순일 때 날짜 묶음(오늘 / 어제 / M월 d일, 오른쪽에 그 묶음 개수). 다른 정렬은 묶음 없이.
- 행: 아이콘 타일·이름(숫자 고정폭)·"크기 · 시각"·⋮. 탭하면 열기(아래), 길게 누르면 선택 모드.
- **성능**: 원본 JSON 은 수천~수만 개다(5만 건 신고 기준으로 생각). 목록 읽기·stat 은 build 밖에서 비동기(필요하면 isolate), 그리기는 지연 생성(ListView.builder/Sliver).
  화면을 열 때 버벅임 없이 첫 화면이 나와야 한다. 대량 목록에 blur·glow 금지(ui-renewal-spec §4).

**B-3. 선택 모드(시안 3번, 단 버튼 변경)**
- 앱바: ✕ · "N개 선택" · "전체 선택"(지금 검색 결과 전체). 뒤로 가기는 선택 해제.
- 하단 떠 있는 버튼 줄: **공유 · 내보내기 · 삭제** 3개(복사·이동 없음). 삭제는 오류색.
- 공유는 한 번에 너무 많으면(예: 100개 초과) 막고 "많은 파일은 내보내기를 쓰세요" 안내(Intent 크기 한도로 앱이 죽지 않게).

**B-4. 파일 하나 메뉴(시안 4번, 바텀시트)**
머리: 아이콘·이름·"크기 · yyyy-MM-dd HH:mm · 앱 내부/문서 폴더". 항목:
- 원본 JSON: 내용 보기(기존 `RawDetailViewScreen`) / **이 신고 열기**(파일 이름 = 신고 ID → `LocalDbService.getReport` → `showReportDetailSheet`; 없으면 "이 신고는 앱에 저장돼 있지 않습니다") / 공유 / 내보내기 / 삭제.
- 그 밖: 열기(기존 `_openSavedFile`/`OpenFilex` 동작과 공유 대체 그대로) / 공유 / 내보내기 / 삭제.

**B-5. 내보내기(기기 저장소)**
- 공용 폴더에 직접 쓰지 않는다(이번 오류의 원인). Android 저장소 접근 프레임워크(SAF)를 쓴다:
  - 파일 1개: `ACTION_CREATE_DOCUMENT`(사용자가 위치·이름 확정, Google Drive 등도 가능).
  - 여러 개: `ACTION_OPEN_DOCUMENT_TREE` 로 폴더를 고르고 각 파일을 `DocumentsContract.createDocument` 로 만든 뒤 스트림 복사. 이름이 겹치면 덮어쓰지 말고 새 이름.
- 새 패키지를 추가하지 말고 Kotlin `MainActivity` 에 MethodChannel(예: `com.fentanest.mysafetyreport/file_export`)로 구현한다. 복사는 메인 스레드 밖에서, 큰 파일(수십 MB DB 백업)도 메모리에 통째로 올리지 않는다.
  Manifest·Gradle 변경은 필요 없어야 한다(필요하면 멈추고 보고).
- 진행 표시(N/M)와 취소, 결과 "N개 내보냈습니다"(일부 실패면 개수와 이유). 사용자가 고르기 창을 닫으면 조용히 끝낸다.
- 원본은 그대로 둔다(이동 아님).

**B-6. 삭제**
- 확인 창. 원본 JSON 은 "앱에 저장된 신고 원본은 남아 있어 언제든 다시 만들 수 있습니다." 를 함께 보인다. 문서 폴더 파일은 되돌릴 수 없다고 알린다.
- 파일만 지운다(신고 레코드 삭제 아님 — PROJECT_RULES §1). `raw_details` 폴더 자체는 지울 수 없다(기존 규칙 유지).
- 지울 수 없는 파일(권한 등)은 개수와 함께 알린다.

**B-7. 공통**
- 색·반경·글자는 토큰만(`test/theme/design_token_scan_test.dart` 통과: `lib/theme/` 밖 색 리터럴·12 미만 글자·단계 밖 반경 금지).
- 라이트/다크, 360dp 폭, 글자 크기 1.3배·2배에서 잘림·겹침 없음. 누르는 영역 48dp 이상. 아이콘 버튼에 의미 있는 설명(Semantics/tooltip).
- 화면 문구는 쉬운 한국어. "크롤링" 같은 Client 용어·내부 용어 금지. 날짜·크기 표기는 시안과 같게.
- 빈 상태·오류는 `SrEmptyState`, 알림은 `showSrSnack`, 바텀시트 모양은 앱 기존 시트와 같게.

### C. 문서
- `docs/design/feature-matrix.csv`: FILE-04~08(Standalone) 을 새 화면 기준으로 고치고, 새 기능(이 신고 열기·내보내기·원본 다시 만들기·검색·정렬) 행 추가. FILE-01~03(Client)은 유지.
- `docs/architecture/`: 원본 JSON 위치 변경과 이유(공용 저장소 소유권), 새 MethodChannel(`android-runtime.md`), 화면 구조(`overview.md`), 데이터 계약 문서에 원본 파일 위치가 적혀 있으면 정정.
- `docs/design/ui-renewal-spec.md` §6 의 "파일" 적용 기록.
- `CHANGELOG.md` 에 작업 기록. `docs/releases/unreleased.md` 고친 점·새 기능을 사용자 관점으로(기존 `docs/releases/v2.5.0.md` 형식):
  - 동기화할 때 "원본 파일 쓰기 실패"가 계속 뜨던 문제(앱을 다시 설치한 기기)
  - 새 파일 화면(검색·정렬·여러 개 선택·기기 저장소로 내보내기·이 신고 열기)
  - 원본 JSON 이 앱 안에 저장된다는 점, 예전 `Documents/mysafetyreport/raw_details` 폴더는 필요 없으면 파일 앱에서 지워도 된다는 점

### D. 시험
- 단위: 원본 경로가 앱 내부 함수에서 오는지, rename 실패 시 `.tmp` 정리, 폴더 분류 규칙(짝 파일·기타·숨김 없음), 백업 제목 변환, 정렬·날짜 묶음·검색, 공유 개수 한도,
  원본 다시 만들기가 기존 쓰기와 바이트 같음·없는 것만 만듦·취소.
- 위젯: 홈(분류·개수·용량·꼬리표·기타 조건부), 폴더(검색·정렬·묶음), 선택 모드(전체 선택·뒤로 가기 해제·버튼 3개), 파일 메뉴 항목(원본/그 밖), 이 신고 열기 없음 안내,
  삭제 확인 문구, 내보내기 채널 호출 인자(채널은 가짜로), 라이트/다크·360dp·글자 2배 overflow 없음.
- 기존 `FileBrowserScreen` 시험은 Client 경로로 계속 통과해야 한다. 목적이 바뀐 시험은 같은 목적의 단언으로 옮기고, 지우지 않는다.
- 시작할 때 baseline(`flutter analyze`, `flutter test`)을 기록하고, 끝에 그보다 나빠지지 않음을 보인다(AGENTS.md 의 기준 수치는 오래됐을 수 있다 — 실제 baseline 을 잰다).

## 3. 금지
- commit·push·태그, 메인 레포 `~/projects/safetyreport` 쓰기, 이 worktree 밖 쓰기(Flutter·pub 캐시 제외).
- `VERSION`·서명·키스토어, `pubspec.yaml` 의존성 추가·변경, Manifest·Gradle 변경(필요하면 멈추고 보고).
- adb·에뮬레이터·실기기 조작, 공식 안전신문고·커뮤니티 서버 등 운영 API 호출.
- 골든 갱신으로 실패 숨기기, 시험 삭제, `dart format` 레포 전체 실행(고친 파일만 format).
- Client 코드 삭제, DB 스키마·서버 계약·동기화 규칙 변경(원본 파일 위치 말고는 바꾸지 않는다).

## 4. 보고
`docs/implementation/file-manager/ASTRA-REPORT.md`:
- 바꾼 파일 목록과 이유, 결정한 점과 근거(파일:줄).
- 백그라운드 엔진 `path_provider` 근거.
- 실행 증거: 명령·종료 코드·요약(baseline 과 끝 결과 둘 다). 실행 못 한 것은 NOT_RUN 으로.
- **검수자 확인 필요** 목록: 실제 기기에서만 볼 수 있는 것(SAF 고르기 창, Google Drive 저장, 실제 화면 모양, 큰 폴더 성능 등).
