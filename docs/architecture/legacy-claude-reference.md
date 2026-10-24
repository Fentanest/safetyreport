# legacy CLAUDE.md 원문 보관본

> 2026-09-24 문서 체계화 직전의 루트 `CLAUDE.md` 원문(sha256 `32e8f475b492e8b5a8b1db131f250486d8175fd4b8728062ca2fede28c079481`,
> 마지막 변경 커밋 `161b68dc8cf4cdfacbeb15fa580839a011f0b163`, 작업 base HEAD `c64be69a`).
> **자동 import 대상이 아니다.** 참고/대조용으로만 읽는다. 현행 정보는 `docs/architecture/*.md` 를 본다.

----- 원문 시작 -----

# safetyreport-mobile — CLAUDE.md

프로젝트 추적 문서. 코드베이스 파악 / 디자인 결정 / 작동 방식 / 함정 기록.

- 작업/버그/세션 이력은 `CHANGELOG.md`에만 기록한다.
- `CLAUDE.md`에는 구조 변경, 설계 의도, 운영상 주의점만 남긴다.

---

## 프로젝트 개요

Flutter + Kotlin 하이브리드 Android 앱. 안전신문고 신고 처리 현황을 자동 모니터링.

**두 가지 사용 모드** — UI / 로직 대부분이 모드별로 분기:

| 모드 | 데이터 소스 | 사용 시점 |
|------|------------|-----------|
| **Client** (server) | 직접 운영하는 크롤링 서버 (`~/projects/safetyreport`) | 라즈베리파이 등 24/7 서버 운영자 |
| **Standalone** | 안전신문고 공식 API 직접 호출 + 로컬 SQLite | 서버 없이 모바일 단독 |

`AppMode` enum (`lib/models/app_mode.dart`) 으로 식별. `ReportProvider.appMode` 가 단일 source of truth.
숨은 **Play Console 심사용 데모 경로**도 존재:
Standalone 로그인 화면에서 `demo / demo`(휴대폰번호 공란) 또는 `demo / demo / demo` 입력 시
실제 로그인 없이 예시 신고 3건이 들어있는 로컬 DB를 연다.

---

## 기술 스택

- **Flutter**: UI / 상태관리 (Provider) / 로컬 DB (sqflite) / SharedPreferences / 보안 저장 (flutter_secure_storage)
- **Kotlin Native**: 백그라운드 서비스 3개, MainActivity 브릿지 (MethodChannel)
- **MethodChannel**: `com.fentanest.mysafetyreport/permissions` (모든 native ↔ Flutter 통신)

---

## 디렉토리 구조

아래 루트 항목은 **2026-05-06 기준 `git ls-files`로 추적되는 경로만** 적는다.
로컬 산출물/작업물 (`resultstest/`, `android/.kotlin/` 등)은 구조 표기에서 제외.

```
.github/                         ── GitHub Actions 워크플로
android/                         ── 실제 배포 대상 Android 프로젝트 + Kotlin 서비스
ios/                             ── 추적 중인 iOS Runner 스캐폴드
lib/                             ── Flutter 앱 본체
linux/                           ── 추적 중인 Linux 스캐폴드
macos/                           ── 추적 중인 macOS 스캐폴드
test/                            ── Flutter 기본 위젯 테스트
web/                             ── 추적 중인 Web 스캐폴드
windows/                         ── 추적 중인 Windows 스캐폴드
README.md                        ── 사용자용 프로젝트 안내
CHANGELOG.md                     ── 세션/변경 기록
CLAUDE.md                        ── 개발자용 코드베이스 컨텍스트/함정 기록
LICENSE                          ── 라이선스
PRIVACY_POLICY.md                ── 개인정보처리방침
VERSION                          ── 앱 버전 단일 소스
pubspec.yaml / pubspec.lock      ── Flutter 패키지/버전 정의
analysis_options.yaml            ── Dart/Flutter 분석 규칙
flutter_launcher_icons.yaml      ── 앱 아이콘 생성 설정
build_android_common.sh          ── Android 빌드 공통 함수 (버전 동기화, signing 파일 스테이징)
build_android_release.sh         ── release APK/AAB 빌드
build_test_apk.sh                ── 빠른 로컬 테스트 빌드

.github/workflows/
  build-apk.yml                    ── Android APK/AAB CI 빌드 + GitHub Release
android/
  app/src/main/kotlin/com/fentanest/mysafetyreport/
    MainActivity.kt                ── FlutterFragmentActivity, MethodChannel handler, intent 라우팅,
                                     AndroidX enableEdgeToEdge, SharedPreferences 손상 마이그레이션
    ServerContract.kt              ── Client 모드 서버 API/WS 경로, 헤더, 이벤트 타입 단일 소스
    NotificationService.kt         ── NotificationListenerService — SPP 신고번호 추출 →
                                     Client: ServerContract 기준 /crawl/enqueue / Standalone: 큐 + 감지 알림
    WsService.kt                   ── Client 모드 Foreground Service — ServerContract 기준 WebSocket 유지
    SyncForegroundService.kt       ── Standalone 동기화 진행 중 프로세스 보호 FGS
build_test_apk.sh                 ── 빠른 로컬 APK 테스트 스크립트
build_android_common.sh           ── 버전/signer 공통 헬퍼
build_android_release.sh          ── build-apk.yml 과 동일한 Docker 기반 로컬 release APK/AAB 빌드

lib/
  main.dart                          ── 앱 lifecycle, MaterialApp 모드별 테마, 변경 카드 시트,
                                       하단 탭 라우팅(대시보드/신고내역/신고관리/통계/알림/파일/동기화)
  models/
    app_mode.dart                    ── AppMode enum + fromString
    duplicate_group.dart             ── 중복 신고 그룹/멤버 모델 + 상태/대표건 모드 라벨
    editor_schema.dart               ── 모바일/서버 공용 데이터 수정 필드 순서/예시 문구 모델
    report.dart                      ── Report 데이터 모델 (서버 컬럼명 한국어 그대로)
    report_map.dart                  ── 신고 지도 payload / missing address / 백필 진행률 모델
    file_item.dart                   ── 파일 브라우저 항목
    notification_item.dart           ── 알림 히스토리 항목
    rating_batch_result.dart         ── 별점 배치 결과 / 개별 신고 결과 모델
    agency_stats.dart                ── 통계 데이터 모델
    sunwi.dart                       ── 신고현황 payload / 대분류 / 소분류 / 순위 항목 모델
  providers/
    report_provider.dart             ── 신고/요약/필터 (`&`/`,` 검색, 상태/별점 다중선택, 위반법규 단일선택 + `없음` sentinel), recentAnswerReports 재계산, 자동 sync/지오코딩 재시도 트리거 (init/resume/refresh), 데모 모드 상태
    notification_history_provider.dart ── 알림 히스토리 + 알림 탭 서브탭 인덱스 상태
  services/
    api_service.dart                 ── Client 모드 HTTP 클라이언트 (ServerContract 기반 URI/헤더 생성)
    duplicate_projection_service.dart ── Standalone 중복군 계산/대표건 projection/중복 상태 갱신
    geocode_utils.dart               ── 주소 정규화 + geocode payload 헬퍼 (로컬 저장/백필 공용)
    local_db_service.dart            ── Standalone SQLite (서버와 동일 한국어 컬럼, Play review demo seed 포함)
    local_geocode_service.dart       ── Standalone 지도 좌표 백필 + queued 상태/자동 재개
    network_retry_config.dart        ── 모바일 공용 재시도 횟수/기본 대기 상수 (`5회`)
    rating_service.dart              ── Client/Standalone 공통 별점 배치 처리 서비스
    server_contract.dart             ── Client 모드 서버 API/WS 경로, 헤더, URI 빌더 단일 소스
    sync_engine.dart                 ── 동기화 엔진 + ChangeType 상수 + FGS ref counting
    standalone_auth_service.dart     ── 안전신문고 로그인 (RSA + OAuth2 + 자동 재로그인)
    standalone_api_service.dart      ── 안전신문고 직접 API 호출 (재시도/토큰만료 처리, 만족도 POST 포함)
    standalone_parser.dart           ── API JSON → Report 파싱 (CRLF 정규화 포함)
    standalone_auto_sync_service.dart ── 알림 큐 drain (개별 fetch + 1회 증분 fallback)
    permission_service.dart          ── 권한 체크, WsService 토글
    sunwi_service.dart               ── Standalone 전국 신고현황 수집 + sunwi CSV 생성
    repositories/editor_repository.dart ── Client/Standalone 데이터 수정 저장소 추상화
  screens/
    setup_screen.dart                ── 초기 모드 선택 + 로그인/서버 설정 + demo/demo(휴대폰 공란 허용) 데모 진입
    dashboard_screen.dart            ── 처리 요약, recentAnswerReports 기반 최근 답변 5건+더보기,
                                       감시 목록 요약, 대시보드 하단 임베드 신고현황
    report_management_screen.dart    ── 하단 `신고관리` 탭 셸 (감시 목록 / 중복 신고 / 데이터 수정 서브탭)
    data_editor_screen.dart          ── 모바일 데이터 수정 패널 + 수정 바텀시트
    duplicate_management_screen.dart ── Client/Standalone 겸용 중복 신고 관리 패널
    report_list_screen.dart          ── 4탭 (교통/주정차/기타/중복차량) + 통계/검색에서 넘어온 활성 필터 Chip 표시 + 현재 탭 건수/검색 결과 건수 배지
    report_map_screen.dart           ── Client/Standalone 공통 신고 지도 + 백필 진행률 카드 + 미변환 주소 시트
    statistics_screen.dart           ── 연도×카테고리×유형 통계, 위반법규 필터, 행 탭 시 신고리스트 상세검색 기반 drilldown
    sunwi_screen.dart                ── 신고현황 화면 + 재사용 가능한 `SunwiSection`
                                       (Client 서버 payload / Standalone 직접 수집, 3시간 TTL,
                                        대시보드 임베드 / 5초 자동 페이지 전환)
    notifications_screen.dart        ── 알림 히스토리 (크롤링/신고결과/별점 주기 3탭,
                                       duplicate 변경 상세 시트 포함)
    file_browser_screen.dart         ── 로컬/서버 파일 브라우저 + standalone 하위 폴더 탐색 + share_plus fallback
    crawl_screen.dart                ── Standalone 동기화 / Client 크롤링 (모드 분기, 데모 모드 동기화 비활성화)
    settings_screen.dart             ── 설정 (모드별 카드 분기 + 버그 제보 버튼 + 공식 출처/비공식 고지)
    permission_screen.dart           ── 권한 가이드
    search_screen.dart               ── 신고번호/차량번호 검색
    filtered_list_screen.dart        ── 필터 적용된 신고 리스트
    recent_answers_screen.dart       ── 최근 3일 답변 전체 화면 (summary fallback 대신 실제 카테고리 목록 재계산 결과 사용)
    watchlist_screen.dart            ── 감시목록 + 서버/다중선택 추가 안내
  widgets/
    report_detail_sheet.dart         ── 신고 상세 시트 + 카테고리 보존 필드 링크 + 인라인/전체화면 동영상 + 공식 출처 링크/비공식 고지
    report_list_card.dart            ── 신고 카드 공용 UI (`report_list`/`search`/`filtered_list` 공유)
    selection_action_bar.dart        ── 다중 선택 액션 바 (복사/크롤링/감시/별점 주기, batch 결과 비차단 알림 처리)
    search_filter_sheet.dart         ── 검색 필터 시트 (처리상태/별점 다중선택, 위반법규 데이터 기반 단일선택 + `없음`, 초록 `v`, `&`/`,` 안내)
    duplicate_group_detail_sheet.dart ── 중복군/child 상세 바텀시트
```

---

## Client 서버 계약 단일 소스

Client 모드 서버 경로와 이벤트 문자열은 Flutter/Dart 와 Android/Kotlin 에서 각각 한 곳에 모아둔다.

- Dart: `lib/services/server_contract.dart`
  - `/api/v1` prefix, `X-API-Key`, `/ws/events`, `api_key`
  - `summary`, `reports/{category}`, `stats`, `watchlist`, `crawl/*`, `settings/db`, `rating/start`, `files/download`, `server/version`, `sunwi/*`
  - `apiUri()`, `apiHeaders()`, `wsEventsUri()` 로 URI/헤더 구성
- Kotlin: `android/app/src/main/kotlin/com/fentanest/mysafetyreport/ServerContract.kt`
  - `API_PREFIX`, `API_KEY_HEADER`, `WS_EVENTS_PATH`, `WS_API_KEY_QUERY`
  - `EVENT_CONNECTED`, `EVENT_PING`, `EVENT_CRAWL_STARTED`, `EVENT_CRAWL_FINISHED`, `EVENT_CRAWL_CHANGES`
  - `CRAWL_ENQUEUE_PATH`, `apiUrl()`, `wsEventsUrl()`

원칙:
- Client 모드 관련 문자열을 화면/서비스에 직접 하드코딩하지 않는다.
- 서버 경로를 바꿀 때는 Dart/Kotlin 계약 파일부터 수정하고, 그 다음 호출부를 따라간다.
- 서버 리팩토링이 내부 구조만 바꾸는 경우에도, 모바일 Client 모드는 위 계약이 유지되는지 먼저 확인한다.

## Standalone 중복 projection

- Standalone 모드는 서버의 `duplicate_group_service.py` 를 그대로 공유하지 못하므로,
  `lib/services/duplicate_projection_service.dart` 에서 로컬 SQLite 기준 중복군 계산을 별도로 유지한다.
- source of truth 는 `report_raw.raw_content` 이다.
  - `raw_content` normalize → payload hash
  - 같은 hash 가 2건 이상이면 중복군 후보
- 중복 상태는 세 가지다.
  - `review_required`
  - `confirmed_duplicate`
  - `not_duplicate`
- 대표건 모드는 두 가지다.
  - `auto`: refresh 때마다 우선순위로 재선정
  - `manual`: 사용자가 고른 대표건 유지
- 모바일 중복 신고 관리 패널에서는 child를 직접 고르면 대표건 모드를 즉시 `manual` 로 전환한다.
  서버 저장 로직도 동일하게 auto 추천값과 다른 child를 저장하려는 경우 `manual` 로 승격시킨다.
- 로컬 projection 규칙:
  - `confirmed_duplicate` 만 canonical collapse 대상
  - `review_required` 와 `not_duplicate` 는 child 전체 유지
- `LocalDbService` 의 요약/목록/검색/통계는 `useRepresentativeRecords` 플래그를 받아
  raw 또는 canonical projection 을 선택한다.

## 설정 기본값 / 재시도 정책

- 모바일 공용 재시도 횟수는 `lib/services/network_retry_config.dart` 의 `mobileMaxRetryAttempts = 5` 가 단일 소스다.
- 다음 경로가 이 상수를 공유한다.
  - `ApiService`
  - `StandaloneApiService`
  - `StandaloneAuthService`
  - `SetupScreen` 서버 연결 테스트
  - `FileBrowserScreen` 다운로드
- 설정 기본값:
  - `auto_export_sheet = false`
  - `use_representative_records = true`

## Android 15 / Play Console wider-screen 메모

- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `WindowCompat.setDecorFitsSystemWindows(window, false)` 를 `super.onCreate()` 전에 호출해 edge-to-edge 인셋만 연다.
  - 그 이후에는 `WindowInsetsControllerCompat` 로 status/navigation icon appearance 만 조정한다.
  - Android 15+ 대응이라고 해서 `setStatusBarColor()`, `setNavigationBarColor()` 같은 직접 호출을 앱 코드에 다시 추가하지 않는다.
- `android/app/proguard-rules.pro`
  - release 에서는 `Window.setStatusBarColor()`, `setNavigationBarColor()`, `setNavigationBarDividerColor()` 호출을 R8 에서 제거한다.
  - Flutter embedding / 라이브러리 정적 참조 때문에 Play Console wider-screen 권장사항 2번이 재발하지 않도록 유지하는 규칙이다.
- `lib/main.dart`
  - 앱 시작 시 `SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)` 를 적용한다.
  - `AppBarTheme.systemOverlayStyle` 는 아이콘 밝기 위주로만 주고 `statusBarColor` 는 실어 보내지 않는 쪽을 유지한다.
- 2026-05-20 release AAB 재점검 결과:
  - 앱 리소스/테마 쪽 `windowLayoutInDisplayCutoutMode` 문자열은 남지 않았다.
  - `enableEdgeToEdge()` 제거 후 AndroidX `EdgeToEdgeApi23/26/29` 경로의
    `setStatusBarColor`, `setNavigationBarColor` 참조는 release `classes.dex` 에서 빠졌다.
  - release R8 규칙까지 적용한 뒤에는 `setStatusBarColor`, `setNavigationBarColor`,
    `setNavigationBarDividerColor`, `SHORT_EDGES` 가 raw dex 문자열과 `dexdump` 기준 모두 매치되지 않았다.
  - Flutter engine enum 문자열로 `SystemUiMode.immersiveSticky` 는 남을 수 있지만,
    현재 Play Console 이 지목한 deprecated API / cutout 파라미터 목록에는 포함되지 않는다.
- 해석:
  - 앱 코드에서 줄일 수 있는 Android 15 edge-to-edge / wider-screen 대응은 먼저 정리한다.
  - 그 뒤에도 Play Console 권장조치 2번이 남으면, 먼저 실제 업로드 AAB 기준으로
    `dexdump` / raw strings / manifest 를 재점검하고 나서 upstream 이슈를 본다.
  - 특히 `FlutterFragmentActivity` 와 Flutter platform overlay bridge 가 release 산출물에 어떤 심볼을 남기는지
    AAB/APK 빌드 후 `dexdump` 로 확인하는 편이 빠르다.

## 재사용 패널 구조

- `WatchlistScreen` 은 실제 본문을 `WatchlistPanel` 로 분리했다.
- `SunwiScreen` 은 실제 본문을 `SunwiSection` 으로 분리했다.
- `SunwiSection(embedded: true)` 는 대시보드 안에 들어가므로 자체 스크롤 컨테이너를 만들지 않고
  일반 children 묶음만 렌더해야 한다. 독립 화면일 때만 `RefreshIndicator + ListView` 를 사용한다.
- `ReportManagementScreen` 은 하단 네비게이션 탭 셸이고,
  실제 중복 관리는 `DuplicateManagementScreen`, 감시 목록은 `WatchlistPanel`,
  데이터 수정은 `DataEditorPanel` 을 재사용한다.
- 목적:
  - 추후 대시보드/관리 탭 안으로 같은 UI 를 재배치할 때 화면 전체를 복제하지 않기 위함

## 하단 탭 구조

- 현재 하단 탭 순서:
  - `대시보드`
  - `신고내역`
  - `신고관리`
  - `통계`
  - `알림`
  - `파일`
  - `동기화`
- `신고현황`은 더 이상 독립 하단 탭이 아니고, 대시보드 최하단 `SunwiSection(embedded: true)` 로 노출된다.
- 감시 목록 `관리`/`더 보기` 동선은 별도 전체화면 `WatchlistScreen` 이 아니라
  `신고관리 > 감시 목록` 탭으로 연결한다.
- `신고관리`의 세 번째 하위 탭은 `데이터 수정`이며,
  Client 모드는 서버 editor API를, Standalone은 로컬 SQLite 수정 경로를 사용한다.

## 중복 변경 알림 흐름

- 서버/Standalone 중복군 재계산에서 `notification_kind=duplicate` 변경이 나오면:
  - `sync_engine.dart` / `standalone_auto_sync_service.dart` 가 pending changes 에 합친다.
  - `NotificationHistoryProvider` 가 신고 결과 탭 히스토리로 적재한다.
  - `MainActivity` / `WsService` 는 Android 알림 intent 에 `payload_json` 을 함께 싣는다.
- 사용자가 푸시나 앱 내 알림을 눌렀을 때:
  - `main.dart` 가 `payload_json` 을 읽어
  - `duplicate_group_detail_sheet.dart` 로 바로 상세를 연다.
- 일반 신고 변경과 중복군 변경은 같은 신고 결과 탭을 공유하지만,
  `NotificationItemKind.duplicate` 로 구분해 아이콘/상세 시트를 다르게 처리한다.
- 일반 신고 결과(`notification_kind != duplicate`) 읽음 상태 규칙:
  - `NotificationHistoryProvider` 는 `신고번호`를 trim + upper-case 한 값으로 읽음 상태를 공유한다.
  - 푸시 알림, foreground SnackBar, `pending_crawl_changes` 카드 시트, `신고 결과` 탭이
    같은 `report_detail` 을 열면 같은 신고번호의 일반 알림은 모두 읽음 처리한다.
  - 중복군 알림은 `duplicate_group_detail_sheet` 를 쓰므로 이 신고번호 공유 읽음 규칙에 포함하지 않는다.

## Client 중복 신고 API 호환성

- Client 서버가 아직 `/api/v1/duplicates/groups` 를 제공하지 않는 구버전일 수 있다.
- 이 경우 모바일은 `404`를 치명 에러로 취급하지 않고,
  `DuplicateManagementScreen` 에서 “서버가 중복 신고 관리 API를 아직 지원하지 않습니다.” 안내와 빈 상태를 보여준다.
- Standalone 모드는 HTTP가 아니라 로컬 SQLite projection 을 읽으므로 같은 `404` 증상은 발생하지 않는다.

---

## 핵심 흐름

### 1. 앱 부팅

```
MainActivity.onCreate
  ├─ cleanupCorruptedPrefs()         ── 손상된 v1 큐 (LIST_PREFIX+JSON) 데이터 마이그레이션
  ├─ super.onCreate()                ── Flutter 엔진 시작
  ├─ enableEdgeToEdge()              ── AndroidX 공식 edge-to-edge bootstrap
  └─ handleNavIntent(intent)         ── 알림 탭으로 실행됐으면 nav_tab/event_type 추출

Flutter main()
  └─ MultiProvider
       ├─ ReportProvider..init()
       │    ├─ SharedPreferences 읽기 (5초 timeout, 손상 시 빈 상태로 진행)
       │    ├─ SyncEngine.changesEmitted 구독 (nonce 갱신 → main.dart 카드 시트)
       │    └─ if standalone → fire-and-forget:
       │         ├─ refreshAll()             ── 즉시 DB 데이터 표시
       │         └─ _drainAndRefresh()       ── 큐 drain + 후속 refresh
       └─ NotificationHistoryProvider..load()
```

### 2. 알림 감지 → 동기화 (모드 분기)

```
Kotlin NotificationService.onNotificationPosted(sbn)
  └─ if package = kr.go.safepeople | com.kakao.talk → SPP 신고번호 추출
       └─ sendEnqueue(reportNumber)
            ├─ Client  → POST /api/v1/crawl/enqueue + "📡 개별 크롤링 지시 중" 알림
            │           (서버가 처리 후 WS crawl_changes → WsService.showCrawlChangesNotif)
            └─ Standalone → handleStandaloneDetection
                              ├─ appendPendingReport (CSV 형식 큐)
                              └─ "📬 신규 신고 감지" heads-up 알림 (탭 시 nav_tab=6)
```

감지 알림 탭 → MainActivity.onNewIntent → handleNavIntent → 500ms 지연 후 MethodChannel `navigateToTab` →  
Flutter `_handleNativeCall` → 동기화 탭 이동 + (Standalone) `checkAutoSyncOnResume()` → `_drainAndRefresh()`.
단, `standaloneDemoMode=true` 이면 resume 시 refreshAll 만 수행하고 실제 drain/sync 는 생략.

### 3. Standalone drainIfPending (`StandaloneAutoSyncService`)

큐 영속성 보장을 위해 **항목당 처리 → 결정 후 제거** 방식:

```
while (queue not empty):
  spp = queue.first
  ok = _tryFetchSingle(spp)            ── DB 조회 + 상세 API + upsert
  if !ok and !didIncremental:
    didIncremental = true (drain 당 1회만)
    SyncEngine.start(fullSync: false)  ── 증분 sync fallback
    ok = _tryFetchSingle(spp)          ── 증분 후 재시도
  _removeFromQueue(spp)                ── 성공/포기 무관 제거 (3회 retry 안 함)

→ FGS acquireFgs("개별 동기화 진행 중") wrapped (ref counting)
→ 종료 시 emitChanges(_singleFetchChanges) + emitDone
```

**앱 죽임 → 다음 launch 자동 재시도 보장**: 처리 도중 앱이 죽으면 항목이 큐에 남아 있어 다음 init drain 이 처리.  
**과거 버그**: drain 진입 즉시 큐를 비웠던 옛 코드는 처리 도중 죽으면 항목 영구 손실 → 현재 per-item 제거로 해결.

### 4. 변경사항 emit (SyncEngine)

```
SyncEngine.emitChanges(List<Map>)
  ├─ pending_crawl_changes SharedPref 누적 (main.dart 가 카드 시트로 표시)
  ├─ 각 신고에 대해 MethodChannel showNotification (heads-up):
  │    ├─ ChangeType.newReport         → "🆕 신규 신고"
  │    ├─ ChangeType.statusChanged     → "🔄 처리 변경"
  │    └─ ChangeType.individualConfirm → "✅ 개별 동기화"
  └─ changesEmittedController.add(null) → ReportProvider nonce++ → main.dart 트리거
```

`ChangeType` (sync_engine.dart) 가 모든 식별자의 single source of truth.  
`reportToChangeMap(report, changeType)` 가 표준 Map 형식 생성.

### 5. 다중 선택 별점 주기

```
ReportListScreen
  └─ SelectionActionBar
       └─ 별점 주기 버튼
            ├─ 1~5점 다이얼로그
            ├─ RatingService.ineligibleReason() 기준 선별
            │    └─ 참여 완료 / 참여 불가 / 답변 대기 / 취하 / 처리중 / 진행 / 진행중 자동 스킵
            └─ ReportProvider.submitRatings()
                 ├─ Client(server)
                 │    ├─ POST /api/v1/rating/start (API 키 인증 별점 작업 요청)
                 │    ├─ /api/v1/files/download?path=logs/current_rating.log 폴링
                 │    └─ 성공/스킵/실패를 RatingBatchResult 로 정리
                 └─ Standalone
                      ├─ public 만족도 score API로 기참여 여부 확인
                      ├─ POST /api/v1/portal/statistics/satisfactionstatistics 직접 전송
                      └─ LocalDbService.updateReportRatingByNumber() 로
                         만족도조사여부/별점/별점사유 즉시 반영

완료 후:
  ├─ NotificationHistoryProvider.addRatingBatchResult()
  ├─ MethodChannel showNotification(nav_tab=4, nav_subtab=2)
  └─ NotificationsScreen 의 "별점 주기" 탭에서 상세 카드 시트 표시
```

`RatingService` 는 Standalone 뿐 아니라 Client 모드에서도 `SyncForegroundService`
를 재사용한다. 별점 작업/로그 추적이 끝날 때까지 앱 프로세스가 쉽게 정리되지 않도록
동기화와 같은 보호 경로를 탄다.
UI 레벨에서는 `SelectionActionBar._rate()` 가 `_busy` 전체 잠금을 걸지 않고
fire-and-forget 으로 시작한다. 사용자는 즉시 선택 모드에서 빠져나오고,
완료 결과만 알림/히스토리/SnackBar 로 확인한다.

### 6. 최근 답변 / 카테고리 라우팅

- `DashboardStats.recentAnswers` 는 가벼운 요약용 fallback 이다. 대시보드와
  `RecentAnswersScreen` 은 가능하면 `ReportProvider.recentAnswerReports` 를 사용한다.
- Client 모드 `fetchSummary()` 는 서버 `/summary` 가 `exclude_withdraw=true` 를 함께 보내면
  `withdrawCount=0`, recent answers/watchlist 취하 제거를 한 번 더 적용해 서버/앱 배포 순서가 엇갈려도 화면 기준을 유지한다.
- `ReportProvider.ensureCategoryReportsLoaded()` 는 traffic / parking / other 원본 목록을
  한 번 확보하고, `recentAnswerReports` 는 그 실제 목록에서 최근 3일 답변을 다시 계산한다.
  그래서 summary 쿼리 한도에 잘리지 않고 카테고리도 유지된다.
- `recentAnswerReports` 의 최종 정렬 기준은 서버 대시보드와 맞춰 `synced_at DESC`,
  fallback `답변일 DESC`, `신고번호 DESC` 이다.
  `답변일`만 보면 같은 날 여러 건이 섞일 수 있으므로, `Report` 모델이 `syncedAt` 을
  실제로 보존하고 있어야 한다.
- `ReportProvider.findCategory(report)` 는 `Report.category` 를 우선 사용하고, 비어 있으면
  로드된 카테고리 목록에서 다시 찾는다.
- `report_detail_sheet.dart` 의 차량번호 / 위반장소 / 위반법규 / 담당자 링크는
  `ensureCategoryReportsLoaded()` 후에도 카테고리를 못 찾으면 이동을 막고 SnackBar 로 종료한다.
  교통 탭(0번)으로 조용히 기본 이동시키지 않는다.
- `ApiService.getReports(category)` 는 서버 응답에 `category` 가 비어 와도
  `traffic` / `parking` / `other` 를 보강해서 넣는다.
- `rating_batch_result.dart` 의 히스토리 직렬화도 `category` 를 함께 저장한다.
  알림/별점 결과 화면에서 상세 시트를 다시 열어도 원래 신고 탭으로 돌아갈 수 있어야 한다.

---

## Standalone 인증 아키텍처

`lib/services/standalone_auth_service.dart`

### 로그인 흐름 (`dart:io HttpClient` 로 쿠키 자동 관리)

```
1. GET /api/v1/common/rsa/getPublicKey → RSAModulus + RSAExponent (hex)
   ↳ 서버가 Set-Cookie: JSESSIONID=xxx, HttpClient 자동 저장
2. password (UTF-8 bytes) → PKCS1 v1.5 RSA 암호화 (pointycastle) → hex 문자열 (512자)
3. POST /oauth/token (form-urlencoded)
   ↳ JSESSIONID 자동 전달 (서버가 RSA 키를 세션에 바인딩)
   ↳ client_id=web, grant_type=password, loginType=1, username, password(hex)
   → { access_token: "eyJ...", expires_in: 3599 }
```

**왜 `dart:io HttpClient` 인가**: `package:http` 의 정적 메서드는 매 호출마다 별도 클라이언트 → 쿠키 공유 안 됨. `HttpClient` 인스턴스 하나로 쿠키 자동 관리되므로 JSESSIONID 수동 추출 불필요.

### Play review 데모 모드

- SetupScreen / SettingsScreen 재로그인 다이얼로그에서
  `username=demo`, `password=demo` 입력 후 휴대폰번호를 비우거나 `demo`를 입력하면 진입
- `LocalDbService.seedPlayReviewDemo()` 가 아래 3건을 로컬 DB에 시드:
  - `SPP-2604-2344496` (traffic, 별점 5, 별점사유 있음)
  - `SPP-2604-0419411` (parking, 별점 5)
  - `SPP-2604-2344422` (other)
- `ReportProvider.isStandaloneDemo` true:
  - keep-alive 타이머 시작 안 함
  - pending queue drain, 실제 sync, 자동 재로그인 진입 안 함
  - crawl/sync 화면에서 동기화 버튼 비활성화 + 안내 카드 표시
- Play Console review credentials 에는 영어로 `Standalone mode -> username demo, password demo, phone blank allowed` 로 기재

### 토큰 만료 + 자동 재로그인

- 만료 5분 전부터 무효 판단 → `tryAutoRelogin()` 호출
- `flutter_secure_storage` (Android Keystore 기반) 에 비밀번호 저장
- `StandaloneApiService._getWithRetry()`: 401 → 자동 재로그인 후 1회 재시도
- 실패 시 `TokenExpiredException` → UI 가 수동 재로그인 다이얼로그

### 자격증명 저장

| 항목 | 저장소 | 키 |
|------|--------|-----|
| access_token | SharedPreferences | `standaloneToken` |
| 만료 시각 (ms) | SharedPreferences | `standaloneTokenExpiresAt` |
| 비밀번호 | FlutterSecureStorage | `standalone_password` |
| 아이디 | SharedPreferences | `standaloneUsername` |

---

## SQLite 스키마 (Standalone)

`lib/services/local_db_service.dart` — `standalone_reports.db`, version 8.

서버 DB 와 컬럼명 동일 (한국어). mobile-only 추가: `category`, `entry_value`, `raw_content`, `synced_at`.
2026-05-06부터 raw payload 의 정본은 `report_raw` 사이드카 테이블에 둔다.
2026-05-07부터 중복군 hash는 서버와 동일한 SHA-256 기준을 사용하고, version 7부터 `duplicate_group.apply_globally` 컬럼을 가진다.
version 8 부터 보완요청 마지막 round 요약 4컬럼(`보완횟수`, `보완_미응답`, `보완_요청_내용`, `보완_신고자_의견`) 이 `reports` 테이블에 들어간다. 잠시 존재했던 `report_supplement_history` 다회차 테이블은 `_addSupplementColumns()` 마이그레이션에서 DROP 처리된다.

```sql
CREATE TABLE reports (
  ID TEXT PRIMARY KEY, 상태 TEXT, 신고번호 TEXT, 신고명 TEXT, 신고일 TEXT,
  만족도조사여부 TEXT, 감시목록 TEXT DEFAULT 'N', 처리상태 TEXT, 차량번호 TEXT,
  위반법규 TEXT, 범칙금_과태료 TEXT, 벌점 TEXT, 처리기관 TEXT, 담당자 TEXT,
  답변일 TEXT, 발생일자 TEXT, 발생시각 TEXT, 위반장소 TEXT,
  종결여부 TEXT DEFAULT 'N', 신고내용 TEXT, 처리내용 TEXT, 지도 TEXT,
  첨부사진 TEXT, 첨부파일 TEXT,
  category TEXT, entry_value TEXT DEFAULT '', raw_content TEXT DEFAULT '',
  synced_at INTEGER,
  보완횟수 INTEGER DEFAULT 0,
  보완_미응답 TEXT DEFAULT 'N',
  보완_요청_내용 TEXT DEFAULT '',
  보완_신고자_의견 TEXT DEFAULT ''
);
CREATE TABLE report_raw (
  ID TEXT PRIMARY KEY,
  raw_content TEXT NOT NULL DEFAULT '',
  raw_type TEXT NOT NULL DEFAULT '',
  saved_at INTEGER
);
CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT);
```

- `reports.synced_at`
  - Unix epoch milliseconds
  - "이 신고 row 의 추적 대상 필드가 마지막으로 실제 반영된 시각"
  - 동일 내용 재동기화에서는 유지, 실제 처리결과/답변 payload 변경 시에만 갱신
  - `Report.fromJson`, local row → `Report`, 알림 extraData 직렬화 모두 이 값을 잃지 않아야
    최근 답변 / 알림 상세 정렬이 서버와 같은 기준으로 유지된다.
- `reports.raw_content`
  - 레거시 호환용 컬럼으로 남아 있지만 신규 데이터의 payload 정본은 `report_raw` 가 담당
- `reports.보완횟수 / 보완_미응답 / 보완_요청_내용 / 보완_신고자_의견`
  - 보완요청 마지막 round 1세트만 보존. 다회차 이력 전체는 저장하지 않는다.
  - `보완_요청_내용` 본문 prefix 에 `"보완 요청자: <name> (<phone>) · 요청 일시: ... · 완료 일시: ..."` 가 함께 들어가 마지막 답변자와 다를 수 있는 보완 요청자를 텍스트로 명시한다.
  - Standalone 은 `standalone_parser.summarizeLastSupplementFromJson()` 가 안전신문고 API 응답 `SPLMNT_*` 필드로 같은 4 컬럼을 채운다.
  - Client 모드는 서버 응답 `보완횟수 / 보완_미응답 / 보완_요청_내용 / 보완_신고자_의견` 을 그대로 받아 `Report.fromJson` 에서 매핑한다.
- `importFromServerDb()`
  - `mysafetymerge_*` 뿐 아니라 `mysafety_entry_value`, `mysafety_raw_content`, `mysafety_sync_meta`, `mysafety_duplicate_group`, `mysafety_duplicate_member` 를 함께 읽는다
  - 서버 `synced_at` 가 있으면 그대로 복원하고, 없을 때만 import 시점 `now` 를 fallback 사용
  - 서버 duplicate group/member 테이블이 이미 있으면 import 직후 재계산으로 덮어쓰지 않고 exact copy 를 유지한다
  - 서버 `last_sync`, `watchlist`, 기타 sync meta key/value 도 함께 복원한다
  - 단, `map_backfill_state` 같은 서버측 지도 백필 런타임 상태는 그대로 들고 오지 않는다. standalone 에서는 import/restore 뒤 `refreshAll()` → `LocalGeocodeService.ensureMapBackfillStartedFromStoredKey()` 흐름으로 다시 계산한다.
- `LocalGeocodeService`
  - 진행률 상태는 `config_required/config_warning/queued/running/error/completed`
  - `SyncEngine.isRunning` 또는 `StandaloneAutoSyncService.isRunning` 이면 백필을 즉시 돌리지 않고 `queued` 로 남긴다. standalone 은 서버와 달리 self-lock보다는 sqflite 단일 큐 포화가 주요 리스크다.
  - queued/pending/error 상태의 재시도는 지도 첫 진입뿐 아니라 `ReportProvider.refreshAll()`, setup import 적용 직후, standalone sync 완료 직후에도 자동으로 다시 건다.

### 주요 쿼리 함수
- `computeSummary(excludeWithdraw, normalizePolice)` — 대시보드 요약
- `excludeWithdraw=true` 면 summary/원형 그래프 기준 `withdrawCount=0` 으로 내려간다. 실제 로컬 원본 취하 개수는 `withdrawRawCount` 로 별도 보존한다.
- 최근 답변 정렬은 `synced_at DESC`, 동순위 `신고번호 DESC`
  - `synced_at` 없는 과거 row 는 `답변일 DESC`, `신고번호 DESC` fallback
- `computeStats(year, law, ...)` — 통계 화면 데이터
- `getDuplicateVehicleReports(...)` — 차량별 그룹화 (서버 `get_duplicate_records` 동일 정렬: `max(신고번호) DESC, 차량번호 ASC, 신고번호 DESC`)
- `getReportByNumber(reportNumber)` — 단건 fetch 용

---

## 신고리스트 상세검색

- `SearchFilterSheet`는 `report_list_screen.dart`와 `search_screen.dart`가 공용 사용.
- 실제 필터 적용은 `ReportProvider._applyFilter()`에서 처리하므로 **Client(server) 모드와 Standalone 모드에 동일하게 적용**된다.
- 신고 카드 렌더링은 `widgets/report_list_card.dart`로 공용화되어 `report_list_screen.dart`, `search_screen.dart`, `filtered_list_screen.dart`가 같은 카드 골격을 공유한다.
- `신고명`, `신고번호`, `차량번호`, `위반장소`, `처리기관`, `담당자`, `과태료/범칙금`, `별점사유`, `신고내용`, `처리내용`은 `&` = AND, `,` = OR 문법을 사용한다.
- `위반법규`는 자유입력이 아니라 로드된 신고 데이터에서 distinct 추출한 **단일선택 드롭다운**이다.
  - 빈 값 신고가 하나라도 있으면 내부 sentinel `kEmptyLawFilterValue = "__없음__"` 를 포함하고, UI에는 `없음`으로 표시한다.
  - `ReportProvider._applyFilter()`는 일반 법규는 exact match, sentinel 은 `r.law.trim().isEmpty` 로 처리한다.
- `처리상태`는 로드된 신고 목록에서 distinct 값을 추출해 다중선택 UI로 노출한다.
- `별점`은 `없음`, `1~5점` 다중선택 UI로 노출한다.
- 두 다중선택 UI 모두 선택된 항목 우측에 초록 `v`를 표시한다.
- `만족도 조사 여부`는 `참여 완료`, `참여 가능` 단일선택 드롭다운으로 노출한다. 서버 `data_table.html` 상세 검색에도 동일하게 추가되어 있다.
- `statistics_screen.dart`의 통계 행 탭은 별도 `FilteredListScreen`이 아니라 `ReportFilter`를 세팅한 뒤 `ReportListScreen(initialTabIndex: ...)`로 이동한다.
  - 기관/담당자/연도/위반법규 필터를 함께 넘기며, 통계의 `법규 없음`도 같은 sentinel 으로 전달한다.

---

## 신고현황 / 파일 브라우저

- `sunwi_screen.dart`는 `ReportProvider.bumpSunwiRefresh()` 신호를 받아도 즉시 재수집하지 않고, 모드별 메모리 캐시 기준 **마지막 수집 후 3시간이 지났을 때만** 재동기화한다.
- 사용자가 명시적으로 당겨서 새로고침하거나 상단 새로고침 버튼을 누른 경우에는 3시간 TTL을 무시하고 강제 재수집한다.
- `sunwi_screen.dart`의 대분류/소분류는 서버 대시보드와 동일하게 5초마다 자동 전환된다. 사용자가 좌우 버튼으로 직접 넘기면 타이머를 다시 시작한다.
- Standalone `sunwi` CSV는 `Documents/mysafetyreport/sunwi/` 또는 기기 제한 시 `Download/mysafetyreport/sunwi/`에 저장된다.
- `file_browser_screen.dart` standalone 모드는 루트 `mysafetyreport`뿐 아니라 그 하위 폴더도 탐색 가능해야 한다. `sunwi/`처럼 기능별 하위 폴더가 생겨도 파일 탭에서 바로 진입할 수 있어야 한다.

## 정부 정보 출처 / 비공식 고지

- Play Console 대응으로 **앱 안에서 정부 정보 원문 출처를 직접 열 수 있어야 한다**.
- 현재 공식 출처는 `https://www.safetyreport.go.kr/` 로 통일한다.
- 출처/비공식 고지는 아래 두 위치에 중복 노출한다.
  - `widgets/report_detail_sheet.dart`
    - `안전신문고 앱에서 보기` 버튼 바로 아래
  - `screens/settings_screen.dart`
    - `앱 정보` 카드 내부
- 고지 문구 핵심:
  - 이 앱은 안전신문고의 공식 앱이 아니며 정부기관을 대표하지 않는다.
  - 안전신문고 데이터를 사용자 편의용으로 조회/정리해 보여주는 비공식 도구다.
  - 원문 확인과 실제 민원 처리는 안전신문고 공식 서비스에서 진행해야 한다.

---

## SharedPreferences 키 (Kotlin ↔ Flutter 공유)

저장소: `FlutterSharedPreferences` (Android XML)

| 키 | 타입 | 용도 |
|----|------|------|
| `flutter.appMode` | String | "server" / "standalone" |
| `flutter.baseUrl` / `flutter.apiKey` | String | Client 모드 서버 |
| `flutter.standaloneUsername` | String | Standalone ID |
| `flutter.standalonePhoneNumber` | String | Standalone 휴대폰번호 (또는 demo) |
| `flutter.standaloneDemoMode` | bool | Play review 데모 모드 여부 |
| `flutter.standaloneToken` / `flutter.standaloneTokenExpiresAt` | String / int | OAuth 토큰 |
| `flutter.standalone_pending_reports` | **String (CSV)** | Standalone 큐 (아래 함정 주의) |
| `flutter.standalone_last_detected_at` | long | 디버그용 |
| `flutter.foreground_event` | String | WsService → 포그라운드 복귀 SnackBar |
| `flutter.pending_crawl_changes` | String (JSON) | 카드 시트 표시 대기 |
| `flutter.notifications_history` | String (JSON) | 알림 히스토리 (최대 200개) |
| `flutter.auto_enqueue_count` / `flutter.auto_enqueue_last_at` | int / long | Client 자동 enqueue 푸시 억제 |

### ⚠️ Flutter SharedPreferences 큐 형식 함정

**문제**: 초기 Kotlin 코드는 큐를 `LIST_PREFIX (VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu) + JSON 배열` 로 저장했는데, Flutter 의 `LegacySharedPreferencesPlugin` 은 `LIST_PREFIX` 가 붙은 값을 Java `ObjectInputStream` 으로 디코딩 시도 → JSON 데이터에서 `StreamCorruptedException` → `getAll()` 전체 실패 → **모든 prefs 읽기 실패 → 로그인 풀림**.

**해결**:
- Kotlin `appendPendingReport`: 큐를 **CSV 문자열** (LIST_PREFIX 없음) 로 저장 → Flutter 가 일반 String 으로 읽음, deserialize 시도 안 함.
- `MainActivity.cleanupCorruptedPrefs()`: super.onCreate 전에 v1 (LIST_PREFIX+JSON) 데이터를 CSV 로 마이그레이션 (Kotlin 에서는 JSON 파싱 가능).
- Flutter `StandaloneAutoSyncService.readPendingQueue()` / `_writeQueue()`: CSV split/join.

---

## Foreground Service 정책

### `WsService` (Client 모드)
- WebSocket URL 은 `ServerContract.wsEventsUrl(baseUrl, apiKey)` 로 생성
- 지수 백오프 재연결 (3→6→12→24→60초)
- START_STICKY (OS 가 죽여도 자동 재시작)
- `connected`, `ping`, `crawl_started`, `crawl_finished`, `crawl_changes` 이벤트는 `ServerContract` 상수 기준으로 처리
- crawl_started/finished/changes 이벤트 수신 → push 알림
- `crawl_changes` 의 일반 신고 payload는 서버가 `notification_kind=report`, `synced_at`,
  `category` 를 포함해 준다는 계약을 전제로 한다.
  WsService / pending changes / 알림 히스토리 / 상세 시트는 이 값을 그대로 유지해야 한다.

### `SyncForegroundService` (Standalone 모드)
- `SyncEngine.start()` 또는 `drainIfPending()` 실행 동안 가동
- `SyncEngine.acquireFgs / releaseFgs` 가 ref counting (drain → SyncEngine.start 중첩 안전)
- "🔄 동기화 진행 중" 알림 (LOW priority)
- START_NOT_STICKY (작업 끝나면 정지)
- swipe-away 방어 + OS kill 후순위 격상 (강제종료는 못 막음)

### 알림 채널

| 채널 ID | 중요도 | 용도 |
|---------|--------|------|
| `ws_service` | LOW | WsService 지속 알림 |
| `ws_push_v2` | HIGH | crawl_started/finished/changes heads-up |
| `enqueue_progress` | LOW | "📡 개별 크롤링 지시 중" 임시 |
| `standalone_detected_v2` | HIGH | "📬 신규 신고 감지" heads-up (탭 시 sync 트리거) |
| `sync_fgs` | LOW | "🔄 동기화 진행 중" Standalone FGS |
| `app_push_v2` | HIGH | Standalone 변경 알림 (Flutter → MethodChannel showNotification) |

---

## 자동 enqueue 알림 억제 로직 (Client 전용)

카카오톡 등 외부 알림 → `NotificationService.sendEnqueue()` 자동 트리거 시,
WsService 가 `crawl_started / crawl_finished` push 알림을 쌓는 게 지저분 → 억제.

1. `sendEnqueue` 호출 → `auto_enqueue_count++` + 타임스탬프 기록 + "📡 개별 크롤링 지시 중" ongoing 알림 표시
2. POST 완료/실패 시 finally 에서 ongoing 알림 소거
3. `WsService.showCrawlStartedNotif` / `showCrawlFinishedNotif`: `isAutoEnqueueActive()` true 면 return
4. `crawl_changes` (실제 결과) 는 억제 안 함 — 단, auto_enqueue 활성 세션이면 "🆕 개별 신규" / "🔄 개별 처리 변경" prefix 부착 (가독성)
5. `auto_enqueue_count > 0` 이어도 `auto_enqueue_last_at` 10분 초과 시 만료 (서버 미응답 대비)

---

## ChangeType 상수 (sync_engine.dart)

모든 변경 종류 식별자의 single source of truth — magic string 금지.

```dart
class ChangeType {
  static const newReport = '신규';            // DB 에 없던 ID
  static const statusChanged = '처리변경';     // 처리상태 변동
  static const individualConfirm = '개별확인'; // 알림 탭 단건 fetch + 변동 없음
}
```

사용처: `sync_engine.dart`, `standalone_auto_sync_service.dart`, `main.dart` (카드 시트), `notification_history_provider.dart` (히스토리 아이콘).

---

## 모드별 테마 (main.dart)

`MaterialApp` 을 `Consumer<ReportProvider>` 로 감싸 `appMode` 변화 시 시드 컬러 자동 전환:

| 모드 | Primary | Indicator |
|------|---------|-----------|
| Client | `#1A73E8` (구글 블루) | `#E3EEFF` |
| Standalone | `#1B873B` (머티리얼 그린) | `#DFF1E3` |

`colorScheme.copyWith(surface: white, ...)` 로 surface 계열은 흰색 강제 (Material 3 `fromSeed` 가 그린에서 파생하는 노란기 surface 톤 차단).

---

## 모드 전환 + DB 마이그레이션 (`settings_screen.dart`)

`_confirmModeReset()` 가 두 방향으로 분기:

### Standalone → Client
1. 현재 standalone DB 를 자동으로 `Documents/mysafetyreport/standalone_backup_<ts>.db` 로 복사 (사용자 추가 조작 없이 한 번의 확인만).
2. 백업 실패해도 모드 전환 자체는 진행 (사용자가 명시 요청).
3. `resetConfig()` → SetupScreen.

### Client → Standalone — 3-way 다이얼로그 (`_ChoiceTile`)
| 선택 | 동작 | pending_db_import 키 |
|------|------|----------------------|
| 서버 DB 받아 변환 | 현재 Client 자격증명으로 `/api/v1/settings/db` 다운로드 → Documents/mysafetyreport 에 저장 (★ reset 전에 — 자격증명 살아있을 때) | `convert:<path>` |
| 최신 백업 파일 사용 | Documents/Download/mysafetyreport 의 .db 중 가장 최근 modified 자동 발견 | `copy:<path>` |
| 처음부터 시작 | 빈 DB | (없음) |

선택 결과는 SharedPreferences 의 `pending_db_import` 키에 저장. SetupScreen 의 `_loginStandalone` 가 standalone 로그인 성공 직후 `_applyPendingDbImport()` 호출:
- `convert:<path>` → `LocalDbService.importFromServerDb(path)`
- `copy:<path>` → `LocalDbService.replaceFromBackup(path)`
- 적용 후 키 제거. 실패해도 로그인은 성공으로 처리 (SnackBar 만 안내).

### `LocalDbService.importFromServerDb(path)`
서버 DB 의 3개 merge 테이블 (`mysafetymerge_traffic` / `parking` / `other`) → 모바일 단일 `reports` 테이블 + `category` 컬럼 부여. `mysafety_entry_value`, `mysafety_raw_content`, `mysafety_sync_meta`, `mysafety_duplicate_group`, `mysafety_duplicate_member`도 함께 복원한다. `mysafety_watchlist` 는 `sync_meta('watchlist')` 와 `reports.감시목록`을 다시 맞춘다. duplicate group/member가 없는 구서버 DB만 마지막에 로컬 projection 재계산을 수행한다.

### `LocalDbService.replaceFromBackup(path)`
모바일 형식 백업 .db 를 그대로 덮어씀 (closeDb → File.copy → 다음 db getter 가 재오픈). 서버 DB 는 스키마 다르므로 이 메서드 사용 불가.

---

## errno=104 (connection reset) silent retry 매트릭스

안전신문고 / Client 서버는 가끔 connection reset 으로 응답을 끊음. 모든 주요 네트워크 호출에서 silent 3회 retry 로 사용자에게 노출되지 않게 흡수.

| 호출 | 위치 | retry 정책 |
|------|------|-----------|
| Standalone 일반 GET (목록/상세) | `StandaloneApiService._getWithRetry` | 3회 / 1초 sleep / 20s timeout / 401 시 자동 재로그인 + 1회 추가 |
| Standalone 로그인 Step 1 (RSA 키) | `StandaloneAuthService.login` | 3회 / `attempt`초 backoff / 15s timeout |
| Standalone 로그인 Step 3 (OAuth 토큰 POST) | `StandaloneAuthService.login` | 3회 / `attempt`초 backoff / 15s timeout |
| Client DB 다운로드 (서버→standalone 변환) | `ApiService.downloadDb` | 3회 / 1초 sleep / **2분** timeout (DB 가 MB 단위) |
| Client 일반 API (crawl/enqueue 등) | `ApiService` 메서드들 (`ServerContract` 경유) | retry 없음 (사용자 명시 요청 범위 외) |

catch 대상: `SocketException` (errno 104), `http.ClientException`, `TimeoutException`. 4xx/5xx HTTP 응답은 재시도 무의미 → 즉시 throw.

---

## refreshAll 직렬화 (Standalone)

```dart
if (_appMode == AppMode.standalone) {
  await fetchSummary();       // 순차 await
  await fetchTrafficReports();
  // ... (총 6개)
}
```

**왜 Future.wait 안 쓰나**: sqflite 는 단일 connection 으로 모든 op 를 직렬 처리. `Future.wait` 로 6개 동시 호출하면 큐만 가득 차서 `fetchSummary()` 의 5초 timeout 발동 ("DB 데드락 의심" 메시지). 실제 deadlock 아님 — 큐 포화. 순차 실행이 정답.

---

## Python ↔ Dart regex 함정 (CRLF)

| 언어 | `.` 가 매치 안 하는 줄바꿈 |
|------|-----------------------------|
| Python `re` | `\n` 만 |
| Dart `RegExp` | `\n`, `\r`, ` `, ` ` (ECMA-262) |

Traffic 신고 (`C_A_CONTENTS`) 가 CRLF 사용 → 서버 Python 코드를 그대로 포팅하면 Dart 에서 차량번호 regex 실패.

**해결**: `standalone_parser.dart` `parseJsonToReport()` 진입부에서:
```dart
final content = _normalizeNumbers(rawContent)
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n');
```

---

## 버전 관리

**단일 소스: `VERSION` 파일** (예: `1.0.6+8`)

- `build-apk.yml` CI: `sed` 로 `pubspec.yaml` 의 `version:` 줄 자동 교체
- Flutter 빌드: `--build-name` / `--build-number` 플래그
- 런타임 표시: `package_info_plus` (settings_screen.dart)

### 로컬 테스트 빌드 (`build_test_apk.sh`)
CI 와 동일한 Docker 이미지 (`ghcr.io/cirruslabs/flutter:stable`).

```bash
./build_test_apk.sh           # debug
./build_test_apk.sh --release # release (~/mysafetyreport-android/ 키스토어 필요)
```

### 로컬 정식 Android 릴리즈 빌드 (`build_android_release.sh`)
`build-apk.yml` 과 동일한 순서:
- `VERSION` 읽기
- `pubspec.yaml version:` 동기화
- Docker Flutter 이미지에서 `flutter build apk --release`
- 이어서 `flutter build appbundle --release`
- 산출물 복사:
  - `build/app/outputs/flutter-apk/mysafetyreport.apk`
  - `build/app/outputs/bundle/release/mysafetyreport.aab`

```bash
./build_android_release.sh
```

기본 키 경로:
- `~/mysafetyreport-android/key.properties`
- `~/mysafetyreport-android/upload-keystore.jks`

---

## 외부 참조

- **Client 모드 서버 프로젝트 (로컬)**: `~/projects/safetyreport`
- **사용자 가이드 (모바일)**: <https://hb.worklazy.net/mysafetyreport/>
- **라즈베리파이 서버 설정**: <https://hb.worklazy.net/raspberry-pi-mysafetyreport-setup/>
- **서버 GitHub**: <https://github.com/Fentanest/safetyreport>
- **모바일 GitHub**: <https://github.com/Fentanest/safetyreport-mobile>
- **버그 제보**: <https://github.com/Fentanest/safetyreport-mobile/issues>

---

## 서버 API 주요 엔드포인트 (Client 모드)

Client 모드 URI/헤더는 실제 코드에서 `lib/services/server_contract.dart` 와
`android/.../ServerContract.kt` 를 단일 source of truth 로 사용한다.

- `POST /api/v1/crawl/enqueue` — 단건 큐 등록 `{"report_number": "SPP-..."}`
- `POST /api/v1/crawl/start` — 크롤링 시작 (mode/type/queue_list)
- `GET  /api/v1/crawl/config` — 크롤링 설정
- `GET  /api/v1/crawl/status` — 크롤링 상태 폴링
- `GET  /version` / `GET /version/latest` — 버전 / 업데이트 체크
- `ws://<baseUrl>/ws/events` — 이벤트 스트림 (WsService 연결)
- `ws://<baseUrl>/crawl/ws/logs` — 실시간 로그 (CrawlScreen)

## 안전신문고 API 엔드포인트 (Standalone 모드)

`StandaloneApiService` (`lib/services/standalone_api_service.dart`)

- `GET https://www.safetyreport.go.kr/api/v1/common/rsa/getPublicKey` — RSA 공개키
- `POST https://www.safetyreport.go.kr/oauth/token` — OAuth2 토큰 발급
- `GET /api/v1/portal/mypage/mysafereport?startRowNum=&endRowNum=...` — 신고 목록
- `GET /api/v1/portal/mypage/mysafereport/{C_NO}` — 신고 상세

타임아웃: 20초 / 시도, 최대 3회 재시도. 401 → 자동 재로그인 후 1회 재시도.
