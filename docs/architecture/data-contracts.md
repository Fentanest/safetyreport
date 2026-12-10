# 데이터 계약·서버/DB·인증·집계 함정

> 이관 원본: 루트 `CLAUDE.md` (sha256 `32e8f475…9481`, 마지막 변경 커밋 `161b68dc`), 2026-09-24 분할.
> 본문은 원문을 **그대로** 옮겼다. 코드와 달라진 부분은 아래 "코드 대조 정정"에만 적고 원문은 고치지 않았다.
> 원본 전체 사본: [legacy-claude-reference.md](legacy-claude-reference.md) · 제목별 대응표: [README.md](README.md)

## 코드 대조 정정: 원본 JSON 사본 위치 (2026-10-25)

아래 과거 기록의 `Documents/mysafetyreport/raw_details`는 이제 쓰지 않는다. 모든 새 사본은
`getApplicationSupportDirectory()/raw_details/<ID>.json`에 저장한다(`AppStoragePaths.rawDetailsDirectory`).
Android 공용 저장소는 이전 설치본 파일 접근이 막힐 수 있다. 2026-11-07 파일 쓰기 A단계부터 파일 목록 진입 때 모듈이 접근 가능한 이전 Documents/Download 원본의 `.json.tmp` 중 정상 `.json`이 확인된 쌍만 정리한다. 읽을 수 없거나 최종본이 없거나 손상된 사본은 보존하며 이전 원본을 목록으로 노출하거나 옮기지 않는다. [파일 쓰기 규칙](file-storage.md)을 따른다.
DB `report_detail_raw`와 교환 형식은 그대로다. 사본은 같은 sanitize·들여쓰기 2칸 UTF-8 인코더로 만들며 파일 쓰기는 단일 저장 모듈을 사용하며 임시 파일 쓰기/rename 실패 시 이번 임시 파일을 정리하고 예외를 호출자에게 전달한다. 강제 종료 잔여물은 재진입 때 검증하여 처리한다.
`AppRoutes.openRawDetails`는 새 `FileManagerScreen(folder: FileFolder.raw)`를 연다. DB 원본에서 없는 파일만 다시 만들 수 있다. 앱 삭제 시 사본도 지워지므로 보관할 사본은 SAF로 내보낸다.

## 코드 대조 정정 (2026-09-24, base `c64be69a`)

대용량 SQL/페이지·revision 캐시, protocol 3, 키보드 사유 입력 및 공유 DB 저장의 현재 구조는 [bounded-reads.md](bounded-reads.md)를 우선한다. Client의 추가 서버 계약은 [client-read-handoff.md](client-read-handoff.md), 실행 증거/한계는 [검증 기록](../reviews/2026-10-03-runtime-validation.md)을 따른다.

| 원문 기술 | 현재 코드 | 근거 |
|---|---|---|
| SQLite `version 8`, 보완 요약 4컬럼 | **version 10**, 보완 컬럼 7개(`보완횟수`, `보완_미응답`, `보완_요청자`, `보완_요청일시`, `보완_완료일시`, `보완_요청_내용`, `보완_신고자_의견`) | `lib/services/local_db_service.dart:62,111-113,216` |
| errno=104 매트릭스의 "silent 3회 retry", Standalone API "최대 3회 재시도" | 공용 상수 `mobileMaxRetryAttempts = 5`, `mobileRetryDelaySeconds = 1` (같은 문서의 "설정 기본값 / 재시도 정책" 절과 일치) | `lib/services/network_retry_config.dart` |
| "Client 일반 API retry 없음" | 이번 단계 미재확인 → **미검증** | — |
| 위반법규 파싱 (2026-09-27) | Standalone은 최신 처리내용에서 `도로교통법 제N조`와 `「자동차관리법」제29조`처럼 꺾쇠 안에 법 이름이 있는 조문을 읽는다. 법 이름·조·항 사이 공백을 허용하고 저장값은 공백을 정리한다. 서버와 합성 입력 계약을 공유한다. | `lib/services/standalone_parser.dart`, `contracts/parser-vectors.json` |

### 이번 대조에서 새로 발견한 집계 주의점 (코드 미수정, 통계 사양에서 다룸)
- Standalone `excludeWithdraw` 필터가 SQL `처리상태 != '취하'` 라서 `처리상태` 가 NULL 인 행도 함께 빠진다. → `local_db_service.dart:871-873`
- 평균 처리일: 서버는 음수 일수 제외(`days >= 0`) + 소수 1자리 반올림, Standalone `_AgencyAgg` 는 음수 포함·반올림 없음. 모드 간 값이 다를 수 있다. → 서버 `services/report_stats_service.py:501-508`, 모바일 `local_db_service.dart` `_AgencyAgg.add/toJson`
- `avg_days` 의 표본수(유효 답변 건수)가 payload 에 없다 → 기관 평균을 합쳐 전체 평균을 만들 수 없다. 상세: `docs/design/statistics-spec.md`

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
  - 푸시 알림, foreground SnackBar, 대기 변경(`inbox.pending.*`) 카드 시트, `신고 결과` 탭이
    같은 `report_detail` 을 열면 같은 신고번호의 일반 알림은 모두 읽음 처리한다.
  - 중복군 알림은 `duplicate_group_detail_sheet` 를 쓰므로 이 신고번호 공유 읽음 규칙에 포함하지 않는다.

## Client 중복 신고 API 호환성

- Client 서버가 아직 `/api/v1/duplicates/groups` 를 제공하지 않는 구버전일 수 있다.
- 이 경우 모바일은 `404`를 치명 에러로 취급하지 않고,
  `DuplicateManagementScreen` 에서 “서버가 중복 신고 관리 API를 아직 지원하지 않습니다.” 안내와 빈 상태를 보여준다.
- Standalone 모드는 HTTP가 아니라 로컬 SQLite projection 을 읽으므로 같은 `404` 증상은 발생하지 않는다.

## Standalone 인증 아키텍처

`lib/services/standalone_auth_service.dart`

### 공식 읽기 요청 속도와 429 재개

- `StandaloneApiService`의 인증 GET 관문은 정상 상태에서 목록 2.2초, 상세·사진 3초의 요청 시작 간격을 둔다.
  2026-10-30 실측: 목록은 서버 시계의 매분 약 30요청까지 받고 `429 list_rate_limited`(Retry-After 없음)로 막은 뒤 다음 분 0초에 푼다
  (1초 간격 30~45건 뒤·1.5초 31건째 429, 2초 120건 연속 통과). 목록 429 는 응답 Date 기준 다음 분+1초(Date 없으면 61초)만 기다리고
  공통 간격을 늘리지 않는다. 그 밖의 429 감속 상태에서는 목록도 학습된 공통 간격(최대 15초)을 따른다.
  기간 1년·페이지 50건과 전체 목록 검증은 그대로다. 동기화·백필은 목록을 50건 단위로 부른다(로그의 'N~M건 조회 중' 이 실제 요청 단위).
- `detail_rate_limited`이고 `Retry-After`가 없으면 10·20·30·60·180·300초 순으로 기다린다.
  응답·다른 요청 소요 시간을 제외한 누적 재개 시점은 10·30·60·120·300·600초다. 사유 미상은 기존 120·180·300초를 쓴다.
- 유효한 `Retry-After`(초 또는 HTTP 날짜)가 있으면 이를 우선한다. HTTP 날짜는 응답 Date를 기준으로 계산하고,
  Date가 없거나 잘못됐으면 현재 시각을 쓴다. 429를 받으면 공통 쿨다운을 늘리고, 이미 기다리던 요청도 전송 전에 재확인한다.
  재시도 소진 후에도 마지막 쿨다운을 남겨 다음 요청의 즉시 재진입을 막는다. 서버 인증정보나 UA를 바꿔 재시도하지 않는다.
- 관문의 쿨다운·학습 간격은 **동일 isolate의 메모리**에만 존재한다. WorkManager isolate·PC 프로세스와 공유하거나
  앱 재시작 뒤 복원하지 않는다. 공개 별점 GET/제출은 이 인증 GET 관문에 포함되지 않는다.
  향후 여러 실행 주체를 연결할 때도 데이터 선정·목록 무누락 검사·저장 완료 조건을 속도 때문에 완화하지 않는다.

### 로그인 흐름 (`dart:io HttpClient` + 명시적 세션 쿠키 전달)

```
1. GET /api/v1/common/rsa/getPublicKey → RSAModulus + RSAExponent (hex)
   ↳ 서버가 Set-Cookie: JSESSIONID=xxx, 응답 쿠키에서 JSESSIONID 수동 추출
2. password (UTF-8 bytes) → PKCS1 v1.5 RSA 암호화 (pointycastle) → hex 문자열 (512자)
3. POST /oauth/token (form-urlencoded)
   ↳ 토큰 요청 cookies에 JSESSIONID 명시적 추가 (서버가 RSA 키를 세션에 바인딩)
   ↳ client_id=web, grant_type=password, loginType=1, username, password(hex)
   → { access_token: "eyJ...", expires_in: 3599 }
```

**왜 `dart:io HttpClient` 인가**: `package:http` 의 정적 메서드는 매 호출마다 별도 클라이언트 → 쿠키 공유 안 됨. `login()`은 RSA 응답의 JSESSIONID를 읽어 토큰 요청에 직접 추가한다. 자동 쿠키 보관을 계약으로 가정하지 않는다. 네트워크 재시도마다 소유한 연결을 닫고, 인증 응답은 1MiB 이내에서 읽는다.

### 코드 대조 정정 — 공식 로그인 세션 쿠키

- `OfficialSession`은 토큰·JSESSIONID·선택 WMONID·발급 계정·만료 시각·로그아웃 세대를 하나의 보안 저장소 항목에 저장한다. RSA 응답 쿠키를 토큰 요청에 보내고 토큰 응답의 새 쿠키로 갱신한다. 새 저장 성공 뒤 구형 `standaloneToken`·만료·계정 설정값을 제거한다. 구형 토큰만으로는 API 요청을 보내지 않고 첫 인증 요청 전에 저장된 자격증명으로 재로그인한다.
- `StandaloneApiService`의 인증 요청은 항상 토큰과 해당 세션의 Cookie를 함께 보낸다. 응답 Set-Cookie를 반영하되 현재 토큰·계정·세대·요청 쿠키가 일치할 때만 갱신한다. 사진은 공개 접근을 먼저 유지하고 인증을 요구할 때 이 공통 API 경로로 읽어 메모리 이미지로 표시한다. 만족도 조회·제출은 기존의 비인증 공개 API 계약을 유지한다.
- API 401은 새 로그인 뒤 1회 재시도한다. 다시 401이면 `OfficialSessionRejectedException`(`official_session_rejected`)이며 만료/비밀번호 불일치로 단정하지 않는다. 진단은 상태·재시도 횟수·응답 형식만 기록하고 로그인 오류 본문·토큰·쿠키·비밀번호는 기록하지 않는다. 인증 요청은 자동 리다이렉트를 따르지 않는다.
- 포그라운드·WorkManager·알림은 같은 보안 저장소를 읽는다. 앱 내 재로그인은 isolate별 single-flight이다. 설정은 읽을 때 reload하며 계정/세대를 검사한다. 로그아웃·Standalone→Client/데모 전환은 세션·비밀번호를 함께 삭제하고, 자동 로그인 저장 전에도 최신 모드·계정·세대를 확인한다. 로그인 뒤 모드 확정 전인 수동 설정 흐름은 유지한다.
- 2026-10-30 실측: 포털 `/oauth/token` 이 본문 `access_token` 없이 `{"token_type":"bearer","expires_in":599}` 만 돌려주고 토큰은 HttpOnly `Set-Cookie`(`safepeople.accessToken` Max-Age 600, JWT)로 내린다. 포털 API는 이 값을 `BEARER` 헤더로 보내도 받는다(목록 200 확인). 토큰 유효 판정 여유는 60초다(10분 토큰). 재로그인은 리프레시 토큰을 먼저 쓴다: `/oauth/token` `client_id=web&grant_type=refresh_token` 에 세션 쿠키 전체(JSESSIONID 포함 — 리프레시 쿠키만이면 400 `session has expired`)를 보낸다. 성공 시 액세스·리프레시 토큰·JSESSIONID 가 모두 바뀌고 이전 리프레시 토큰은 재사용할 수 없다. 리프레시 쿠키(Max-Age 1800)가 없거나 만료·거부면 비밀번호 로그인. 포털 세션도 `cookie_expiry` 를 저장하고 만료 쿠키는 보내지 않는다. `login()` 은 본문에 없으면 그 쿠키 값을 토큰으로 쓰고, 만료는 `expires_in`→없으면 JWT `exp`→없으면 600초 순으로 정한다. 포털 세션 보관·전송 쿠키에 `safepeople.accessToken/refreshToken/loginState` 를 포함한다(위 "두 개만" 서술은 구버전 기준). 앱용(`m.`) 로그인은 본문 `accessToken` 그대로다.

### Demo 보기 (Play Console 검토에도 사용)

- 첫 모드 선택 화면의 `Demo 보기`를 누르면 카카오·안전신문고 계정 없이 들어간다. 기존 `demo/demo` 로그인도 같은 경로를 유지한다.
- `LocalDbService.seedPlayReviewDemo()` 가 별도 `standalone_reports_demo.db`를 비우고 가상 신고 100건을 생성한다. 날짜·상태·카테고리·좌표·감시 목록을 섞어 실제 대시보드·신고내역·지도·통계 화면을 채운다. 실제 신고 원문·담당자·첨부 URL은 쓰지 않는다.
- `ReportProvider.isStandaloneDemo` true: 안전신문고 세션, keep-alive, 동기화, 별점 제출, 커뮤니티 업로드, WebSocket, 초기화 크롤링을 실행하지 않는다. 메인 탐색은 카카오 게이트 없이 허용한다.
- Play Console 앱 액세스 안내에는 `Open the app, tap Demo 보기 below Client and Standalone. No login is required.`라고 적으면 된다. 이 경로는 모든 사용자에게 보인다.

### 토큰 만료 + 자동 재로그인

- 만료 5분 전부터 무효 판단 → `StandaloneAuthService.relogin()` 호출
- `flutter_secure_storage` (Android Keystore 기반) 에 비밀번호 저장
- `StandaloneApiService._getWithRetry()`: 401 → 자동 재로그인 후 1회 재시도
- **2026-09-24 변경 (제보: 동기화 중 '토큰 만료')**
  - `relogin()` 은 한 번에 하나만 돈다(single-flight). `refreshSessionIfNeeded()` 도 진행 중인 재로그인을 기다린다.
    예전에는 진행 중이면 바로 돌아와 뒤따르는 동기화가 만료 토큰으로 시작하고 로그인이 겹쳤다.
  - 실패를 셋으로 나눈다: `noCredentials`(저장된 비밀번호 없음·보안 저장소 읽기 실패), `rejected`(HTTP 400/401 — RSA 세션 오류 제외),
    `transient`(네트워크·점검·5xx·비정상 응답, 1회 더 시도). 예전에는 모두 '토큰 만료'로 알렸다.
  - 예외: `rejected`/`noCredentials` → `TokenExpiredException`(재로그인 안내), `transient` → `AuthTemporarilyUnavailableException`(잠시 후 재시도).
    `login()` 자체는 `LoginRejectedException` / `AuthTemporarilyUnavailableException` 을 던진다.
  - 결과는 `standalone_auth_last_*` 키와 `StandaloneAuthService.status`(ValueNotifier)에 기록 → 대시보드·동기화 화면 '재로그인 필요' 경고(재로그인 필요할 때만),
    설정 계정 카드 '마지막 로그인' 줄. 백그라운드 isolate 결과는 앱 시작·복귀 때 `reloadStatus()` 로 반영.
  - `StandaloneAutoSyncService` drain 은 인증 실패 시 큐를 **보존**하고 멈춘다(예전엔 otherError 로 큐에서 지워 신고를 놓칠 수 있었다).
  - 테스트: `test/services/standalone_auth_relogin_test.dart`(실제 로그인 호출 없음, `loginOverride`).
- **하루 1회 백그라운드 로그인 점검** (`lib/services/background_login_check.dart`, `workmanager`)
  - 토큰은 1시간짜리라 주기 갱신은 의미가 없다. 대신 앱이 닫혀 있는 동안 비밀번호 변경·계정 잠김을 미리 알아채 알린다.
  - Standalone(데모 제외) 에서 등록, Client 전환·데모·초기화 때 해제. 24시간 주기, 첫 실행 6시간 뒤, 네트워크 연결·배터리 부족 아님 조건.
  - 살아 있는 토큰이 있으면 로그인하지 않는다. `rejected`/`noCredentials` 일 때만 `standalone_auth_alert` 키를 쓰고(72시간에 한 번),
    Kotlin `SafetyReportApplication` 이 알림을 띄운다(`docs/architecture/android-runtime.md`). 일시 오류는 조용히 다음 날.

### 자격증명 저장

| 항목 | 저장소 | 키 |
|------|--------|-----|
| access_token·세션 쿠키·계정·만료·세대 | FlutterSecureStorage | `official_session_v1` JSON 한 항목 |
| 로그아웃/모드 전환 세대 | SharedPreferences | `official_session_epoch` (비밀 아님) |
| 비밀번호 | FlutterSecureStorage | `standalone_password` |
| 아이디 | SharedPreferences | `standaloneUsername` |
| 커뮤니티 계정 세션 (Supabase access/refresh token, 표시 이름) | FlutterSecureStorage | `community_session_v1` |
| 커뮤니티 로그인 대기 (PKCE verifier, 시작 시각) | FlutterSecureStorage | `community_pending_login_v1` |
| 커뮤니티 복귀 링크 소비 표시 (SHA-256) | FlutterSecureStorage | `community_consumed_callback_v1` |

FlutterSecureStorage는 BL-1에서 10.3.4 → **11.2.0**으로 올라간다. v9의 ESP/옛 cipher를 v11에서 이관할 수 없다.
`encryptedSharedPreferences` 매개변수만 제거하며 namespace·키·cipher는 유지한다.

- `secureStorageV10Migrated=true`: 기존 표시를 지우거나 다시 쓰지 않는다. 앱 시작 때 저장소 읽기를 검증한 뒤 기존 인증 흐름으로 간다.
- 표시가 없는 Android 기존 설치: 보안 저장소를 열기 전에 네이티브 `storedSecureEntries`로 키 개수만 센다(값·키 이름 출력 없음).
  저장 항목 또는 기존 앱 설정이 있으면 재로그인·커뮤니티 연결 재설정 안내를 띄우고 일반 시작을 막는다.
  복구 화면의 **저장된 로그인 정보 초기화하고 다시 로그인**에서 삭제·보존 범위를 확인하고 명시적으로 동의하면,
  Android 보안 저장소 플러그인 전용 preferences의 암호문·keyset·wrapped key·암호화 설정만 지운다. 신고 DB·앱 설정·커뮤니티 DB는 보존한다.
  초기화 후 빈 보안 저장소 읽기에 성공해야 `secureStorageV11Initialized`를 기록하고 `main()`의 정상 시작 흐름으로 돌아간다.
  카카오 로그인·연결 확인은 기존 게이트가 처리한다. v10 이관 표시를 위조하지 않으며 자동 초기화는 없다.
  초기화·읽기 실패 시 복구 화면에 남고 정상 시작을 호출하지 않는다.
- 빈 Android 신규 설치: 네이티브 저장 항목과 앱 설정이 모두 비어 있고 읽기가 성공한 때만
  별도 `secureStorageV11Initialized=true`를 쓴다. 신규 설치를 v10 이관 완료로 위장하지 않는다.
- Android 이외: 같은 Keychain 등 저장소 읽기를 확인하고 v11 준비 표시를 남긴다. iOS 실기기 확인은 별도다.
- 검사/읽기 예외는 `unavailable`로 분리해 오류 화면으로 보낸다. WorkManager는 두 준비 표시 중 하나가 있기 전에는 인증 접근을 하지 않는다.

**코드 대조 정정:** 이전 문서는 `resetOnError` 기본이 false라고 적었으나, 10.3.4와 11.2.0의 Dart
`AndroidOptions` 기본은 true이고 native에 전달된다(Java 자체 fallback은 false). 기본 옵션을 유지하면
플러그인이 오류 자료를 삭제한 뒤 null/빈 목록을 반환할 위험이 있어, 사용자 정식 승인으로
`lib/services/app_storage_scope.dart`의 `appSecureStorageOptions`에 `resetOnError: false`를 명시해
오류 시 자동 삭제하지 않도록 유지한다.

SQLite 파일·스키마·교환 값 계약은 바꾸지 않는다. Android 연결만 SQLite 3.53.4 번들로 바꾸며 기존 DB 디렉터리,
WAL, `user_version`, FTS3/4/5를 유지한다. 구버전 DB는 기존 `migrateInPlace`/`resetLegacyDatabase` 정책을 그대로 따른다
(구조 16→17은 제자리 변환, 더 오래된 DB는 일관 백업 후 기존 초기화 정책). 엔진 교체를 이유로 이 정책을 우회하거나
구버전 스키마를 현재 버전으로 표시하지 않는다. 네이티브 inbox는 교환 DB와 별개다. 엔진과 빌드 설정은
[Android 런타임](android-runtime.md#android-sqlite-번들-bl-1)을 따른다.

DB는 `openAppDatabase`를 통해 열며 `onConfigure`에서 다른 SQL보다 먼저 연결별
`busy_timeout`을 설정한다. 기본 5초, 기존 community DB·구버전 변환/초기화는 30초다.
신고 DB·community DB의 WAL을 유지하고 읽기 전용 사본·백업/복원·중복군 별도 연결에도
대기를 적용한다. 내보내는 portable 사본의 `journal_mode=DELETE`는 그대로 유지한다.
대기는 무한 재시도가 아니다. 대기 한도 초과와 SQLite의 교착 방지 오류는 호출자에게 전파한다
([SQLite busy handler](https://www.sqlite.org/c3ref/busy_handler.html)).
대시보드 트랜잭션에는 네트워크 호출이 없으며, 동기화는 페이지/개별 저장,
중복군 digest는 128행 단위다. 가져오기의 전체 복사 트랜잭션은 private staging 파일에만 쓴다.
구버전 변환/초기화는 일관 백업까지 원본 잠금을 보유하므로 데이터 규모·기기 속도에 따라
다른 연결의 대기 한도를 넘을 수 있다. 원자성·백업 무결성을 위해 임의로 분할하지 않는다.

커뮤니티 계정(카카오, Supabase Auth)은 안전신문고 계정과 별개다. Standalone 만 폰에 세션을 두고, Client 는 서버가 세션 주인이라 폰에 아무것도 저장하지 않는다.
토큰은 SharedPreferences·SQLite 에 넣지 않는다(DB 스키마 변경 없음). 자료 주인 카카오 회원번호만 `sync_meta['kakao_member_id']`(아래 2026-09-27 절). 흐름·서버 API(`/api/v1/community-auth/*`, capability `community_account`)는
[community-account.md](community-account.md).

커뮤니티 공유 사본 `community.db`(개인 DB 와 별도 파일, 서버↔모바일 교환 대상 아님 — PROJECT_RULES 3-1 무관): `meta.schema_version` **2**
(PC 와 같은 값). v2(2026-09-27) = 영속 전송 제어 `upload_control` 표 + `upload_runs.result` 결과 코드 확장(표 재생성·행 보존) + 인덱스.
v1 파일은 열 때 번호 단계(`_migrations`)로 올리며 앱·백그라운드 isolate 가 함께 열어도 한 번만 적용된다(지우거나 초기화하지 않음).
토큰 갱신 잠금은 이 파일의 `leases`(`auth_refresh`)를 쓴다(비밀은 저장하지 않음). 설명: [community-upload.md](community-upload.md).

## SQLite 스키마 (Standalone)

`lib/services/local_db_service.dart` — `standalone_reports.db`, version 8.

서버 DB 와 컬럼명 동일 (한국어). mobile-only 추가: `category`, `entry_value`, `raw_content`, `synced_at`.
2026-05-06부터 raw payload 의 정본은 `report_raw` 사이드카 테이블에 둔다.
2026-05-07부터 중복군 hash는 서버와 동일한 SHA-256 기준을 사용하고, version 7부터 `duplicate_group.apply_globally` 컬럼을 가진다.
version 8 부터 보완요청 마지막 round 요약 4컬럼(`보완횟수`, `보완_미응답`, `보완_요청_내용`, `보완_신고자_의견`) 이 `reports` 테이블에 들어간다. 잠시 존재했던 `report_supplement_history` 다회차 테이블은 `_addSupplementColumns()` 마이그레이션에서 DROP 처리된다.
version 16 부터 `처리기관코드`(TEXT, 선택 답변의 `C_MANAGE_ORG` 원문, 없으면 NULL)가 `reports` 에 들어간다. 서버 스키마 5와 함께 교환·백업 왕복한다(서버 detail·merge `처리기관코드`와 같은 열).

```sql
CREATE TABLE reports (
  ID TEXT PRIMARY KEY, 상태 TEXT, 신고번호 TEXT, 신고명 TEXT, 신고일 TEXT,
  만족도조사여부 TEXT, 감시목록 TEXT DEFAULT 'N', 처리상태 TEXT, 차량번호 TEXT,
  위반법규 TEXT, 범칙금_과태료 TEXT, 벌점 TEXT, 처리기관 TEXT, 처리기관코드 TEXT, 담당자 TEXT,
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
  - **`legacy_reset` 도 가져오지 않는다(2026-10-25 사용자 결정)**: PC 서버가 자기 DB 를 비웠던 기록(PC 컨테이너 백업 경로 포함)이라
    이 기기와 무관하다. 가져오면 다시 불러오기 화면이 "이 기기의 이전 DB 를 비웠다"는 안내와 PC 경로를 잘못 보인다.
    `watchlist`·`map_backfill_state` 와 같은 의도한 제외 목록이다(모르는 값을 버리는 것이 아니다).
  - **1회 다시 불러오기 판단(2026-10-25 사용자 결정)**: 서버 스키마 7 이상이고 모든 신고에 PC 3.1.0 출시(2026-10-12 00:00 KST,
    `LocalDbService.pcSourceStandardSince`) 뒤에 받은 상세 원본이 있으면 이미 새 분류 기준 자료로 본다. 가져온 뒤 회전된
    커뮤니티 데이터셋에 `community.db` meta `pc_import_current:<local_dataset_id>` 를 남기고, `CommunityRebuild.required()` 는
    그 데이터셋을 완료 기준선(`confirmed_at = pc_import_current`)으로 적어 다시 불러오기를 요구하지 않는다.
    하나라도 원본이 없거나 그보다 오래되면 예전처럼 다시 불러오기를 한다. 개인 DB 표·값은 바꾸지 않는다(교환 대상 아님).
    근거: 205 운영 PC 는 같은 기준 `source-rebuild-2026-10-11.1` 를 2026-10-12 에 끝냈고, 그 DB 의 상세 원본 3,162건은 모두 10-17~10-23 수집.
- `LocalGeocodeService`
  - 진행률 상태는 `config_required/config_warning/queued/running/error/completed`
  - `SyncEngine.isRunning` 또는 `StandaloneAutoSyncService.isRunning` 이면 백필을 즉시 돌리지 않고 `queued` 로 남긴다. standalone 은 서버와 달리 self-lock보다는 sqflite 단일 큐 포화가 주요 리스크다.
  - queued/pending/error 상태의 재시도는 지도 첫 진입뿐 아니라 `ReportProvider.refreshAll()`, setup import 적용 직후, standalone sync 완료 직후에도 자동으로 다시 건다.

### 주요 쿼리 함수
- `computeSummary(excludeWithdraw)` — 대시보드 요약
- `excludeWithdraw=true` 면 summary/원형 그래프 기준 `withdrawCount=0` 으로 내려간다. 실제 로컬 원본 취하 개수는 `withdrawRawCount` 로 별도 보존한다.
- 최근 답변 정렬은 `synced_at DESC`, 동순위 `신고번호 DESC`
  - `synced_at` 없는 과거 row 는 `답변일 DESC`, `신고번호 DESC` fallback
- `computeStats(year, law, ...)` — 통계 화면 데이터
- `getDuplicateVehicleReports(...)` — 차량별 그룹화 (서버 `get_duplicate_records` 동일 정렬: `max(신고번호) DESC, 차량번호 ASC, 신고번호 DESC`)
- `getReportByNumber(reportNumber)` — 단건 fetch 용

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

선택 결과는 SharedPreferences 의 `pending_db_import` 키에 저장. SetupScreen 의 `_loginStandalone` 가 안전신문고 로그인 성공 뒤, **Standalone 모드를 켜기(`setStandaloneConfig`) 전에** `PendingDbImportAction.applyPending()` 으로 적용한다(2026-10-04, SQ-B03):
- `convert:<path>` → `LocalDbService.importFromServerDb(path)`
- `copy:<path>` → `LocalDbService.replaceFromBackup(path)`
- 모드를 먼저 켜면 루트가 게이트 통과 흐름(drain·자동 동기화·초기화 판정)을 시작해 빈 DB 에 먼저 쓰거나 가져오기를 "작업 중"으로 거절시킬 수 있다. 모드가 꺼진 동안에는 그런 쓰기가 없다.
- 키는 **적용에 성공했을 때만** 지운다(저장값이 그 작업일 때만). 실패하면 키를 남기고 "다시 시도 / 버리고 빈 DB로 시작" 대화상자(받은 파일 경로 표시, 뒤로가기 막음)를 띄운다. 버리면 키만 지우고 받은 파일은 남긴다.
- 결정을 받지 못하면(화면 닫힘 등) 키를 남기고 모드도 켜지 않는다. 다음 로그인에서 다시 시도한다.
- 데모 진입(`_enterDemo`)은 기존대로 대기 작업을 지운다.

### `LocalDbService.importFromServerDb(path)`
서버 DB 의 3개 merge 테이블 (`mysafetymerge_traffic` / `parking` / `other`) → 모바일 단일 `reports` 테이블 + `category` 컬럼 부여. `mysafety_entry_value`, `mysafety_raw_content`, `mysafety_sync_meta`, `mysafety_duplicate_group`, `mysafety_duplicate_member`도 함께 복원한다. `mysafety_watchlist` 는 `sync_meta('watchlist')` 와 `reports.감시목록`을 다시 맞춘다. duplicate group/member가 없는 구서버 DB만 마지막에 로컬 projection 재계산을 수행한다.

### `LocalDbService.replaceFromBackup(path)`
모바일 형식 백업 .db 를 그대로 덮어씀 (closeDb → File.copy → 다음 db getter 가 재오픈). 서버 DB 는 스키마 다르므로 이 메서드 사용 불가.

## errno=104 (connection reset) silent retry 매트릭스

안전신문고 / Client 서버는 가끔 connection reset 으로 응답을 끊음. 모든 주요 네트워크 호출에서 silent 3회 retry 로 사용자에게 노출되지 않게 흡수.

| 호출 | 위치 | retry 정책 |
|------|------|-----------|
| Standalone 일반 GET (목록/상세) | `StandaloneApiService._getWithRetry` | 3회 / 1초 sleep / 20s timeout / 401 시 자동 재로그인 + 1회 추가 |
| Standalone 로그인 Step 1 (RSA 키) | `StandaloneAuthService.login` | 3회 / `attempt`초 backoff / 15s timeout |
| Standalone 로그인 Step 3 (OAuth 토큰 POST) | `StandaloneAuthService.login` | 3회 / `attempt`초 backoff / 15s timeout |
| Client DB 다운로드 (DB 백업·서버→standalone 변환) | `ApiService.downloadDbToFile` | **재시도 없음**, 파일로 흘려 받기, 30초 무응답이면 요청을 닫고 멈춤, 진행률·취소 (2026-09-27 — 예전 `downloadDb` 는 전체 2분 제한 + 이전 요청을 끊지 않는 5회 재시도라 느린 회선에서 최대 약 10분 스피너만 돌았다) |
| Client 일반 API (crawl/enqueue 등) | `ApiService` 메서드들 (`ServerContract` 경유) | retry 없음 (사용자 명시 요청 범위 외) |

catch 대상: `SocketException` (errno 104), `http.ClientException`, `TimeoutException`. 4xx/5xx HTTP 응답은 재시도 무의미 → 즉시 throw.

## refreshAll 직렬화 (Standalone)

```dart
if (_appMode == AppMode.standalone) {
  await fetchSummary();       // 순차 await
  await fetchTrafficReports();
  // ... (총 6개)
}
```

**왜 Future.wait 안 쓰나**: sqflite 는 단일 connection 으로 모든 op 를 직렬 처리. `Future.wait` 로 6개 동시 호출하면 큐만 가득 차서 `fetchSummary()` 의 5초 timeout 발동 ("DB 데드락 의심" 메시지). 실제 deadlock 아님 — 큐 포화. 순차 실행이 정답.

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

## 서버 API 주요 엔드포인트 (Client 모드)

Client 모드 URI/헤더는 실제 코드에서 `lib/services/server_contract.dart` 와
`android/.../ServerContract.kt` 를 단일 source of truth 로 사용한다.

- `POST /api/v1/crawl/enqueue` — 단건 큐 등록 `{"report_number": "SPP-..."}`. request_id 없음 — 같은 요청을
  다시 보내면 서버가 또 접수할 수 있다(idempotent 아님).
- `POST /api/v1/crawl/notification` — 백그라운드 알림 처리(`notification_background.dart`)가 쓰는 idempotent
  버전 `{"report_number": "SPP-...", "request_id": "<고유 키>"}`. 같은 `request_id` 재전송은 다시 접수하지 않고
  같은 ack(`{"status":"accepted","request_id":...}`)를 돌려준다. **이 경로가 없는(404) 구서버**(2026-10 redroid
  실측: 운영 PC 서버에 없어 Doze 중에도 3회 모두 404)는 `drainClientNotifications`/`_sendClientNotification`
  가 `/crawl/enqueue` 로 대신 보낸다 — 그 결과(baseUrl·시각)를 기억해 재확인 없이 바로 옛 경로로 보내고,
  6시간 지나면 새 경로를 한 번 더 시도한다(`AppPrefsKeys.crawlNotificationUnsupportedBaseUrl/At`). 옛 경로는
  idempotent 하지 않으므로 POST **전** `crawl_legacy_enqueue_uncertain.<알림 키>`를 영속 저장한다.
  HTTP 200 확인 뒤 `AppPrefsKeys.crawlLegacyEnqueueSentKeys`를 기록하고 미확정 표시를 제거한다.
  응답 유실·종료·비200 결과는 성공으로 ACK하지 않고 원래 pending과 미확정 표시를 보존한다.
  미확정 요청은 재시작·6시간 캐시 만료·서버 업데이트 후에도 자동 POST하지 않는다. 네이티브 200건 배치와
  작업 완료 판정에서도 제외하여 뒤의 새 알림은 계속 처리한다. 미확정 항목만으로는 재시도하지 않으며
  접수 확인 필요를 안내한다. 전송 직전 종료라면
  미전송일 수도 있으므로 서버에서 결과를 확인하고 필요 시 사용자가 새 크롤링을 요청해야 한다.
- `POST /api/v1/crawl/start` — 크롤링 시작 (mode/type/queue_list)
- `GET  /api/v1/crawl/config` — 크롤링 설정
- `GET  /api/v1/crawl/status` — 크롤링 상태 폴링
- `GET  /version` / `GET /version/latest` — 버전 / 업데이트 체크
- `GET /api/v1/server/version` (`X-API-Key`) — Client 접속 호환성 확인. `version`의 major가 3 이상일 때만 저장된 Client 설정으로 신고 화면·서버 작업에 들어간다. 3 미만, 엔드포인트 없음, 인증·네트워크 오류, 읽을 수 없는 버전은 진입을 막고 재확인을 안내한다. 새 서버 설정 저장 시에도 이 검사를 요약 조회보다 먼저 한다.
- `ws://<baseUrl>/ws/events` — 이벤트 스트림 (WsService 연결)
- `ws://<baseUrl>/crawl/ws/logs` — 실시간 로그 (CrawlScreen)

## 안전신문고 API 엔드포인트 (Standalone 모드)

`StandaloneApiService` (`lib/services/standalone_api_service.dart`)

- `GET https://www.safetyreport.go.kr/api/v1/common/rsa/getPublicKey` — RSA 공개키
- `POST https://www.safetyreport.go.kr/oauth/token` — OAuth2 토큰 발급
- `GET /api/v1/portal/mypage/mysafereport?startRowNum=&endRowNum=...` — 신고 목록
  - **2026-10-24 공식 사이트 제한**(실측, 응답 `400 {"error":"request_limited","reason":…}`): 조회 기간 최대 1년
    (`C_FRM_DATE`~`C_TO_DATE` 365일 초과 → `list_date_range_too_large`), 한 번에 최대 50건(`list_page_size_too_large`).
    `fetchReportList`·`fetchTotalCount`는 2014년~올해를 달력 연도 구간(최신 연도 먼저)으로 나누고 50건씩 받아, 예전 한 번 조회와 같은
    '전체 목록의 행 번호' 모양으로 이어 붙인다. 구간 건수는 `fetchTotalCount` 때 새로 읽고, 받는 사이 건수가 바뀌면 바뀐 `totalCnt`를 돌려
    `ListInventory` 검증이 실패로 잡는다. 실측(PC 계정 3,162건): 연도 구간 합 = 전체, 누락·중복 0, 각 행이 구간 안, 최신순.
  - 신고번호 `SPP-YYMM-…`의 YY = 신고일 연도(3,162건 전부). 큐의 신고가 DB에 없으면 그 연도(12월·1월 번호는 이웃 연도 포함) 목록만 받는
    연도 한정 증분(`SyncEngine.start(listYears:)`)을 한다. 연도를 모르는 번호는 전체. 연도 한정 증분은 마지막 동기화 시각을 남기지 않는다.
- `GET /api/v1/portal/mypage/mysafereport/{C_NO}` — 신고 상세

타임아웃: 20초 / 시도, 최대 3회 재시도. 401 → 자동 재로그인 후 1회 재시도.

---

## 2026-09-24 이후 변경

- **Client 신규 엔드포인트** `GET /api/v1/stats/overview` (`ServerContract.statsOverviewPath`). 요약 카드 + 월별 추이 + 전체 평균 처리일(표본 수 포함). 계약 상세: `docs/design/statistics-spec.md` §6-1.
  서버 구현: `services/report_stats_service.py::get_stats_overview` (서버 레포 브랜치 `feature/stats-overview-api`). 구서버 404 → `ApiFeatureUnavailableException` → 화면에 미지원 안내, 기관표는 유지.
- (2026-09-28, 추가형) `/stats/overview` 각 분류 요약에 `monthly_answered_fine[{month,count}]`, `disposition{fines warnings rejects unconfirmed in_progress disposition_unknown no_penalty unclassified overlap}`,
  `fine_amount{confirmed_amount confirmed_count unknown_count estimated_amount estimated_count}`, `report_types[{name,count}]`, `/stats` 행에 `avg_days_count`. 모델 `OverviewSummary`(필드 없으면 null)·`AgencyStatRow.avgDaysCount`.
  정의·벡터는 서버 `docs/architecture/data-contracts.md` "2026-09-28 통계 화면 개편" 과 `contracts/stats-overview-vectors.json`. DB 스키마·교환 컬럼 변경 없음.
  Kotlin `ServerContract.kt` 는 이 경로를 쓰지 않으므로 변경 없음.
- **Standalone** `LocalDbService.computeStatsOverview` / `summarizeOverviewRows` 가 같은 정의로 로컬 계산. `computeStats` 와 같은 행을 쓰도록 행 조회를 `_queryStatsRows` 로 분리(동작 동일).
- ~~연도 필터 기준 컬럼이 모드마다 다르다~~ → S-08 결정으로 두 모드 모두 **답변일**. 요약 화면 각주에 `year_basis` 로 표시한다.
- **기관/담당자 통계 행 규칙(S-10)**: 표 포함은 처리기관·담당자 값으로 정한다(처리상태로 빼지 않음). 배정된 처리중은 `in_progress` 로 따로 센다. 평균 처리일은 완료 신고만.
  서버 `report_stats_service._build_stats_tables` ↔ Standalone `LocalDbService.buildStatsCategory` 가 같은 정의 — 한쪽을 바꾸면 양쪽 테스트(`tests/test_report_stats_service.py`, `test/services/stats_tables_test.dart`)를 함께 고친다.
  서버 반올림은 `_round_half_up`(Dart `toStringAsFixed` 와 같음), 과태료 금액은 `40.000원` 점 구분자도 읽는다(`extractFineAmount` 와 같음).
- **DB v11 사진 촬영 시각** `reports.사진_첫촬영`(TEXT `YYYY-MM-DD HH:MM:SS`)·`사진_끝촬영`(TEXT)·`사진_촬영수`(INTEGER). 서버 detail/merge 와 같은 이름·형식, 서버 크롤러가 주정차 사진 EXIF 로 채운다.
  NULL = 아직 시도 안 함, `사진_촬영수 = 0` = 촬영 정보 없음. `Report` 모델에는 없으므로 `upsertReport`(REPLACE)가 기존 값을 이어받는다 — 모델에 없는 교환 컬럼을 추가할 때 같은 처리를 해야 한다.
  테스트 `test/services/photo_capture_columns_test.dart`.
  - 2026-09-25부터 Standalone 도 직접 채운다: `lib/services/photo_capture_time.dart` 가 서버 `services/photo_capture_time.py` 와 같은 규칙(사진 앞 128KB, EXIF DateTimeOriginal → DateTime, 네트워크 오류면 NULL 유지해 다음에 다시, 모두 받았는데 없으면 0). 같은 입력·같은 결과는 두 레포 공용 `contracts/exif-vectors.json`(합성 JPEG 7건)으로 양쪽 테스트.
  - 채우는 곳은 서버와 1:1 로 같은 세 군데(동작 로직을 항상 같게):
    1. 상세 저장 때 — `SyncEngine`·`StandaloneAutoSyncService._tryFetchSingle` 이 `upsertReport` 직전에 `MaintenanceService.prefetchForSave`(서버 `reports_repo._prefetch_derived`): 주정차이고 아직 없는 신고(새 신고 포함)면 사진을 읽어 `upsertReport(photoCapture:)` 로 함께 저장. 이미 값이 있으면 이어받는다.
    2. 동기화 끝 — 중지되지 않은 `SyncEngine` 동기화와 큐 지정 동기화(drain, 증분 fallback 을 안 탔을 때) 끝에 `MaintenanceService.backfillMissing(limit: 30)`(서버 `_process_and_save_results` 의 `backfill_missing`).
    3. 한 번 훑기 — `MaintenanceService.startPhotoBackfill()` 이 `refreshAll()`(앱 시작·동기화 뒤·설정 변경 뒤) 때마다 남은 대상 전체를 COUNT 후 128행 ID cursor로 처리한다(서버 기동 때 `maintenance_service`). 0.4초 간격, 동기화 중이면 기다렸다 이어 가고, 백업·복원이 DB 를 닫으려 하면 멈춘다(`runBackgroundWork`). 데모 모드는 하지 않는다.
  - 대상(2·3): 주정차, `사진_촬영수 IS NULL`, `첨부사진` URL, 신고일 ≥ `attachmentCutoff`(오늘 − 6개월, 서버 `relativedelta` 처럼 말일로 맞춤 — 8/31 → 2/28), 최신 ID 부터.
  - 진행 표시: `lib/widgets/maintenance_status_bar.dart` 가 탭 바 바로 위 한 줄 박스(작업 없으면 높이 0)로 그린다. Standalone 은 `MaintenanceService.localJobs()`(사진 작업 + `LocalGeocodeService` 지도 좌표 채우기), Client 는 서버 `GET /api/v1/maintenance/status` 를 작업 중 2초·평소 30초마다 읽는다(구서버·오류면 표시 안 함). 끝나면 "… 완료"를 6초 보여 주고 숨김. 서버 웹 `base.html` `#srJobBar` 와 같은 문구·모양.
- **서버↔모바일 DB 왕복 검사**(PROJECT_RULES §3-1): 서버 레포 `scripts/dev/db_roundtrip_check.py --mobile-repo <이 작업트리>` 가
  `test/tool/db_roundtrip_harness_test.dart`(환경변수 `SR_RT_MODE=import` 일 때만 실행, 평소 skip)로 이 레포의 `importFromServerDb` 를 호출한다.
  서버→모바일→서버, 모바일→서버→모바일 모두 원시 값 비교 차이 0(2026-09-24). 가져오기·내보내기 코드나 `reports` 컬럼을 바꾸면 돌린다.
  알려진 정규화(실제 데이터에는 나타나지 않음): 가져오기가 NULL→''(주소정규화·행정구역·지오코딩상태·캐시 error_message), NULL `synced_at`→가져온 시각. 저장 로직 리팩터링 때 NULL 보존으로 정리.
- **저장 계층 재설계 R0·R1(2026-09-24)** — 정본 계획은 서버 레포 `docs/plans/storage-refactor-plan.md`.
  - 계약 `contracts/storage-contract.json`(서버와 바이트 동일). `test/storage/storage_contract_test.dart` 가 스키마·버전 일치를 검사.
  - DB v12: `report_override`(사용자 수정값), `duplicate_decision`(중복 판단) 표 추가. 버전 상수는 `LocalDbService.dbVersion` 하나. 열 추가는 `lib/storage/schema_utils.dart addColumnIfMissing`(이미 있는 경우만 건너뜀).
  - 서버 DB 가져오기: 값 그대로(NULL 유지), 숫자 열 형 맞춤, `감시목록` 은 서버 `mysafety_watchlist` 로 전부 다시 계산하고 sync_meta 'watchlist' 를 항상 기록(서버 sync_meta 의 옛 사본은 무시), 새 표 복사, 표 읽기 오류는 가져오기 실패로(임시 DB 라 기존 데이터 보존).
  - 앱 백업 복원(`replaceFromBackup`): 종류(모바일)·버전(지원 범위: 모바일 17~18, 서버 6~7) 확인 → 범위 안 예전 사본은 스테이징에서
  같은 업그레이드 로직으로 올리기 → 무결성 검사 → `.bak` 롤백 교체. 범위 밖은 `LegacyDatabaseException` 으로 스테이징·교체 전에 멈춘다.
  - **2026-09-26 감사 보강(SOL-02·03·05, 서버 레포와 함께 변경)**:
    - 모르는 열: 서버 DB 에서 읽는 표에 이 앱의 대상 표에 없는 열이 있고 NULL 아닌 값('' 포함)이 있으면 교체 전에 `UnknownColumnsException`.
      값이 모두 NULL 인 열은 통과. 서버는 반대 방향에 같은 규칙(`exchange.UnknownColumns`, 409).
    - entry_value: 서버 `mysafety_entry_value` 행 없음 → `reports.entry_value` NULL, 행의 값(빈 문자열 포함) → 같은 값. 서버 복원은 앱 값이 원천(빈 문자열도 덮음, NULL 은 행 없음).
    - 가져오기·복원이 성공해도 직전 DB 를 `<db>.before_import.<epoch ms>.bak` 으로 남긴다(최근 3개, `LocalDbService.latestImportBackup`). 실패하면 되돌리고 그 사본은 지운다.
  - 알려진 결함 고정 테스트 `test/storage/known_defects_test.dart`(M-1·2/3·12·24 — R3 에서 고치면 기대값을 뒤집는다).
- **R2·R3(2026-09-24)**: `reports` 는 **사이트 원본**(서버 title+detail 과 같은 뜻). 사용자 수정값은 `report_override`, 화면·통계는 보기 `reports_effective`(원본 위에 수정값, DB 를 열 때마다 재생성 — 이 보기가 참조하는 열을 DROP/RENAME 하려면 먼저 보기를 지울 것).
  서버 DB 가져오기는 `mysafety` + `mysafetydetail_*` 를 읽고(구서버만 merge), 6개월 지난 첨부는 `attachment_policy.dart` 로 화면에서 가림.
  `upsertReport(…, ratingLookup:)` 는 UPDATE 로 사이트·계산 열만 쓴다. 데모 계정은 `standalone_reports_demo.db`(설정 키 `standaloneDemoMode`). DB v13.

## 이전 버전 DB 처리 — 초기화 크롤링 릴리스 (2026-09-27, 서버 레포와 함께)
이번 릴리스는 이전 DB 를 새 구조로 옮기지 않는다. 아래 "앱 업데이트 때 DB 처리" 의 업데이트 로직(`onUpgrade: _migrateLocalDatabase`, `backupBeforeUpgrade`)은
`lib/services/local_db_service.dart` 의 `_open`·`_createImportTargetDb` 에서 **주석으로 남겨 비활성**했다(함수 본체는 다음 스키마 변경 때 다시 켜려고 남김).
- **2026-10-17 앱 DB 18·서버 스키마 7 (현재 기준, 이 아래 v17 설명보다 우선)**: 상세 원본 표 `report_detail_raw`
  (서버 `mysafety_report_detail_raw` 와 같은 6열: `ID`·`raw_zlib`(zlib 레벨 6 압축 BLOB)·`raw_sha256`·`raw_size`·`fetched_at`(UTC ISO8601 밀리초 Z)·`source`).
  - 정규 직렬화(서버 `core/utils/raw_detail.py` 와 같은 규칙, `lib/services/raw_detail.dart`): envelope 전체에서 `result` 객체의 신고자 키 5개
    (`C_NAME`·`C_EMAIL`·`C_PHONE`·`C_PHONE2`·`C_ID`)만 제거 → `jsonEncode`(UTF-8·비ASCII 그대로·공백 없는 구분자) → sha256 → zlib 압축.
    계약 벡터 `contracts/raw-detail-vectors.json`(서버와 바이트 동일)이 Python·Dart 동일 바이트를 고정한다.
    교환·백업은 저장된 BLOB 바이트를 그대로 옮긴다(재압축 금지). 읽을 때는 해제 뒤 sha 대조, 불일치는 손상(조용히 버리지 않음).
  - 저장 시점(서버와 같은 시점·호출 지점 1:1): `StandaloneApiService.fetchReportDetail` 이 envelope 도 돌려주고
    (`result` 는 기존 의미 유지 — 파서 입력은 지금처럼 result), `SyncEngine.captureAndSaveDetail` 이 `upsertReport` 와 같은 트랜잭션에서
    원본을 저장한다(증분/전체 루프 `source='crawl'`·rebuild `'rebuild'`·알림 단건 `'notification'`). 증분/전체/rebuild 루프·알림 단건 모두.
    원본 파일(사람이 보는 사본)은 `Documents/mysafetyreport/raw_details/<ID>.json`(들여쓰기 2칸, 임시 파일→rename) —
    파일 쓰기 실패는 DB 저장을 막지 않고 로그만 남긴다.
  - `_open` 체인: `migrateInPlace`(16→17) → `migrate17To18`(17→18: 업그레이드 전 백업 `<db>.before_v18.<ms>.bak` → 표 생성 → 표·열 대조 →
    버전 → COMMIT, 실패하면 무변경) → `resetLegacyDatabase`(16 미만만 비움). 17 미만 규칙·문구는 유지한다.
    `onUpgrade` 는 체인을 거치지 않은 예외 경로의 안전망(`_refuseLegacyUpgrade`)이다. 죽은 코드 `_migrateLocalDatabase` 는 두되 설명만 갱신했다.
  - 가져오기·복원 버전 검사(서버 `exchange.refuse_other_version` 과 같은 규칙): 지원 범위(서버 6~7, 모바일 17~18)면 같은 업그레이드 로직으로
    올려서 받고(원본 표는 비어 있다 — 최적화 작업이 채움), 더 새 버전은 거절, 더 오래된 버전은 지금처럼 거절한다.
    서버 DB 가져오기는 `mysafety_report_detail_raw` → `report_detail_raw` 를 BLOB 바이트 그대로 옮기고(`_refuseUnknownServerColumns` 에 매핑 추가,
    보존할 신고 없는 원본 행은 거절), 백업 복원·내보내기(파일 복사)·모드 전환(별도 파일·삭제 경로는 표를 함께 지움)도 원본 표를 양방향으로 옮긴다.
    신고 행을 지우는 경로(`removeReportsNotIn`·`clearAll`·전체 비우기)는 원본 행도 같이 지운다.
  - 왕복 검사: 서버 `scripts/dev/db_roundtrip_check.py` 가 서버 7 fixture(원본 2건 포함)로 모바일 가져오기→서버 복원을 돌려
    원본 표 모든 열의 바이트 동일(BLOB·sha 포함)을 확인한다. `test/tool/db_roundtrip_harness_test.dart` 인터페이스는 그대로다.
- **2026-10-11 앱 DB 17**: `reports` 에 `ssnpc_cd`·`ssnpc_type`(안전신문고 분류 코드), `category` 는 5분류
  (`traffic` `parking` `safety` `living` `other`, `lib/services/report_category.dart` — 정본 `contracts/report-categories.json`, 서버와 바이트 동일).
  `_open` 은 `migrateInPlace(path)`(버전 16 → 17 제자리 변환: 백업 `<db>.before_v17.<ms>.bak` → 열 추가 → entry_value 로 분류 다시 정하기 →
  행 수·값 대조 → 커밋) 다음 `migrate17To18`(17 → 18: 상세 원본 표만 추가, 실패하면 무변경) 다음 `resetLegacyDatabase`(이제 16 미만만).
  서버 DB 가져오기는 서버 스키마 6~7을 받는다(6은 원본 표 없이 그대로 받는다. `mysafety_report` 의 category 있는 행 +
  `mysafety_report_body` + 사용자 표 + 7의 `mysafety_report_detail_raw`). category NULL(목록만 본 신고)이 한 건이라도 있으면 앱에 둘 자리가 없어 가져오기를
  거절한다(`_preflightServerPopulation`, 조용히 빼면 그 DB 를 빈 서버에 복원할 때 사라진다). Client 는 `X-SR-Taxonomy: 5` 를 보내야 5분류 응답을 받는다(서버 `core/utils/taxonomy_compat.py`).
  계획: 서버 레포 `docs/plans/2026-10-11-report-taxonomy.md`.
- `_open`: 먼저 `resetLegacyDatabase(path)`. 저장 버전이 1 이상 `dbVersion` 미만이면 **파일을 바꾸지 않고 그 자리에서** 한 쓰기 트랜잭션(`BEGIN IMMEDIATE`)으로:
  버전 재확인(다른 연결이 먼저 끝냈으면 아무것도 안 함) → 남길 자료(감시목록 `sync_meta['watchlist']`, 열 구성이 같은 `geocode_cache`) 읽기 →
  별도 연결의 일관된 사본(`LocalDbService.copyDatabaseConsistent`: 새 파일에 원본을 ATTACH 해 한 읽기 트랜잭션으로 스키마·표·`sqlite_sequence`·`user_version` 을 옮기고 표별 행 수·integrity_check 확인 — `VACUUM INTO` 는 SQLite 3.27 부터라 Android 7~10 에서 실패해 쓰지 않는다) → `<db>.legacy_v<옛 버전>.<epoch ms>.bak`
  (파일 복사가 아니라 WAL 에만 있던 쓰기까지 담는다 — Sol 검토 2, 구형 Android — Sol 재검증 4)
  사본은 가상 표(FTS 등)를 먼저 만들어 그 보조 표는 다시 만들지 않고 원본 행으로 채우며, 인덱스 → 보기 → 트리거 순서(보기의 INSTEAD OF 트리거)로 만든다(Sol 재검증 5).
  비우기도 가상 표를 먼저 DROP 한다.
  → 커뮤니티 dataset 선회전(실패하면 ROLLBACK, 아무것도 안 바뀜) → 표·보기 전부 DROP → `_createSchema` → 남길 자료와
  `sync_meta['legacy_reset']` = `{from_version, backup, kept, dropped, at}` 기록 → `PRAGMA user_version = dbVersion` → COMMIT.
  트랜잭션 동안 다른 연결의 쓰기는 잠김 오류로 실패한다(백업에도 새 DB 에도 없는 쓰기가 생기지 않게, Sol 재검증 1). 열린 DB 의 WAL 삭제·파일 이름 교체는
  SQLite 가 손상 경로로 꼽으므로 하지 않는다(Sol 재검증 3). 데모 DB(`demoDbFileName`)를 비울 때는 커뮤니티 dataset 을 선회전하지 않는다(Sol 재검증 2).
  수정값·중복 판단·메모·신고는 옮기지 않는다(백업에만 남음). 초기화 크롤링이 신고를 다시 채운다.
- `onUpgrade` 는 `_refuseLegacyUpgrade`(체인을 거치지 않고 옛 버전이 여기 오면 `LegacyDatabaseException` 으로 멈춤 — sqflite 는 onUpgrade 가 없으면 옛 구조에 새 번호만 적는다).
- 가져오기 거절(`_refuseOutOfRangeVersion`, 서버 `exchange.refuse_other_version` 과 같은 규칙·문구): 지원 범위(서버 6~7, 모바일 앱 17~18)
  밖이면 `LegacyDatabaseException`(`이전 버전 {서버|모바일 앱} DB(스키마 N)는 가져올 수 없습니다(지원 …). …` / `더 새 버전 …`) —
  스테이징·교체 전에 멈춘다. 범위 안 예전 DB 는 스테이징에서 같은 업그레이드 로직으로 올려서 받는다. Client 모드의 복원은 서버가 같은 규칙으로 409.
- 초기화 크롤링(`lib/community/rebuild/community_rebuild.dart`): 새 설치(`personalDbFacts`: 신고 0건 ∧ `legacy_reset` 없음)는 필요 없음 — 공식 계정이 있으면 완료 기준선
  (`confirmed_at='fresh_install'`)을 적는다. `legacy_reset` 이 있으면 필요하고 안내 화면이 보존 항목 대신 이전 DB 백업·비움 안내(`communityRebuildLegacyText`)를 보인다.
  Client 는 서버 상태의 `required=false` 면 안내 화면을 바로 지나가고, 서버의 `legacy_reset` 을 같은 문구로 보인다.
- 데모(심사용 합성 데이터, `standalone_reports_demo.db`)는 초기화 대상이 아니다: `main.dart rebuildAppliesOnDevice` = Standalone ∧ 데모 아님(첫 데모 로그인이 시드한
  신고 때문에 초기화 화면이 나오지 않게, Sol 검토 4). 판정·안내 화면·동기화 차단 모두 이 조건을 쓴다.
- 일반 동기화 차단: `SyncEngine.rebuildBlocks`(main 이 Standalone 판정으로 설치)가 true 거나 판정이 실패하면 `SyncEngine.start`(초기화 run 제외)가
  네트워크 전에 `rebuildBlockedMessage` 로 끝난다(서버 크롤 409 와 같음). 게이트 통과 직후 공유 대기열 처리도 여기서 막힌다.
- 함께 고친 초기화 결함: 목록이 0건인 계정도 `list_complete=1` 로 완료된다(예전엔 끝낼 수 없었음), 같은 run 재시도의 사전 백업은 지난 사본을 지우고
  다시 만든다(예전엔 대상 파일이 있어 실패), 무결성 검사는 만든 사본에서 한다(예전엔 원본을 검사). 사전 백업도 `VACUUM INTO` 대신 같은 일관된 사본을 쓴다
  (예전엔 Android 7~10 에서 백업이 실패해 초기화 크롤링을 시작할 수 없었다).
- 계약: `contracts/community-ingest/rebuild.md` "이전 버전 개인 DB"(map 레포 원본의 사본).

## 2026-10-17 DB 최적화 작업 — 상세 원본 기반 재파싱 (명세 3절, 서버와 1:1)

서버 `services/db_optimize.py` 와 같은 시점·같은 규칙으로 돈다. 호출 지점 대응은 명세서
`docs/plans/2026-10-17-raw-detail-reparse.md` 3절을 따른다.

- **파서 버전**: `mobile-parser-13`(`lib/community/capture/community_capture.dart`,
  서버 `pc-parser-13`). 첫 실행에 한 번 돈다. 앞으로 파서 로직이 바뀌면 버전만 올리면 된다.
- **메타 키** `sync_meta.detail_raw_optimize` =
  `{"target": "mobile-parser-13", "cursor": "<마지막 처리 ID>", "done": bool, "total": int,
  "stats": {"reused", "refetched", "changed", "events", "forwarded", "skipped": {사유: 건수}},
  "attempts": {신고ID: 이번 회차 시도횟수}, "holds": [<다음 회차 재시도 ID>],
  "round": 0에서 시작·보류로 한 바퀴를 끝낼 때마다 +1·완료 때 0,
  "next_retry_at": "<UTC ISO8601>"(없으면 생략)}.
  서버 `mysafety_sync_meta.detail_raw_optimize` 와 같은 키·같은 모양이다.
  `target`은 서버·모바일 접두사(`pc-`·`mobile-`)를 뗀 세대가 같으면 같은 것으로 본다 —
  한쪽의 partial 메타를 다른 쪽이 가져오면(`target` 세대 같을 때) 보류만 이어서 처리한다.
  고치기 전 모바일이 쓰던 `pending` 키·서버가 쓰던 epoch 초 숫자는 읽기만 한다.
  `target` 세대가 다르거나 `done`이 아니면 시작/이어서 한다.
  `target` 세대가 바뀌었으면 커서·통계·보류를 버리고 처음부터 훑는다. 복원된 DB에 옛 커서가
  가리키는 ID가 없으면 처음부터 판단한다(옛 ID 목록·커서·done 을 새 DB 에 쓰지 않음).
  시도 횟수는 회차마다 초기화한다(명세 7-1). 보류만 남은 채 끝난 회차 다음에는 커서를 비우고
  보류만 다시 시도한다. 쉬면(부분·장애·로그인) 남은 꼬리까지 보류에 넣어 새 바퀴로 넘긴다
  (서버 `_park_partial` 과 같은 자리).
- **시작**: Standalone 앱 실행 때 `DbOptimize.maybeStart` — 할 일 없으면 아무 것도 안 함.
  Client 모드는 부르지 않는다(서버가 함).
  첫 호출은 게이트 통과 뒤 `ReportProvider._startDbOptimizeIfNeeded`에서, 이후 DB 교체
  (백업 복원·서버 DB 가져오기·되돌리기) 완료 뒤(성공·실패 공통 종료)에는
  `ReportProvider.reevaluateDbOptimize`에서 다시 판단한다(Standalone·데모 제외에서만,
  새 DB 의 메타부터 — 서비스층 `LocalDbService.onDatabaseReplaced` 훅 + 설정 화면
  되돌리기/복원 버튼, `DbOptimize` 직접 import 없이 콜백).
  모드 전환 3종(setConfig/setStandaloneConfig/resetConfig)에서는 직접 부르지 않는다 —
  전환마다 게이트가 리셋돼 뒤따르는 onGatePassed() 가 같은 재판단을 수행한다. 전환 직후
  바로 시작하면 백그라운드 독점을 잡아 뒤따르는 백업·복원이 거부되므로 두지 않는다.
  `SyncEngine`이 돌고 있으면 끝난 뒤, 초기화(rebuild) 필요 상태면 초기화 우선(서버 `wait_for_turn`과 같음).
- **DB 교체 중**(백업 복원·서버 DB 가져오기·모드 전환 — `closeDb`가 닫기를 요청하면 다음 신고
  경계에서 멈추고, 교체 뒤에는 새 DB 의 메타부터 다시 판단한다. 매 신고 처리 때 DB 정체
  (개인 DB 경로·커뮤니티 데이터셋)를 확인한다. 닫기로 멈춰도 상태를 정리해 `isRunning`이
  남지 않게 한다(동기화 무한 보류 금지).
- **신고마다(커서 꼬리 + 보류 합집합, ID 순)**: 원본 표 행이 있고 sha가 맞으면 네트워크 없이 저장된 원본의
  `result`로 다시 파싱한다. 행이 없거나 손상이면 `StandaloneApiService.fetchReportDetail`
  (크롤과 같은 요청 간격 300ms·재시도 — 서버 0.3초·3회와 같음. 실패해도 요청 간격을 지킨다.
  API 안의 5회/1초 전송 재시도는 그대로)로
  다시 받아 `source='backfill'`로 원본 표·파일에 저장하고 파싱한다.
  - **실패 처리(명세 7-1)**: 영구 실패는 그 신고가 없음·삭제됨이 분명한 응답(404·410, `not_found`)만이다.
    401·403·419·토큰 만료·로그인 화면 응답은 로그인 문제(auth)로 본다.
    신고 하나의 일시 실패(네트워크·5xx·타임아웃·저장 실패·lease 대기 초과)는 시도 횟수를 쌓고,
    3번째 실패에서 그 신고를 **보류 목록**(메타 `holds`, 서버와 같은 키)에 남기고 이번 회차는 건너뛴다
    (보류될 때 통계 `skipped.retry_exceeded` +1, 서버와 같음).
    `done=true` 는 보류 목록이 비었을 때만 기록한다(`round` 0). 보류 목록만 남은 채 한 바퀴를 끝내면
    상태는 `partial`(실행 중 아님, `round` +1·`next_retry_at` UTC ISO8601 기록)이고,
    다음 기동·동기화 성공 뒤 보류만 다시 시도한다
    (회차마다 시도 횟수 초기화, 회차 사이 간격은 지수 백오프·최대 1시간).
  - **전역 장애(명세 7-1)**: 연속 5건이 일시 실패하거나 로그인 문제가 나면 신고별 시도 횟수를
    늘리지 않고(늘린 분은 롤백) 작업 전체를 쉰다(`outage`/`login_required`, paused 표시).
    신고당 긴 대기는 두지 않는다. 쉬는 동안 다시 시도는 지수 백오프(밑값 60초·최대 1시간,
    로그인 쉼도 지수 — 서버와 같음)와
    "동기화 성공 직후" 두 경로로 한다(`DbOptimize.notifySyncSucceeded` — 메모리 wake +
    `sync_meta.detail_raw_optimize_wake` 영속 표시, 별도 엔진의 성공도 읽는다).
    쉬면 남은 꼬리까지 보류에 넣어 새 바퀴로 넘긴다(서버와 같음).
    파싱 불가(`parse_failed`·`result_not_object`)·신고 행 없음(`no_report`)만 사유를 남기고 건너뛴다.
  - **새 답변이 온 신고(명세 7-2)**: 네트워크로 다시 받은 상세가 저장된 행보다 새 활동을 담으면 —
    상세의 진행 단계(`C_NOW` 를 파서 진행 단계 표(`standalone_parser.mapCNowStatus`,
    서버 `_C_NOW_STATUS` 대응)로 바꾼 값)가 저장된 목록 `상태` 와 다르거나, 파싱한 `답변일` 이
    저장된 `답변일` 과 다르면(NULL 과 빈 문자열은 같음) — 최적화는 그 신고를 **저장하지 않는다**
    (원본 표·파서 열·파일 모두). 대신 일반 크롤 대기 큐(알림·단건 영속 대기열,
    `StandalonePendingQueueStore`)에 넣고 로그에 "새 답변 — 일반 크롤로 넘김" 을 남긴다.
    일반 크롤이 원본 저장·변경 목록·알림·목록 열 갱신을 맡는다. 이 신고는 보류가 아니라
    처리 완료로 센다(`stats.forwarded`). 신고번호가 없는 행의 새 활동은 대기열에도 넣지 않고
    "새 답변 — 다음 일반 크롤에서 처리(신고번호 없음)" 로그 뒤 처리 완료로 센다(저장 없음 —
    원본 표·파서 열·파일 모두). 저장된 원본 재파싱 경로(네트워크 없음)는 해당하지 않는다.
    판정 함수는 서버·모바일 같게, 계약 벡터 `contracts/reparse-new-activity-vectors.json`
    (수정 금지, 서버와 바이트 동일)으로 고정한다.
    (`test/services/db_optimize_section7_test.dart` "7-2 계약 벡터")
  - **엔진 간 배제(명세 7-4)**: 최적화의 "처리 중" 표시는 `sync_meta.detail_raw_optimize_processing`
    (`{"updated_at": epoch ms, "report_id"}`)에 영속으로 두어(매 신고 처리 때 갱신, 120초 만료)
    별도 엔진(알림 백그라운드)도 보게 한다. 신고 1건 처리는 일반 동기화와 같은 영속
    lease(`SyncOperationAdmission`/`personal_sync`)를 잡는다. 다른 엔진이 lease 를 쥐면
    60초까지 기다렸다가 일시 실패로 넘긴다. 캡처(커뮤니티 쓰기)는 개인 DB 트랜잭션 밖에서
    먼저 하고 개인 DB 쓰기는 뒤 트랜잭션에서 한다 — 일반 저장과 같은 잠금 순서다.
    저장 직전 트랜잭션 안에서 그 행의 답변일·처리내용·상태가 lease 안에서 읽은 스냅샷과
    같은지 재확인하고(`ReparseConflict`), 다르면 저장하지 않고 처리 완료로 세지 않은 채
    시도 횟수 증가 없이 보류(`holds`)로 넘겨 다음 회차에 다시 시도한다
    (서버도 같은 재확인·같은 넘김).
- **저장**(`LocalDbService.reparseReport`, 서버 `reports_repo.reparse_one`과 같은 열 규칙):
  파서가 만드는 열만 갱신하고 목록 크롤이 채우는 열
  (상태·신고번호·신고명·신고일·만족도조사여부·별점·별점사유·감시목록)은 손대지 않는다.
  좌표 열(주소정규화·행정구역·위도·경도·지오코딩상태)은 파서가 만드는 값이라 일반 상세 저장
  (`upsertReport`)과 같은 함수(`officialGeoPayload`)·같은 규칙으로 파싱 결과에서 계산해
  쓰기 잠금(트랜잭션) 안에서 쓴다(변경 판정·synced_at·공유 이벤트 판정은 일반 저장과 같게
  좌표를 세지 않음). 사진 촬영 시각 열은 읽지도 덮지도 않는다(다른 작업이 채움).
  화면용 보기(`reports_effective`)가 수정값(`report_override`)을 그대로 다시 얹으므로 override는 유지된다.
  기존 공유 캡처(`capture`, trigger `'reparse'`)를 그대로 타서 공유 payload가 바뀐 신고만 새
  `completed_observation`(source_revision 증가)으로 나간다. 바뀌지 않으면 이벤트 없음.
  공유 입력의 목록 값(상태·신고번호·신고명·신고일·만족도조사여부·별점·별점사유)과 진행 상태·사진 촬영 값은
  쓰기 잠금 안에서 읽은 기존 행으로 채워 일반 동기화와 같은 adapter 입력이 되게 한다
  (DB 목록 열 자체는 갱신하지 않음 — 서버 `REPARSE_CAPTURE_TITLE_COLUMNS`와 같은 규칙).
  사용자가 지운 공유 관측(`deleted_by_user`)은 되살리지 않는다(보충 경로와 같은 검사를
  발급 트랜잭션 안에서 — 서버와 같음).
  `fine_estimate_resend`는 그대로 둔다(확정 판정은 원본 재파싱이 정답 — 기존 "journal amount 보존" 결정은 이 작업에 적용하지 않음).
- **원본 파일이 없으면 만든다.** 진행 로그(단계·건수·건너뜀 사유)를 남긴다. 끝나면 `done=true`.
  작업 예외(`error`)면 동기화 보류를 풀어 대기 요청을 실행하고, 최적화는 다음 기회에 다시
  시도한다(메타는 `done=false` 그대로).
- **크롤과의 순서(명세 7-3)**: 최적화가 **실제로 신고를 처리하는 동안**만(`DbOptimize.blocksSync`)
  수동 동기화(크롤 화면 `SyncEngine.start`)와 알림 동기화
  (`StandaloneAutoSyncService.drainIfPending`)를 뒤로 미룬다.
  `login_required`·`outage`·`partial`·대기 상태에서는 바로 실행한다.
  크롤 화면 로그(`SyncEngine` 이벤트)에 서버와 같은 문구
  "DB 최적화 중입니다. 최적화가 끝난 뒤 크롤링을 시작합니다."를 한 줄 남긴다.
  보류한 수동 동기화 요청은 하나로 합쳐 `sync_meta.detail_raw_optimize_deferred`에 영속한다
  (실제로 시작될 때까지 남기므로 앱 종료 뒤에도 유지, 시작 성공 뒤에 지움).
  알림 drain 보류는 `sync_meta.detail_raw_optimize_deferred_drain` 표시만 남기고, 알림 대기열
  자체는 기존 영속 큐가 맡는다(별도 엔진은 영속 처리 중 표시로 판단한다).
  작업이 어떤 경로로 끝나거나 쉬든(완료·`partial`·`outage`·`login_required`·`error`)
  보류한 수동·단건 넘김 큐 요청을 배출한다(서버도 전체 크롤 보류를 같은 경로에서 배출).
  모든 동기화 종료 경로(`SyncEngine.start`·알림 drain 끝)에서도 영속 보류가 남아 있으면
  시작한다(`DbOptimize.notifySyncFinished` — 실제 처리 중이면 계속 보류, 재진입 방지).
  동기화가 성공으로 끝나면 쉬는 최적화를 깨워 재판단한다(`notifySyncSucceeded`).
  실제로 시작됐을 때만 보류를 지운다: busy·거절(게이트 미확인·초기화 대기·공유 저장소 확인
  실패)·취소면 유지한다(유실 없음).
  이중 시작 방지는 started 표시 없이(서버와 같음): 시작 성공 뒤에 보류 기록을 지우고,
  지우기 실패는 진단 기록만 남긴다. 드물게 다음 훅·실행에서 한 번 더 시작될 수 있으나
  요청 유실보다 낫다. 시작 실패·busy·거절·취소·앱 종료면 보류는 남아 다음에 시작한다.
  최적화가 이미 `done`인데 앱이 재시작돼도 기동 경로에서 영속 보류를 꺼내 시작한다.
  크롤링 상태 UI(크롤 창의 진행/중지 버튼)에 넣지 않는다. 사용자가 취소할 수 없다.
  서버 종료·앱 종료 뒤에는 커서부터 이어서 한다. 앱이 뒤로 가도 가능한 범위에서 이어 하고,
  앱이 죽어도 다음 실행에 이어서 하면 된다.
- **표시**: `MaintenanceService.localJobs()`에 작업 `db_optimize`를 추가한다
  (`label` "DB 최적화 중입니다…", `done`/`total`, `stage`, `log` 최근 50줄 — 서버 `status()`와 같은 필드).
  `stage` 는 `running`·`waiting_crawl`·`waiting_rebuild`·`login_required`·`outage`·`partial`·`done`·`error`.
  `partial`(보류만 남음, 실행 중 아님 — 정비 `active=false`)은 표시줄에 "보류 N건, 다음 재시도 시각"
  정도로 조용히 보인다(자동 숨김 없음 — 다음 회차·완료·중단 때 바뀜, 무기한 실행 중처럼 보이지 않음).
  `MaintenanceJob`에 `stage`·`log`·`finishedAt`을 추가했다(기존 필드·의미 불변, 추가만).
  `widgets/maintenance_status_bar.dart`에 같은 작업·로그를 보이고 탭하면 로그 시트.
  작업 예외(`error`)는 '작업 완료'가 아닌 '오류'와 로그로 보인다(서버 표시줄과 같음).
  `error` 상태로 처음 마운트돼도 보이고, 다음 상태 변화 전까지 유지한다(6초 자동 숨김은
  완료만). 마지막 최적화 오류는 `sync_meta.detail_raw_optimize_last_error`에 영속해 앱을
  새로 열어도 표시줄에 보이고(`DbOptimize.restorePersistedError` — `ReportProvider.init`
  의 실제 DB 열기 뒤에 복원; 위젯 initState 에서는 DB 를 열지 않음 — 시험 FakeAsync
  zone 에서 정적 캐시 비동기 초기화가 영원히 대기하므로), 재시도 시작·완료 때 해제한다.
  Standalone은 로컬 작업, Client는 서버 상태 API(`/api/v1/maintenance/status`)의 추가 필드를 읽는다
  (필드 없으면 예전처럼 보인다 — 구서버 호환).
  **코드 대조 정정(2026-10-25, 완료 표시)**: 이번 처리 목록(커서 뒤 꼬리·보류·재시도)의
  대상이 0건이면 시작/완료 표시·로그 없이 공통 완료 경로의 메타만 기록한다. `done=true`,
  `round+1`, 통계·커서·보류 및 완료 뒤 대기 요청 배출 규칙은 바꾸지 않는다.
  처리 대상이 있던 회차는 변경 건수가 0이어도 표시한다. 표시줄은 살아 있는 위젯 동안
  `(key, finished_at)`으로 완료를 한 번만 6초 표시하며 주기 확인·앱 복귀·추가 로그는
  다시 띄우거나 수명을 연장하지 않는다. 로컬 최적화·사진 작업은 UTC ISO8601 완료 시각
  (소수 초 포함)을 남긴다. Client도 같은 표시 규칙을 사용한다. 완료 시각 없는 구서버는
  새 running/paused 상태를 관측한 경우에만 다음 완료를 허용한다(진행 상태를 놓친 회차는
  구분할 수 없음). 오류·보류와 다른 작업 완료가 함께 있으면 6초 뒤 완료만 숨긴다.
  모바일 DB 업그레이드(17→18 등)는 시작 화면이 먼저 그려진 뒤(`main` 2단계 `runApp`의
  1단계 `StartupLoadingApp`) `ReportProvider.init` 때 실제 DB 열기에서 수행하고, 시작 화면
  하단에 "DB 최적화 중입니다…"와 단계 로그(백업·표 생성·버전)를 보여 준다. 시작 화면은 상태 변경
  (`DbOptimizeState.revision`) 때마다 다시 그린다.
  업그레이드 단계 로그는 최적화 작업 로그에도 이어 남긴다
  (`LocalDbService.upgradeLog` → `DbOptimizeState`, 서버 `record_migration_event`와 같은 자리).
- **시험**: `test/services/db_optimize_test.dart` — 서버 `tests/test_db_optimize.py`와 대응
  (커서 이어하기, 원본 있음→네트워크 없이 재파싱, 원본 없음→가짜 응답 재수신·저장·파일,
  로그인 필요 멈춤·재개, 건너뜀, 파서 열만 변경·override 유지, 바뀐 건만 공유 이벤트,
  done이면 noop, 최적화 중 수동·알림 동기화 대기·로그·자동 시작, 상태 표시 필드,
  Client 모드 서버 필드 읽기·없을 때 호환), 위젯 시험(표시줄·로그 시트·시작 화면 업그레이드 표시).
  `test/services/db_optimize_review7_test.dart` — 서버 `tests/test_db_optimize_review7.py`와
  대응하는 Opus 판정 7건 재현(복원 경합·버전 상향·일시 실패 재시도·삭제 관측 미발급(실제 캡처 경로)·
  보류 합침·영속·1회 시작·좌표 쓰기·사진 보존·error 해제·시작 화면 실제 경로 — 수정 전 실패 확인).
  `test/services/db_optimize_sol_r2_test.dart` — Sol 재검수 R2 5건 재현(2단계 runApp 시작
  화면·교체 완료 재판단·동기화 종료 보류 재시도·성공 뒤 삭제/삭제 실패 진단·표시줄 오류 첫
  마운트·영속·재시작 복원 — 수정 전 실패 확인).
  `test/services/db_optimize_section7_test.dart` — 배포 전 검토 7절 재현(계약 벡터·실패 분류·
  503→partial·연속 실패→outage·토큰 만료→login_required 쉼·게이트·동기화 성공 뒤 재개·
  새 답변 넘김·lease 경합·저장 직전 재확인·백오프 상한·partial 표시 — 수정 전 실패 확인).
  `test/services/db_optimize_sol_r7_test.dart` — Sol R7 대조 검수 재현 9건
  (partial·완료 메타 모양, 서버 형식 partial 메타 holds 이어 처리, 옛 pending·숫자 시각 하위호환,
  3번째 실패 보류, partial·outage 쉼 경로 배출, 신고번호 없는 새 활동, 지수 백오프 밑값·상한 —
  수정 전 실패 확인).

## 2026-10-17 원본 보기 — 모바일 화면·Client API 사용 (명세 4절)

서버 `web/routers/api_route.py::get_report_raw_detail`,
`services/raw_detail_service.py` 는 읽기 전용 참고(모바일이 바꾸지 않음).
표시하는 JSON 은 신고자 키 5개가 이미 빠진 저장 원본 그대로다.

- **Client API 사용**(`lib/services/api_service.dart::fetchRawDetail`,
  경로 상수 `ServerContract.rawDetailPath(id)` = `/api/v1/reports/{id}/raw-detail`,
  추가만·기존 응답 불변): 200 → `{id, fetched_at, source, raw_sha256, json}`
  (`json` 이 객체가 아니면 손상으로 취급), 404 → [RawDetailMissing]
  (없음·ID 이탈 — "아직 원본이 없습니다(DB 최적화가 채웁니다)"),
  409 → [RawDetailCorrupt](손상 안내). 그 밖의 상태·네트워크 오류는 그대로 던져
  화면에서 "다시 시도"한다.
  ID 는 `Uri.encodeComponent` 로 경로에 넣는다(슬래시 이탈 시도가 경로를 깨지 않음).
- **신호 게이트**(`ServerContract.supportsRawDetail` — `capabilities` 에
  `raw_detail_v1` 이 있고 `raw_detail_version == 1`,
  `ReportProvider.rawDetailSupported`): Standalone 은 로컬 DB라 항상 참,
  Client 는 서버가 이 신호를 알릴 때만 참. 구서버·신호 모름 상태에서는
  신고 상세 시트의 "원본 응답" 동작을 숨긴다(모르는 동안 예전처럼 보인다).
- **Standalone 읽기**: `LocalDbService.getDetailRaw` → `report_detail_raw` 행이
  없으면 없음, `decompressAndVerifyRawDetail` 실패(zlib 해제·sha 불일치)나
  JSON 복원 실패면 손상. 읽을 때 재압축하지 않는다.
- **화면**(`lib/screens/raw_detail_view_screen.dart`): 신고 상세 시트
  (`lib/widgets/report_detail_sheet.dart`, '안전신문고 앱에서 보기' 근처)의
  "원본 응답" 동작 → 전체 화면 JSON 보기. 들여쓰기 2칸·고정폭,
  검색(일치 강조·다음·이전·건수, 대소문자 무시), 전체 복사, 공유(임시 `<ID>.json`),
  가로 스크롤 없이 줄바꿈(긴 본문 문자열 고려), 360px·라이트·다크,
  시맨틱 레이블(동작·건수·복사·공유·다시 쓰기).
  로딩/없음/손상/오류(재시도) 상태를 구분한다.
- **"파일로 다시 쓰기"**(Standalone만):
  `writeRawDetailFile(reportId, sanitized)` 로 DB 원본을
  `Documents/mysafetyreport/raw_details/<ID>.json` 에 재생성한다
  (임시 파일→rename, ID 검증 규칙 유지 — 어기면 쓰지 않고 안내).
  Client 에는 이 동작이 없다(원본 파일은 서버 웹의 파일 탐색기가 맡는다).
- **설정 '데이터 관리' "원본 응답 폴더"**(Standalone만, Client 는 서버 웹의
  파일 탐색기): `AppRoutes.openRawDetails` → 기존 파일 탐색기
  (`FileBrowserScreen.initialSubdir = AppStoragePaths.rawDetailsSubdir`)를
  `raw_details` 에서 연다. 안의 파일은 기존 탐색기 규칙(보기·공유·삭제)을 따르고,
  폴더 자체는 삭제할 수 없다(`isProtectedRawDetailsDir` — 서버 파일 탐색기의
  raw_details 삭제 금지와 같은 규칙, UI 에 폴더 삭제 수단은 원래 없다).
- **서버와 다르게 한 점**: 모바일 Client 에는 다시 쓰기·원본 폴더 항목이 없고
  같은 서버의 웹 화면을 쓰게 한다(모바일이 서버 파일을 직접 쓰지 않음).
  raw_details 폴더 삭제 금지는 양쪽이 같다.
- **시험**: `test/services/raw_detail_api_test.dart`(200·404·409·비객체·그 밖 상태·경로),
  `test/widgets/raw_detail_view_test.dart`(표시 조건 Standalone/Client capability 유무,
  정상 표시·검색·복사, 없음·손상·네트워크 오류 안내, 다시 쓰기, 설정 항목·폴더 열기,
  360px 라이트/다크 오버플로 없음).

## 2026-09-27 신고 자료의 주인 = 카카오 계정 (서버·모바일 함께)

사용자 결정: 카카오 로그인은 필수, 카카오 로그아웃은 신고 자료를 지운다, 다른 사람의 DB 는 가져오지 못한다.
- 키 `kakao_member_id`: 서버 `mysafety_sync_meta`, 모바일 `sync_meta`. 값은 카카오 회원번호 원문(숫자 문자열, GoTrue `identities[provider=kakao]` 에서 읽음 —
  `user_metadata` 는 쓰지 않음). 스키마·버전 변경 없음(key/value 행 하나). 교환 때 다른 sync_meta 키와 같이 그대로 옮긴다 —
  서버 레포 `scripts/dev/db_roundtrip_check.py` 가 S0·M1·S2·M3 네 DB 모두 같은 값인지 따로 확인한다(`[owner]`).
- 쓰는 때: 게이트가 처음 통과할 때(주인 표시가 없을 때만), "신고 내역 지우고 이 계정으로 시작". 지우는 때: 카카오 로그아웃·위 전환(자료와 함께).
  `start.py --reset` 은 이 키를 남긴다(같은 사용자의 초기화).
- 가져오기·복원(서버 `exchange.restore`, 모바일 `importFromServerDb`·`replaceFromBackup`): 버전 검사 바로 뒤·무엇이든 바꾸기 전에 파일의 주인을 본다.
  없거나(이 기능 전 DB 포함) 지금 로그인한 계정과 다르거나 로그인 계정 번호를 모르면 거절(서버 409 `ForeignDatabaseRefused`, 모바일 `ForeignDatabaseException`).
- 카카오 로그아웃이 비우는 범위 = 이전 DB 초기화와 같다: 서버는 `admin_users`·`api_keys`·`mysafety_watchlist`·`mysafety_geocode_cache` 유지,
  모바일은 감시목록(`sync_meta['watchlist']`)·`geocode_cache` 유지. 백업은 만들지 않는다. 크롤링·동기화·지도 변환 중이면 거절(아무것도 안 바꿈).
- API: `POST /api/v1/community-auth/disconnect` 는 **삭제**(사용자 결정 "경로 삭제", 코드 주석 처리). 폰에서 서버의 카카오 로그인을 풀 수 없다.
  상태 DTO 의 로그인 후보에 `is_different_data_owner`(하위호환 추가). 게이트 상태에 `db_owner_mismatch` 추가.

## 앱 업데이트 때 DB 처리 (2026-09-25) — 2026-09-27 부터 비활성(위 절)
- DB 를 열 때 sqflite 가 저장된 버전을 보고 `_migrateLocalDatabase` 로 `LocalDbService.dbVersion`(현재 15)까지 올린다. sqflite 가 이 과정을 한 트랜잭션으로 돌려 실패하면 통째로 되돌아간다.
- 올리기 전에 `LocalDbService.backupBeforeUpgrade` 가 DB 파일을 `<db>.pre_v<옛 버전>.<epoch ms>.bak` 로 복사한다(버전 없이 열어 WAL 을 합친 뒤 복사, 새 설치·이미 최신이면 건너뜀, 최근 3개 유지). 앱 데이터 폴더 안이라 앱을 지우면 함께 지워진다.
- **이전 버전 앱으로 되돌리면 새 DB 를 열지 못한다**: 구조는 추가만 했지만 sqflite 가 버전 번호가 내려가는 것(onDowngrade 없음)을 막는다. 되돌릴 때는 `.pre_v<그 앱의 버전>` 백업을 원래 이름으로 바꾸거나, 앱 데이터를 지우고 다시 동기화한다(Standalone) / 서버에서 다시 받는다(Client).
- 앱 백업 복원(`replaceFromBackup`)은 따로: 종류·버전 확인 → 임시 사본 업그레이드·검사 → `.bak` 남기고 교체. 새 앱이 만든 백업은 거부한다.

## 2026-09-25 서버↔모바일 동등성 검수(G17)로 맞춘 규칙
- DB v15: 옛 상태 보정(`_normalizeLegacyProcessingStates`)을 서버 `_normalize_processing_layers` 와 같게(NULL 은 '' 로 비교) 다시 적용하고, 서버 `repair_car_numbers` 와 같은 차량번호 복구(`*` 가 든 번호를 저장된 본문 원문으로 다시 뽑기)를 한 번 돈다. 가져오기·복원은 값을 바꾸지 않는다(왕복 무손실).
- 상세 저장(`upsertReport`): 본문 원문 종류 `report_body`, 새 원문이 비면 기존 유지, 원문 내용·종류 중 하나라도 바뀌면 변경(서버 `_save_raw`). 반환값 `({isNew, changed, syncedAt})` 으로 동기화가 변경 알림을 판정한다 — 서버 reports_repo 와 같은 기준(신규 / 추적 열·category·entry_value·원문 변경). 처리상태가 바뀌면 '처리변경', 그 밖엔 서버와 같은 '변경'. payload 에 `notification_kind`·`change_reason`·보완 필드·`synced_at`, 순서는 서버 `_report_change_sort_key` 와 같게.
- 변경 판정 열 목록 = 계약 `change_tracked.columns`(서버 `CHANGE_TRACKED_COLUMNS` 와 같은 목록, 양쪽 테스트).
- 파서: 빈 문자열 주소(`RN_ADRES`·`SPLMNT_RN_ADRES`)는 다음 후보로, `C_NOW` 는 "10.0" 같은 소수 표기도 읽음(서버 `int(float())`).
- 통계 법규 선택지는 연도·취하 제외·대표건 적용 후, 법규 필터 전 행에서(서버 `get_agency_stats`).
- 옛 중복군 상태·대표건 모드 변환은 서버 `_LEGACY_STATUS_MAP` 과 같게(`normalizeDuplicateStatus`/`normalizeRepresentativeMode`).
- 전체 재동기화는 사라진 신고 정리를 중복군 재계산보다 먼저 한다.
- 계산 동등성 하네스 `test/tool/logic_parity_harness_test.dart` — 서버 `scripts/dev/logic_parity_check.py` 가 호출(평소 flutter test 에서는 건너뜀).

## 공식 신고 위치 (현재 dev)

PC 저장소 `scripts/debug/extractor.py`가 저장한 `testresults/*_api_raw.json` 7건에서 `result.C_A_W`(위도)와 `C_A_E`(경도)가 확인됐다. 완료된 보완의 `SPLMNT_C_A_W/E`가 유효하면 보완 좌표를 쓴다. 보완 주소가 바뀌고 좌표 쌍이 유효하지 않으면 이전 위치를 새 주소에 붙이지 않는다.

- 위도 32~39.5, 경도 124~132의 유한한 쌍만 기존 `reports.위도`·`경도`에 저장한다. 반올림·소수점 절사는 하지 않는다. 좌표가 없으면 두 열 모두 NULL이다.
- `주소정규화`는 공식 주소의 공백 정리값, `행정구역`은 빈 문자열, `지오코딩상태`는 좌표가 있으면 `ok`, 주소만 있으면 `not_found`다. 이 열 이름은 서버와 DB를 교환하기 위해 유지한다.
- 재동기화는 같은 주소여도 좌표를 덮어쓴다. 사용자가 고친 표시 주소는 공식 좌표를 바꾸지 않는다. Client·Standalone 지도는 저장된 좌표를 읽고, 커뮤니티 공유는 저장 전 공식 상세 응답 좌표를 읽는다.
- 커뮤니티 wire `location.source="geocode"`는 기존 입력 계약의 좌표 있음 표시값이다. 보완으로 바뀐 좌표는 재동기화할 때 새 `completed_observation`으로 전달된다. 카카오 REST 주소 변환 키는 필요하지 않다.

## registry 2026-09-29.1과 통계 키 전환 (2026-09-29)

- `shared/agency-region-registry`(스키마 v2, 지도 레포 정본과 바이트 동일)를 asset 으로 번들한다:
  manifest·links·index·legacy·institutions·region_events(vectors·provenance·data-sources 제외).
  **정본 이전(2026-10-25)**: 목록의 정본과 빌드·검증·전파 도구는 PC 레포에서 지도 레포(`safetyreport-community-map`)로 옮겼다.
  갱신은 지도 레포에서 빌드한 뒤 `scripts/agency_registry/sync.py --to <이 레포>` 로 받고 `check.py --repos <지도> <이 레포>` 로 확인한다
  (절차: 지도 레포 `.agents/skills/cm-agency-registry/SKILL.md`). 이 레포에서 목록 파일을 직접 고치지 않는다.
  스냅샷 안 `schema.md` 의 "빌더는 safetyreport 에 있다" 문장은 다음 목록 빌드 때 지도 레포에서 고친다(바이트 계약이라 문서 한 줄 때문에 바꾸지 않았다).
- 통계(기관·담당자 표, 지도 브레이크다운·기관수)의 묶음 기준이 표시 이름에서 `agency_stat_key` 로
  바뀌었다(서버와 같은 규칙·같은 동점 정렬). 출력 행·breakdown에 `agency_key` 추가.
  원문 `처리기관`·`처리기관코드`는 덮어쓰지 않으며, 과거 신고는 조회 시 새 registry 로 다시
  계산된다(재크롤링 없음). DB 스키마 변경 없음(version 16 유지).
- 성능 주의(2026-09-30): registry 해석은 신고 행마다 UI isolate 에서 불린다. 벤더 복사본
  (`lib/services/agency_registry.dart`)은 링크 색인과 (코드, 이름)별 결과를 스냅샷 객체에 캐시한다.
  정본 `resolve.dart` 처럼 호출마다 links 전체로 색인을 만들면 신고 3천 건에서 ANR 이 난다.
  캐시는 스냅샷 수명과 같다(asset 번들이라 실행 중 불변). 실행 중 registry 를 교체하는 기능을
  만들면 새 스냅샷 객체로 바꿔 캐시가 함께 버려지게 한다. 시작 때 JSON 해석은 `compute` 로 한다.

## 2026-09-29 기관 표시 옵션 폐지

Standalone은 저장된 `standaloneNormalizePolice`를 읽거나 적용하지 않는다. Client는 서버의 호환용 `normalize_police` 값을 무시한다. 기관코드 registry가 신고 표시와 통계의 현행명·통계 키를 항상 계산하며, 미확정 기관은 원문 이름을 유지한다. DB 원문 `처리기관`·`처리기관코드`는 바꾸지 않는다.

2026-10-18: 변경 알림 Map(서버 `crawl_changes`·`/crawl/results`, 앱 `SyncEngine.reportToChangeMap`)에도 `처리기관코드`가 들어간다. 서버 payload에는 `agency_name_current`도 함께 온다. 알림 카드·알림 기록·로컬 푸시는 `changeMapAgencyDisplay()`(registry → `agency_name_current` → 원문)를 쓰고, Kotlin `WsService`는 `agency_name_current`를 먼저 쓴다. `Report.fromJson`은 registry로 풀지 못하면 `agency_name_current`를 쓴다. 모두 표시 전용이며 DB 저장·교환 값은 원문이다.

### 코드 대조 정정 — 대용량 가져오기/중복

서버 title/detail 또는 legacy merge, raw/entry는 128행 native JOIN 페이지로 읽는다. 가져오기 전체 raw Map과 중복 inventory 전량 보관을 제거했다. 교환 컬럼/NULL/수정값은 그대로이며 파생 digest/revision 표는 원문을 보관하지 않는다. 중복 staging·원자적 교체·백업 수명은 [bounded reads](bounded-reads.md)를 따른다.


## 종료 이벤트 재연결 복구

서버 `/ws/events`의 추가형 `event_id`와 `connected.data.latest_event_id/replay_gap/cursor_reset`을 사용한다. `WsService`는 서버/API key 설정 scope별 커서를 `after`로 보내고 이미 처리한 종료 이벤트를 건너뛴다. `PrefsInbox.put`의 terminalCursor 인자로 이력과 커서를 같은 Editor commit에 저장한다. 저장 실패는 1013 재연결로 복구하며, 오래된 이벤트가 서버의 256개 보존 범위를 벗어나면 현황 확인 알림을 표시한다. crawl_finished의 outcome succeeded/partial/failed/cancelled/unknown을 구별하고 결과 불명을 성공으로 표시하지 않는다. 기존 event payload와 DB 교환 schema는 유지한다.

SharedPreferences의 disk commit 실패는 메모리 변경을 되돌리지 않는다. PrefsInbox는 정상 history/cursor를 한 commit으로 쓰고 실패하면 이번 새 history 키·잘린 기존 history·기존/부재 cursor만 메모리에 복구한 뒤 오류를 전달한다. WsService는 오류 후1013으로 재연결하여 아직 저장하지 못한 terminal을 건너뛰지 않는다. OS 알림 표시 자체의 exactly-once를 보장하는 계약은 아니다.

## 신고 지도 핀 기준 pin_basis (2026-10-05)

- 근거: [핀 기준 명세](../plans/2026-10-05-map-pin-basis.md) §1·§3. 정본 벡터 `contracts/map-pin-basis-vectors.json`(서버와 바이트 동일). DB 스키마·저장 좌표·교환 형식 변경 없음.
- 주소키 = `trim(주소정규화)`, 비면 `trim(위반장소)` (`COALESCE(NULLIF(trim(주소정규화),''),trim(위반장소))`).
- Standalone `LocalDbService.computeReportMapStats` / `computeReportMapMissingGroups` 에 `pinBasis`(기본 `'coords'`, `'address'` 외 모두 coords).
  address 모드는 같은 주소키 신고들(연도·분류·중복 모드·필터 적용 뒤 모집단)의 유효 공식 좌표 중 가장 많이 나온 (위도,경도) 쌍(동률이면 위도 작은 것→경도 작은 것)을 effective 좌표로 쓴다.
  유효 좌표 판정은 기존 지도 것과 같고(`_validMapCoordinate` ≒ SQL typeof·범위), DB 원값은 바꾸지 않는다.
  meta geocoded/missing 건수·bounds 거르기·셀 묶기·좌표 없는 목록이 모두 effective 기준이다. 캐시 키(metaKey/cacheKey)와 meta(`pin_basis`)에 핀 기준을 포함한다.
  대표 좌표는 모집단 읽기 뒤 Dart(`resolveMapPinBasis`)에서 계산해 TEMP 표(`sr_pin_rep_*`)로 SQL 과 조인한다 — 기기 SQLite window 함수에 의존하지 않는다.
- Client `ApiService.getReportMapStats` / `getReportMapMissingGroups` 에 `pinBasis`(기본 coords). address 일 때만 `pin_basis=address` 쿼리를 붙인다(구 서버는 무시하므로 하위호환, coords 는 기존 요청과 바이트 동일). 서버 경로 상수는 그대로.
- 지도 화면 `report_map_screen.dart`: 필터 바에 "핀 기준" ChoiceChip 2개(위도·경도/주소, 분류 선택과 같은 화면 상태 유지) + 주소 모드 안내
  "같은 주소의 신고를 한 핀으로 묶고, 그 주소에서 가장 많이 신고된 공식 좌표에 표시합니다." 바꾸면 지도·좌표 없는 신고 목록을 다시 읽는다.
  `ReportMapMeta.pinBasis`(구 응답에 없으면 coords).
- 테스트: `test/map_pin_basis_test.dart`(벡터 effective 좌표·건수·점 집합·좌표 없는 그룹 수/건수·구성원), 지도 위젯 토글 확인 1건.
- 후속 A(§5, 2026-10-05): meta `address_groups` 를 서버 정의와 같게 — effective 좌표가 있는 신고의 서로 다른 (위도, 경도, 주소키) 조합 수(주소키 빈 신고도 `(lat,lng,'')` 로 셈, `pin_basis=address` 면 effective 좌표 기준). 벡터 expected(coords 6, address 4)를 `test/map_pin_basis_test.dart` 에서 확인한다.
- 후속 B(§6, 2026-10-05): Standalone 칸 점(`_MapCellAccumulator.toJson`)의 `address`/`address_count`/`region` 을 `contracts/map-cluster-label-vectors.json` 규칙대로 낸다(정본은 벡터 description).
  주소키=`trim(주소정규화)`, 비면 `trim(위반장소)`. `address_count`=비지 않은 주소키 종류 수. 대표 주소키=신고 수 최다(동률이면 문자열 작은 것).
  `address`=대표 키 신고들의 비지 않은 `trim(위반장소)` 중 최소값, 없으면 대표 키, 키가 하나도 없으면 `''`.
  `region`=0곳 `'주소 정보 없음'` / 1곳 `address` / 2곳 이상 `'{address} 외 {N-1}곳'`. 점에 `address_count` 추가(하위호환, `ReportMapPoint.addressCount` 없으면 0).
  칸 `cluster` 판정은 기존 그대로(묶음 점 탭=확대 유지). 새 region 이 마커 라벨로 새지 않도록 `mapPointRegionName` 은 실제 주소 보유 묶음 점에 `''`을 돌려 마커 라벨 `'N건 묶음'`을 유지하고, `'주소 정보 없음'`은 일반 문구로 취급한다. 화면 범위 합성 셀(`visibleMapCells`, 주소가 일반 문구)은 기존처럼 region 을 보인다.

### 코드 대조 정정 — Android 업데이트 백업과 소유자 보호 (2026-10-06)

- 이전 DB 초기화 백업은 `copyReadOnlyDatabaseSnapshot(sourceSnapshot: txn)`으로 원본 잠금을 이미 가진 트랜잭션에서 읽는다. 대상 파일만 별도 연결로 열어 128행씩 복사·값/타입 대조, 스키마·rowid·sequence·버전 보존 및 integrity_check를 수행한다. 원본을 다시 열거나 ATTACH하지 않는다. 원본 트랜잭션은 백업 완료→커뮤니티 dataset 회전→초기화가 끝날 때까지 유지하여 중간 쓰기 유실을 막는다. 앞의 별도 읽기 연결/ATTACH 설명은 이 경로에는 적용되지 않는다.
- 소유자 검사 실패는 `local_db_unavailable`와 인증 실패 사유를 구분한다. CommunityStore 열기에 실패하면 연결과 실패한 Future를 해제하여 재시도한다.
- DB 소유자를 확인할 수 없는 로그아웃은 삭제하지 않고 세션만 닫는다. 먼저 DB 밖 SharedPreferences에 `communityOwnerQuarantined=true`를 영속 기록한다. 이후 실제 소유자 표시가 있는 자료는 해당 계정만 접근하고, 주인 없는 자료는 `quarantined`로 차단하여 명시적인 자료 비우기/새 계정 시작을 요구한다. 비우기 성공 후 보호 표시를 해제한다. 게이트가 막힌 동안 writer 등록/업로드는 허용하지 않는다. 정상 소유자 로그아웃의 자료 삭제 및 다른 계정 자료 보존 규칙은 유지한다.
- PC `services/community_gate.py`도 주인 확인 실패를 차단한다. PC `services/community_account_ops.py:logout`은 여전히 DB 주인 읽기 예외를 `OperationRefused`로 처리하여 로그아웃도 막는다. PC에도 세션만 닫는 복구를 제공하려면 별도의 영속 보호 표시와 회귀 테스트가 필요하다. 이번 모바일 변경은 PC 코드를 수정하지 않는다.

## 공식 계정과 개인 DB 소유권

안전신문고 로그인 ID와 그 해시는 개인 DB에 저장하지 않는다. 로그인 ID는 기존 설정
`standaloneUsername`에서만 읽으며, `datasetKeyForOfficialId`로 계산한 해시와 중앙
`status.official_account.dataset_key`를 대조한다. 등록 시 서버의 양방향 1:1 거절도 적용한다.

- 모바일 백업 복원, 직전 DB 되돌리기, 서버 DB 가져오기, 파일 자동 판별, pending import의
  주인 검사는 **카카오 회원번호만** 사용한다. 같은 카카오라면 다른 안신 계정 시절의 백업 및
  안신 계정 정보가 없는 옛 백업도 허용한다. 카카오 주인이 없거나 다르면 기존대로 거절한다.
  최종 교체 직전에도 카카오 계정·설정 세대·대상 경로를 재확인한다.
- 개발 중 사용했던 `official_account_key`는 생성하거나 소유권 판정에 읽지 않는다.
  배포 이력이 없으므로 별도 제거 마이그레이션은 없다. 기존 파일의 임의 메타 왕복 보존 계약은 유지한다.
- 설정 ID가 바뀌거나 서버 바인딩이 후보 ID와 다르면 경고 → Documents/mysafetyreport
  (실패 시 Download/mysafetyreport)의 `standalone_backup_<microseconds>.db` →
  SQLite 일관 스냅샷·무결성 검사 → pending 기록 → 중앙 공유자료 삭제/바인딩 해제 확인 →
  community dataset rotate → 개인 자료·감시목록 비우기 → 새 설정/연결 순서다.
  백업 또는 서버 해제 확인 실패 시 개인 자료를 지우지 않는다.
- `official_account_change_pending=true`는 계정 정보 없는 중단 상태값이다. 해제 응답 유실/중간 종료 시
  명시적인 재시도 전까지 진입·동기화를 막는다. `official_account_restart_required=true`는
  성공 후 새로 시작 안내를 유지한다. 두 키에 ID/해시를 쓰지 않는다.
- Client→Standalone: resetConfig는 카카오 세션을 비우지만 루트에서 카카오 재인증 후 공식 로그인을
  진행한다. 가져오기 전 설정/서버 기준 계정 변경 절차를 확인하고, 가져오기를 끝낸 뒤 모드를 활성화한다.
  같은 준비를 두 번 수행해 방금 가져온 자료를 비우지 않도록 후보 ID를 Provider 메모리에만 보관한다.
  가져오기에는 공식 ID가 필요 없다. 성공/명시적 버리기 전에는 pending 액션을 제거하지 않는다.

### 코드 대조 정정

사용자 r2 정정으로 개인 DB 공식 계정 해시와 복원 거절 규칙을 제거했다. PC 교환 DB에
`official_account_key`를 요구하지 않으며 스키마/임의 메타 보존 계약도 변경하지 않는다.

### 코드 대조 정정 — 전체 재동기화와 완료 기준선 (2026-10-25)

- 전체 재동기화는 공유 사본의 데이터셋 ID를 바꾸지만 이미 끝낸 분류 갱신을 무효화하지 않는다.
  `CommunityRebuild.rotateForFullResync`는 바로 전 데이터셋의 같은 `required_version`·`source_account_namespace`에
  `completed` 또는 `completed_with_gaps`가 있을 때만 새 범위에 완료 기준선을 기록한다. 새 설치·PC 가져오기 기준선도
  기존 완료 행이므로 해당한다. 회전과 기준선 삽입은 같은 트랜잭션이며 삽입 실패 시 모두 롤백한다.
  전체 재동기화가 끝나거나 중간에 중지되어도 이미 끝낸 다시 불러오기 사실은 유지된다. 미완료를 성공으로 바꾸지는 않는다.
- 2.6.0에서 이미 회전한 경우 `required()`가 현재 ID와 `dataset_history`를 같은 트랜잭션에서 읽는다.
  기존 이력은 **떠난 데이터셋**의 ID를 시간순 배열에 적으므로, 마지막 항목의 `reason == full_resync`일 때 그 ID만
  완료 근거로 쓴다. 더 먼 조상을 검색하거나 다른 사유 회전을 건너뛰지 않는다. 계정이 비었거나 버전·계정이 다르면 적용하지 않는다.
  현재 범위에 실행·중단 등 미완료 작업이 있으면 checkpoint를 보존하고 기존 재개 동작을 유지한다.
- 저장 형식: 기존 `community.db.rebuild_jobs`에 `state=completed`, `phase=done`, `list_complete=1`,
  `confirmed_at=full_resync_carry`, `counts_json={"baseline":"full_resync_carry"}`를 기록한다.
  기준선 run ID는 `baseline-<UUID>`로 만들어 같은 밀리초의 다른 범위 기록이 충돌하지 않게 한다.
  이는 전체 수집 성공·건수 표시가 아닌 **이전 분류 갱신 완료의 기준선**이다.
- `dataset_history`의 키·배열 형식, community 스키마 버전, 개인/교환 DB, PC 계약, 중앙 manifest와 업로드 payload는 그대로다.
  기존 코드도 `state=completed`를 읽으며 `confirmed_at` 문자열은 기존 기준선 표식과 같은 로컬 진단 값이다.
  새 설치/PC 가져오기/계정 변경/DB 교체의 독립 판정과 실제 다시 불러오기 안내 문구는 유지한다.

### 코드 대조 정정 — Standalone 초기화 중단 복구 (2026-10-08)

- 초기화 화면은 `RebuildCoordinator`가 DB 경로·dataset·공식 계정·Provider 세대별로 보유한 `CommunityRebuild`에 연결한다. 화면 종료는 작업 종료가 아니다. 계정/자료 범위가 바뀌면 이전 작업에 중단을 요청하고 실제 종료 뒤 해제한다. Client의 서버 job 경로는 사용하지 않는다.
- 저장된 `running`/`preparing_backup`/`awaiting_confirmation`/`committing`만으로 실행 중으로 판단하지 않는다. 로컬 실행 Future가 없고 `rebuild`·`personal_sync`의 유효한 lease가 없을 때 같은 run을 `paused`로 바꿔 재개를 제공한다. 기존 버전이 남긴 유효한 lease는 강제로 삭제하지 않는다(기존 rebuild 최대 30분, personal_sync 10분). 새 rebuild lease는 2분·30초 갱신이다. 다른 작업의 유효한 lease가 있으면 종료 확인 상태와 재조회 수단을 제공한다.
- 초기화 전체가 `SyncOperationAdmission`을 사용한다. 같은 실행의 SyncEngine 진입은 같은 Zone에서 재사용한다. 재개 연타는 하나의 Future를 공유한다. 소유권/자료 세대를 외부 응답 후 확인하고, capture는 community 트랜잭션 안에서, 개인 DB 저장은 community lease를 잠근 동안 검증한다. 중단 요청은 기존 Future가 끝나기 전 잠금을 해제하거나 새 작업을 시작하지 않는다.
- 수집 무진행 5분(백업 15분)은 중단 요청으로 바꾼다. 전체 신고 수집의 총시간 제한은 아니다. 게이트 확인은 45초, 공유 목록 사전 확인은 2분으로 제한한다. DB 쓰기/기존 수집 Future를 단순 timeout으로 버리고 새 쓰기를 시작하지 않는다. 네트워크 요청은 기존 요청별 timeout을 따른다. 저장소 자체가 응답하지 않는 경우는 종료 확인을 유지하며, 프로세스 재시작 후 lease와 checkpoint로 복구한다.
- `rebuild_items`를 집계하여 이전 시도를 포함한 성공/영구 실패/재시도/대기 건수를 표시한다. 목록 완료 체크는 실제 `list_complete`가 기준이며, 엔진은 목록 페이지와 상세 처리마다 `updated_at`을 기록한다. 상태 저장은 해당 필드만 UPDATE하여 엔진 checkpoint를 오래된 메모리 행으로 덮어쓰지 않는다. 준비/검증 중 화면 재조회가 실행 객체의 상태를 덮어쓰지 않게 한다.
- 최초 백업은 integrity_check 후 재사용한다. 새 백업은 별도 임시 파일을 검증하고 소유권 확인 뒤 최종 이름으로 바꾼다. DB job에 경로를 기록하기 직전 종료된 경우에도 이미 완성된 사본을 재사용한다. 사본이 없거나 손상되면 부분 수집 DB를 원래 백업인 것처럼 덮어쓰지 않고 중단한다.
- 검증 checkpoint는 재수집 없이 재검증하며 영구 누락 수락은 계속 사용자 명시 동의가 필요하다. 소유자·계정·게이트·목록 완전성·staging·작업 소유권 검증은 유지한다.
- (2026-10-11) Standalone 은 더 이상 이 화면에 머물지 않는다 — 안내 한 번 뒤 메인으로 가고 `StandaloneRebuildRunner` 가 같은
  `CommunityRebuild` 를 백그라운드로 진행한다([community-gate.md](community-gate.md) "Standalone 백그라운드 진행"). 이 화면은 대시보드
  카드의 '자세히' 로 연다. 실행 전체를 `LocalDbService.runBackgroundWork` 로 등록해 백업·준비·반영 단계에서도 파일 교체가 거절된다
  (예전에는 수집 단계만 등록돼 있었다).
- rebuild의 로컬 수집 종료는 공유 업로드 완료를 기다리지 않는다. 영속 outbox를 기존 업로더가 처리하고, 완료 시 해당 run의 공유 전송 대기 건수가 있으면 별도 안내한다. 서버 장애를 수집 성공으로 바꾸거나 전송 대기 자료를 삭제하지 않는다. 개인/교환 DB 스키마, 공유 payload, 버전 값은 변경하지 않는다.

### 코드 대조 정정 — Standalone 재시도와 준비 오류

- 다시 불러오기에서 재시도 가능한 상세 오류가 5건 연속이거나 한 신고에서 누적 5회이면 수집을 멈춘다. 실패한 신고는 재시도 대기로 보존하고, 앱을 다시 열어도 사용자가 **이어서 진행**을 눌러야 재개한다.
- 공유 목록 요청은 `ManifestResult`로 원인을 반환한다. `busy_upload_lease`는 업로더의 잠금을 건드리지 않고 `waiting_retry`로 저장한 뒤 15초마다 재시도한다. 점검·429·5xx·네트워크 오류는 15·30·60·120·300초 뒤 다시 시도하고 이후 간격은 5분으로 유지한다. 횟수 소진으로 준비 필요에 고정하지 않는다. 기존 `manifest_unavailable` 작업도 일시적 실패로 읽어 다음 앱 실행에 같은 run으로 재개한다.
- `busy_upload_lease`의 재시도 간격은 경로마다 다르다. 업로드 제어기는 다른 실행이 잡은 임대를 `busy_other_run`으로 보고 5초 뒤 다시 본다(60초 쿨다운으로 바꾸지 않는다). WorkManager 업로드 작업은 살아 있는 임대를 만나면 그 임대의 `until + 요청 간격`에 다음 작업을 예약하고, 임대가 없거나 죽은 소유자면 30초 뒤에 본다. 다시 불러오기 작업의 15초 재시도는 그대로다.
- 로그인·동의·연결 조치가 필요한 오류와 무결성 실패는 `prerequisites_required`에 원인을 따로 저장하고 자동 재시도 타이머를 만들지 않는다. 화면의 다시 시도와 재개는 게이트 `refreshNow(silent: true)` → 공유 연결 등록·활성화 확인 → 목록 요청 → 기존 작업 재개 순서다. 사용자 일시정지와 영구 누락 확인 대기는 자동 재개하지 않는다.
- HTTP 상태·구조화된 서버 코드·request_id는 `meta.rebuild_manifest:<run_id>`에 기록한다. 오류 본문·계정·연결 ID·인증 토큰은 기록하지 않는다. `server_completed`의 전체 페이지 세대·건수·중복·범위·잠금 검증은 그대로 유지하며 실패를 성공으로 처리하지 않는다. 기존 서비스 공통 `CloudAvailability` 쿨다운은 유지하므로 재시도 타이머가 깨더라도 HTTP 전송은 쿨다운이 끝난 뒤일 수 있다.
- 작업 충돌은 `rebuild`·`personal_sync` lease 중 가장 늦은 실제 만료 시각에 5초를 더해 예약한다. 만료 정보가 없으면 60초 뒤 확인하며 최대 15회 재시도한다. 갱신된 잠금은 매번 다시 읽고, 잠금을 강제로 해제하지 않는다. 만료 조회 실패나 횟수 소진 시 예약을 끝내고 사용자 재시도를 안내한다.
- 대시보드 카드·상세 화면에는 실제 타이머가 있을 때만 자동 재시도 대기를 표시한다. 수집 시작 전 실패도 재시도 예약 시각을 일반 알림으로 전한다(작업 잠금 대기는 횟수도 표시). 예약 종료 시 중단 안내와 수동 재시도 경로를 남긴다.
- 예약과 횟수는 현재 앱 프로세스의 실행기에 속한다. 프로세스 종료 뒤에는 다음 앱 실행 때 저장된 작업으로 재개 여부를 다시 판정한다. 타이머를 프로세스 밖에서 실행하는 별도 서비스는 아니다. 수동 재시도는 횟수를 초기화하며, 계정·자료 범위 변경이나 객체 해제 뒤 도착한 이전 조회 응답은 새 예약을 만들지 않는다.
- 초기 준비의 저장소 열기·범위 조회 오류는 필요 없음(`null`)과 구분한다. `StandaloneRebuildGate`가 오류 화면과 '다시 시도'를 유지하고 준비 전체를 재실행한다. 다른 계정의 DB는 기존 계정 복구 화면을 유지한다.
- (2026-10-17 정정, 사용자 제보 — 판정 실패 화면에서 막혔고 캐시 삭제 뒤 정상) 판정 오류를 `classifyDbFailure`(`lib/services/db_failure.dart`)로 저장공간 부족(SQLITE_FULL·ENOSPC)·DB 잠금(SQLITE_BUSY/LOCKED)·그 밖으로 나눈다.
  저장공간 부족이면 앱 캐시를 정리(`CacheHygiene.run(aggressive: true)`)하고, 잠금이면 2초 기다린 뒤 한 번 자동으로 다시 판정한다. 실패는 로그로 남기고 화면에 오류 내용(앱 경로는 `<app>/`로 가림)과 복사 버튼을 보인다.
  오류 화면(`RebuildPrepareFailureScreen`)에서 '기존 자료로 들어가기'로 판정 없이 메인에 들어갈 수 있다. 그때 일반 동기화는 `SyncEngine.rebuildBlocks`가 계속 판정하며 확인 실패도 막는다(fail-closed). 안내·다시 불러오기 시작은 다음 실행 때 판정한다.
  '앱 완전히 종료'는 프로세스를 끝내 같은 프로세스에서 멈춘 백그라운드 엔진의 잠금까지 정리한다(저장공간 부족일 때는 보이지 않음).


## 과태료 금액 오타 해석

`범칙금_과태료` 원문과 DB 교환 값은 보존한다. 정상 정수/천 단위 쉼표·점 표기는 그대로 읽는다.
깨진 구분자 묶음은 구분자를 제거한 숫자와, 첫 묶음(1~3자리)을 유지하고 뒤 묶음을 3자리로 맞춘 숫자만 후보로 만든다.
짧은 묶음은 끝에 0을 붙이고, 긴 묶음은 3자리 뒤가 모두 0일 때만 그 0을 지운다(다른 숫자는 바꾸지 않는다).
기존 fine_estimate 금액표(기본·2시간 가중)와 위반 조항별 법정 금액표의 합집합에 후보 하나만 일치할 때 확정으로 읽는다.
일치 없음/복수 일치/사용 가능한 규칙·조항 없음은 금액 미확인이며 기존 추정 대상 판정으로 이어진다. 범칙금에는 과태료 규칙을 적용하지 않는다.
PC는 `services/fine_estimate.py`, 모바일은 `lib/services/fine_estimate.dart`가 숫자 판정 정본이다. 통계·업로드는 신고 맥락을 함께 넘긴다.
공유 시험 벡터는 `fine_amount_typo_vectors.json`이며 합성 후보 집합과 실제 법정 집합 모두에서 복수 일치 방어 조건을 검사한다.
파서 버전 pc-parser-7/mobile-parser-7은 기존 규칙·파서 버전 기반 재전송 경로를 다시 실행한다.
재전송은 journal 최신 payload의 추정 필드만 재계산하며, 확정 금액의 파서 보정은 새 상세 관측을 수집할 때 반영한다.
상세 화면의 보정값/원문 표기는 표시용이며 DB에 쓰지 않는다.

### 코드 대조 정정 — 금액 판정 입력과 토큰 경계

| 항목 | 정정된 계약 |
|---|---|
| 숫자 토큰 | `[0-9,.]+` 전체를 통계·업로드·표시가 공유한다. 앞/뒤 쉼표·점은 버리지 않고, 빈 묶음은 미확인으로 처리한다. |
| 판정 입력 | category, entry_value, ssnpc_cd, ssnpc_type, 신고명, 위반법규, 차량번호, 사진_첫촬영, 사진_끝촬영, 발생시각을 함께 넘긴다. 모바일 Report 변환은 fineRecordForReport가 정본이다. |
| 코드 우선순위 | 분류 코드가 있으면 메뉴보다 우선한다. 일반 주정차 메뉴 + EP-03은 fire_lane 500000원, 코드가 없으면 parking 40000원이다. 통계·업로드·목록/상세·추정 금액 내보내기 모두 같다. |
| 규칙 버전 | 양쪽 RULE_VERSION/ruleVersion은 2026-10-13.2. 파서 버전은 pc-parser-7/mobile-parser-7을 유지한다. 공유 벡터와 커뮤니티 계약 벡터·MANIFEST도 함께 변경한다. |
| 재전송 범위 | PC `_backfill_payload`, 모바일 `refreshFineEstimate`는 journal의 `amount`를 보존하고 `fine_estimate`만 재계산한다. 버전 상승만으로 과거 공유 확정 금액을 보정하지 않는다. PC의 종전 “로컬 값으로 payload를 만든다”는 설명을 이 코드에 맞춰 정정한다. 2026-10-16: 추정 판정은 일반 캡처와 같은 `estimateIfUnknown` 을 개인 DB 현재 원문(범칙금_과태료·위반법규 포함)에 적용하되, 그 원문의 지금 금액 판정(confirmed_won·kind·disposition)이 journal 과 같을 때만 — 아래 "재전송·사진 보충의 추정 판정" 절. |
| 저장·표시·내보내기 | DB와 내보내기의 확정 원문은 보존한다. 목록/상세만 해석한 보정값을 쓰고, 상세에만 원문 보조를 붙인다. 미확인 금액의 추정은 같은 상세 줄에서 별도로 표시한다. |

추정 과태료 업로드는 아직 미릴리스다. 코드 우선 적용으로 추정액·payload 해시가 바뀌는 범위는 있지만,
이미 배포된 추정값을 다시 보내야 하는 추가 부담은 없다. 기존 버전 기반 재전송 경로와 해시 멱등성은 유지한다.

### 기존 자료 재전송의 동시성·삭제 경계

`fine_estimate_resend`는 일반 동기화와 같은 `personal_sync` lease를 확보한 뒤 개인 DB 행을 읽는다.
잠금이 사용 중이면 완료 표시 없이 다음 실행에 맡기며, capture 발급 트랜잭션과 완료 표시 직전에 소유권을 확인한다.
`runBackgroundWork`로 DB 파일 교체와도 수명을 맞춘다. `report_latest`가 가리키는 journal이 `deleted_by_user`이면
후보에서 제외하고, 후보 조회 후 삭제될 경우를 위해 발급 트랜잭션에서도 다시 검사한다. 새 실시간 수집의 규칙은 그대로다.

### 코드 대조 정정 — 재전송의 최신 관측 보존

재전송은 발급 트랜잭션 안에서 같은 로컬 데이터셋·신고의 `source_revision`이 가장 큰 journal payload를 읽는다.
재공유로 계정별 과거 이력이나 `report_latest` 포인터가 달라도 최신 관측이 기준이다.
개인 DB에서는 ID와 추정 입력(접수 메뉴·분류 코드·차량번호·사진 시각·발생시각·신고명, 2026-10-16부터 범칙금_과태료 원문·위반법규 포함)만 읽는다.
**`fine_estimate` 이외의 payload 필드와 신고번호는 그대로 보존**한다(2026-10-16 이전에는 법규도 journal payload 를 썼다 — 아래 절로 정정).
확정 금액이 있거나 과태료가 아니거나 추정 규칙이 없으면 추정 필드를 제거한다.
동일 payload면 계정 문맥이 달라도 새 이벤트를 만들지 않고, `detail_status`의 상태·관측 시각도 갱신하지 않는다.
`personal_save_state`가 pending/failed여도 보충을 허용하며, 개인 DB의 과태료 문구로 후보를 제한하지 않는다.
동의·계정 문맥·삭제 차단·기존 커서와 완료 표시는 유지한다. 스키마·개인 DB 원문은 변경하지 않는다.


### 재전송·사진 보충의 추정 판정 (2026-10-16, PC와 1:1)

- `refreshFineEstimate`(PC `_backfill_payload`)는 `buildPayload` 와 같은 추정 레코드(`_fineRecord`, category 는 분류 코드·접수 메뉴로 계산)와
  같은 `estimateIfUnknown` 을 개인 DB 현재 행에 적용한다. 위반법규는 어댑터 단계에서 `primaryLaw` 로 대표 법규만 고른다(`adapterInputFromResendRow`,
  일반 캡처는 `buildAdapterInput` — PC `build_adapter_input` 과 같은 호출 지점. `buildPayload` 는 계약 벡터대로 정리·60자 자르기만 한다).
- 단, 개인 원문을 지금 규칙으로 읽은 `(confirmed_won, kind, disposition)` 이 journal 최신 payload 와 같을 때만 적용한다. 다르면(개인 저장 지연,
  금액표 보정으로 확정 금액이 새로 읽힘) 추정을 싣지 않고 기존 추정을 걷어 낸다. 예: 일반 주정차 + 제32조 + `과태료: 120,0000원` 의 옛 journal(추정
  40,000/2026-10-13.1)은 추정을 걷어 내고 새 규칙 버전 추정을 붙이지 않는다. `과태료 40,000원`·`과태료: 40,000원(감경…)` 은 추정 없음,
  `과태료: 0원`·`범칙금 및 과태료 처분`·`경고 및 과태료 부과` 는 일반 캡처처럼 추정 있음. 공통 사례 `test/fixtures/community_backfill_vectors.json`(PC와 바이트 동일).
- 재전송은 journal 금액(`amount`)을 보존한다는 결정은 그대로다. 확정 금액 갱신은 다음 실시간 상세 수집이 맡고, 그 전까지는 추정 없이 남는다.
- 재전송 관측은 PC 와 같이 `personal_save_state='saved'` 로 표시한다.
- 사진 보충(`MaintenanceService._fillOne`)은 촬영 시각을 저장한 뒤 `refreshFineEstimateFor(id)` 로 그 신고의 공유 추정만 다시 계산한다(PC `photo_capture_time.fill_one`
  과 같은 자리, 재전송 완료 표시와 무관). 공유 캡처가 실패해도 촬영 시각은 남기고 `SyncEngine.queueCaptureRetry(id, 'photo_backfill_capture_failed')` 로 S-03 재시도
  의도에 넣어 다음 증분 동기화가 공식 상세를 다시 읽게 한다. 의도 기록까지 실패하면 `LocalDbService.clearPhotoCapture` 로 방금 저장한 촬영 시각을
  되돌리고 false 를 돌려줘 다음 훑기가 다시 시도한다(2026-10-17, PC 롤백과 같은 의미). PC 는 한 트랜잭션 롤백이지만 모바일은 촬영 시각 저장과
  공유 갱신이 따로라, 되돌리는 쓰기까지 실패하면(로컬 DB 쓰기 실패가 세 번 겹친 경우) 촬영 시각이 남고 종결된 신고라면 그 신고의 공유 추정이 자동으로 고쳐지지 않는다(잔여 한계). 삭제(`deleted_by_user`)된 관측은 기존 capture 의 삭제 차단으로 되살리지 않는다.

| 종전 | 현재 |
|---|---|
| 추정은 journal `amount.kind=='fine'` 이고 `confirmed_won==null` 일 때, 법규는 journal | 일반 캡처와 같은 함수를 개인 원문에, journal 금액 판정과 같을 때만 |
| 사진 보충은 촬영 시각만 저장(공유 추정 갱신 없음 — PC와 달랐음) | 저장 뒤 그 신고의 공유 추정 갱신, 실패 시 재시도 의도 |
| `buildPayload` 안에서 `primaryLaw` 호출(계약 벡터 실패) | `buildAdapterInput`·`adapterInputFromResendRow` 에서 호출 |

중복차량 조회의 `normalize_plate` 보조 SQLite 연결은 DB 경로·SQL·인자만 전달한 별도 isolate에서
열기·정규화·조회·행 변환·닫기를 수행한다. 실패 때도 닫으며 호출자의 DB 수명 보호가 작업 완료까지 유지된다.
페이지 조회 TEMP 매핑의 `max_report_no`는 원본처럼 NULL을 허용한다. 신고 DB 스키마·원문·교환 계약은 바꾸지 않는다.

## 이륜 번호판 정규화와 추정 규칙 버전

| 규칙 버전 | 의미 |
|---|---|
| `2026-10-12.1` | 금액 오타 정리 규칙. 지역+시군구 이륜 번호판은 정규화되지 않아 승용등으로 추정하는 회귀가 있었다. |
| `2026-10-13.1` | 지역 필수 이륜형을 인식한다. `경기도군포시다2671` → `경기군포다2671`, 차종 `이륜`, 금액군 `이륜등`. 주정차는 추정 없음, 일반도로 버스전용차로는 40,000원. |

지역은 기존 사전의 긴 이름을 먼저 적용한다. 지역 뒤 시군구는 한글 1~3자이며 별도 `시/군/구` 접미 한 글자를 제거한다.
한 글자 지명 자체는 제거하지 않는다. 숫자 앞 마지막 한글은 용도 글자로 고정해 지명 분할을 추측하지 않는다. 접미 제거 뒤에도 두 글자 이상 지명이 `시/군/구`로 끝나
재정규화 결과가 달라지는 복수 접미 해석은 모호하므로 제외한다. 약칭과 지명 첫 글자가 다시 지역 정식명으로 읽히는 경우도 제외한다
(예: 지명 `도봉`의 `경기도도봉다1234`는 줄인 정규형 `경기도봉다1234`가 다시 긴 지역명 `경기도`+지명 `봉`으로 읽혀 정규형이 안정되지 않으므로 제외한다.
반면 원문 `경기도봉다1234` 자체는 긴 지역명을 먼저 적용해 `경기도`+`봉` → `경기봉다1234`로 인식한다. 코드: PC `services/plate_normalize.py`, 공유 벡터 `plate_normalize_vectors.json`).
지명 사전으로 오타를 교정하지 않으며, 지역 없는 `여수사6361`·`천안차2711`은 제외한다.
경계는 지역 앞과 숫자4 뒤에서 검사한다. 서로 다른 후보가 두 개 이상이면 미인식이다.
원문 차량번호·확정 금액은 그대로 보존하며 정규화된 값은 차종 판정과 중복차량 묶기에 사용한다.

규칙 버전이 달라지면 기존 재전송 완료 표식이 만료된다. 최신 journal payload의 추정만 재계산해
주정차의 잘못된 추정을 제거하고 버스전용차로 50,000원을 40,000원으로 교정한다.
다른 payload 필드는 유지한다. 재전송 완료 뒤 동일 버전으로 다시 실행하면 중복 이벤트를 만들지 않는다.
지도 수집기는 `rule_version`을 길이 제한 문자열로 받으므로 새 버전 허용 목록 변경은 필요하지 않다.
기존 중앙의 오계산은 각 PC·모바일이 업데이트 후 재전송해야 고쳐진다. SQL은 앱 추정을 임의로 다시 계산하지 않는다.


### 위반 조항별 법정 금액표

- 원문: [도로교통법 시행령, 시행 2026-10-02, 대통령령 제36728호](https://www.law.go.kr/LSW/lsInfoP.do?lsiSeq=290387&efYd=20261002).
  [별표 6](https://www.law.go.kr/LSW/flDownload.do?flSeq=169705915&bylClsCd=110201)(별표 개정일 2025-03-18),
  [별표 7](https://www.law.go.kr/LSW/flDownload.do?flSeq=169705941&bylClsCd=110201)(별표 개정일 2020-12-01).
  시행령 시행일과 별표 개정일은 서로 다르다. 작성일 2026-10-13. 원문 PDF SHA-256도 JSON metadata에 저장한다.
- PC `services/data/traffic_fine_table.json`, 모바일 `assets/data/traffic_fine_table.json`은 바이트 동일하다.
  44개 조, 세부 항·호와 상위 합집합 포함 110개 조회 키. 각 키의 `amounts`는 차종별 원 단위 집합,
  `references`는 `별표번호:행번호`, `includes`는 상위 조·항에 합산한 확인된 하위 조항이다.
  원문이 차종별로 나누지 않은 정액·기간 가산액은 `차종무관`에 두고 행위자/적용 범위를 `notes`에 기록한다.
  제50조제4항은 `개인형이동장치`로 별도 구분하여 승용·승합·이륜 금액에 섞이지 않게 한다.
  `제160조제3항`은 부과 근거이지 위반행위 조항이므로 조회 키가 아니다. 감경·체납 가산금·별표 8/10 범칙금은 제외한다.
- `제14조5항`/`제14조제5항`, 공백, 법률명 생략을 정규화한다. 조 및 호의 `의2`는 보존한다.
  다른 법률, 복수 조항, 미확인 하위 조항을 상위 조항으로 추측해 연결하지 않는다.
  항 생략 시에는 표에 명시한 상위 집합만 조회한다(예: 제25조의2는 확인된 제1항·제2항의 합집합).
- `legal_fine_amounts`/`legalFineAmounts`는 기존 `_RULES`의 기본·2시간 가중 금액을 유지하고 해당 위반 조항의
  차종별 일반·보호구역·속도 구간·2시간 가중 금액을 합친다. 번호판 미상은 그 조항 전 차종,
  화물의 4톤 경계·긴급차 원차종 미상은 승용등+승합등을 사용한다. 추정 함수의 기존 차종 선택은 바꾸지 않는다.
  표로 보호구역 여부나 실제 부과액을 계산하지 않으며, 오직 깨진 숫자의 두 후보 대조에만 쓴다.
- 정상 형식 금액은 표와 달라도 그대로 읽는다. 깨진 숫자는 후보 중 정확히 하나만 집합에 포함될 때 읽는다.
  0개 또는 2개 일치면 원문/금액 미확인을 유지한다. 제23조의 `40,0000` → `40,000`.
  실제 법정 집합에도 모호성이 있다: 별표 6 제10호의3(법 제50조의3제6항)은 10만원부터 500만원까지
  10만원 단위 기간 가산액이므로 `100,0000`의 10만원/100만원 후보가 모두 맞아 보정하지 않는다.
- `_RULES`, `classify`, `estimate`의 대상 유형·추정 금액은 그대로다. 다만 보정 성공으로 금액 미확인 여부가 바뀐다.
  제23조는 추정 규칙 없이 확정 4만원이 되고, 일반 주정차+제32조 `120,0000`은 기존 추정 4만원 대신 확정 12만원이 된다.
  따라서 양쪽 규칙 버전 `2026-10-13.2`로 기존 재전송 경로를 재실행한다. 파서 버전은 pc-parser-7/mobile-parser-7 유지.
  커뮤니티 observations 벡터의 규칙 버전·canonical JSON·해시·MANIFEST는 PC/모바일 사본만 변경한다.
  지도 저장소 정본 반영은 통합 담당자가 수행해야 한다.
  **재전송 한계:** 기존 backfill은 journal의 `amount`를 보존하므로 과거 공유된 금액 미확인을 보정하지 않는다.
  화면·로컬 통계와 새 상세 관측의 payload에는 즉시 적용되고, 과거 공유 금액은 새 상세 관측 때 반영된다.
- Python은 모듈 기준 경로로 JSON을 읽고 PyInstaller 데이터 옵션에 포함한다.
  모바일은 `tool/generate_traffic_fine_table.py`가 같은 JSON 전체를 `traffic_fine_table.g.dart`에 그대로 넣는다.
  동기 함수·백그라운드 isolate에서 초기화 순서 없이 사용하며 Flutter asset 비동기 로딩은 필요 없다.
  `--check`와 시험이 원본 JSON/생성 문자열/벡터의 SHA-256 일치를 검사한다.
- PC `web/routers/filters.py` → `fine_corrected_text`에는 위반법규가 이미 전달된다.
  Client 페이지 API는 위반법규를 포함한 원문 필드를 반환하고 `ApiService.getReportsPage` → `Report.fromJson` → `law` →
  `fineRecordForReport`로 전달한다. 목록 `ReportCardMetaItem.fine` → `fineTextForReport`, 상세 `_fineField` →
  `correctedFineText`를 사용한다. 화면 보정값·상세 원문 보조 표기만 달라지며 DB/내보내기 원문은 보존한다.

## Client 서버 검색 v1

AppMode.server의 조건 검색·전체 5분류 목록은 `/api/v1/app/config`의
`capabilities: [...,"report_search_v1"]`와 `report_search_version:1`을 모두 확인한 뒤
`GET /api/v1/reports/{category}/search`를 사용한다. 제품 버전·protocol 3·DB schema는 변경하지 않는다.
`category`는 5개 분류 또는 `all`. 파라미터는 `search_version=1`, `filter`(JSON 객체),
`offset`(결과 기준), `limit`(최대 200), `dedupe=canonical|raw`이다.

`ReportFilter.toSearchJson()`이 모든 필터를 전송한다. 문자열 키는 name/reportNumber/id/ratingCause/agency/
manager/carNumber/law/location/fine/supplementCount/reportContent/processContent/pollStatus 및
reportDate·occurDate·responseDate·occurTime 각각의 Start/End이며, ratings/statuses는 문자열 배열,
excludePolice/onlyPolice는 bool이다. 빈 조건의 의미·쉼표 OR/`&` AND·Unicode 소문자 부분 검색·
리터럴 `%`/`_`·법규 완전 일치·`__없음__`·별점 `__none__`·NULL·날짜/시각 경계는 기존
`ReportProvider.matchesFilter`와 같으며 양쪽 `contracts/client-search-vectors.json`으로 대조한다.
기관은 현행 registry 표시명, 상태는 canonical 표시값을 사용한다.

서버는 정확 판정과 중복 대표건 투영 후 신고번호 DESC/ID DESC 순서로 total·페이지를 같은
DB 스냅샷에서 구한다. COUNT 캐시는 없다. 응답은 기존 페이지 필드에 `search_version`, `filter` echo,
`server_ms`를 더하며, 모바일은 버전·조건·분류·offset·limit·dedupe를 검증한다.
full report(본문·처리내용·첨부·보완 포함)를 받아 기존 상세/편집 흐름을 유지하고,
`all`의 각 행 category를 임의로 덮지 않는다.

ReportProvider의 in-flight key는 epoch/revision/dedupe/category/offset/limit/**직렬화된 조건**을 포함한다.
한 소비자의 취소가 다른 소비자의 공유 요청을 끊지 않는다. LocalPagedReportList의 generation/sequence와
epoch/revision 검증으로 과거 검색 응답을 버리며 최대 3페이지 보관·다음 한 페이지 prefetch만 한다.
서버·키·계정·모드 전환은 `_resetDatasetView`에서 capability/페이지 in-flight를 무효화하고,
설정 갱신은 capability를 다시 반영한다. 같은 서버 주소에서 업그레이드한 경우 설정 새로고침으로 확인한다.

capability의 성공적인 미제공은 기존 `scanClientReports` 경로를 사용한다. 원본 200건씩의
취소 가능한 순회, 전체 정확 total 및 결과 400건 window를 유지한다.
인증/timeout/5xx, 새 검색 경로 404 또는 echo/버전 오류를 구버전으로 처리하지 않는다.
페이지 API까지 없는 서버에는 기존 업데이트 필요 오류를 표시한다.
임의 Dart predicate가 있는 `FilteredListScreen`의 대시보드 드릴다운 및 rating scope는 기존 정확 순회로
명시 분리한다. 조건 없는 단일 분류는 기존 `/page` 제한 조회를 유지한다. Standalone SQL 검색은 변경하지 않는다.
PC 계약을 먼저 배포하고 모바일을 갱신한다. Kotlin ServerContract에도 검색 capability/version 상수를
공유하지만 네이티브 백그라운드 작업에서 이 API를 호출하지 않는다.


## 명시 과태료 금액 문법 확대 (2026-10-14)

답변에서 과태료에 직접 연결된 정수 원·쉼표/점 묶음·정수 만원, 선택적 콜론·소괄호와 전각 숫자/구분자를 읽는다. Python `services/fine_amount_syntax.py`, Dart `lib/services/fine_amount_syntax.dart`는 같은 `contracts/explicit-fine-vectors.json`을 검증한다. 만원은 원 숫자로 환산해 기존 `범칙금_과태료`의 `과태료: N원` 형식으로 전달한다. 기존 공통 금액 파서의 손상 숫자 후보 보정·차종/법정 금액 대조는 그대로다.

상한·조건부 금액, 서로 다른 금액(감경 전후 포함)은 명시액 채택을 보류한다. 여러 값 중 첫 값이나 합계를 쓰지 않는다. 정수 만원만 추가하며 소수 만원·혼합 한글 단위·역방향 금액 문장은 미지원이다. 실제 데이터의 조건부 역방향 금액과 포상금은 채택하지 않는다. 범칙금/벌점 우선순위는 유지한다. 내부 None과 숫자0은 구분하지만 기존 외부 계약(숫자 읽기 실패도0,0은 추정 대상)은 변경하지 않는다.

처분을 결정하는 메뉴·수용 정책, 법규 인식, 최소 추정의 유형/금액/RULE_VERSION은 변경하지 않는다. 확정액을 읽으면 기존 통계·업로드 경로에서 추정 합계에 포함하지 않는다. 파서 버전만 pc-parser-8/mobile-parser-8로 올린다. 기존 버전 기반 재전송은 journal의 amount를 보존하고 fine_estimate만 재계산하므로 과거 답변을 자동 재파싱하거나 금액을 수정하지 않는다. 새 상세 수집에 적용되며 과거 값 보정은 별도 승인한 재파싱이 필요하다.

2026-10-16 보완: 상한·조건 문맥은 금액이 속한 절에만 적용한다. 절은 문장 끝(줄바꿈, `。`, `다.`/`요.` 등)과 금액 뒤 연결어미(`며`, `으나`, `지만`, `는데`, `였고/했고/하고/되고` 뒤 쉼표·공백)로 나눈다. 따라서 같은 문장의 다른 절(`부과할 예정이며, … 자진납부하는 경우 20% 감경`, `부과하였으며 이에 불응할 경우 가산금`)이나 다른 줄의 일반 안내(`※ 위반 시 20만원 이하의 과태료`)는 앞의 명시액을 거절하지 않는다. 금액 앞의 조건(`기한 내 납부하지 않을 경우, 과태료 50만원`)과 미래 조건(`다시 적발될 시`, `적발되면`, `~할 시`, `~하면`)은 그 절의 금액을 보류한다. 다른 금액은 그 금액의 절이 상한·조건 안내이거나 조건 때문에 건너뛴 과태료 금액일 때만 무시하고, 감경 후 금액처럼 다른 확정 금액이 보이면 계속 보류한다. 공백은 Python·Dart 공통 명시 집합(U+001C-U+001F, U+0085, U+FEFF 포함)을 쓰고, 숫자 15자리를 넘는 토큰은 금액으로 읽지 않는다(Python `int()` 자릿수 제한 예외 방지, 양쪽 None). 제공 백업 15,804행에서 명시 금액 변경 0행, Python/Dart 차이 0행.

2026-10-17 보완(독립 검수 반영): 10-16 절 범위 규칙은 그대로 두고 두 경우만 좁게 더했다. (1) 금액 절에 `예정`이 있고 `으나`·`지만`·`는데`로 끝나며, 바로 다음 문장(종결 마침표·`。`·쉼표로 끝나지 않는 줄의 줄바꿈까지)에 미부과 결정(`부과하지`, `부과할 수 없`, `부과가 불가·어렵·곤란`, `부과를 취소`; `불가피` 제외)이 있으면 그 금액을 건너뛴다(`부과할 예정이었으나, … 부과하지 않습니다`; 쉼표 없이 줄을 바꿔도 다음 문장으로 본다). (2) 다른 금액 바로 뒤가 `(으)로 감경·경감·감면`이면(닫는 괄호, `20%` 같은 감경률이 사이에 있어도) 조건 절이나 건너뛴 금액이어도 보류한다(`자진 납부하는 경우 (과태료) 80,000원으로 감경`). 문장 전체에서 미부과·감경·상한을 넓게 찾는 일반 규칙은 2~6차 검수에서 다른 부과금·사유 명사구·납부기한 등 회귀를 계속 만들어 쓰지 않았다. 그 경계 입력들은 계약 벡터로 고정해 기준 동작을 지킨다. 남은 한계: 두 규칙은 확정 금액을 보류하는 쪽으로만 작동하므로, 같은 문장의 다른 부과금 미부과(`예정대로 부과하였으나, 가산금은 부과하지 않습니다`)나 적용되지 않는 감경액(`… 80,000원으로 감경되지 않습니다`) 같은 합성 문장에서는 확정 금액 대신 추정으로 남을 수 있다(7차 검수). 틀린 확정 금액보다 덜 해로운 방향(3-2)이라 받아들였다. 제공 백업 15,804행에서 10-16 결과 대비 명시 금액 변경 0행, Python/Dart 차이 0행.


## 미확인 처분의 사건별 과태료 보완 (2026-10-14)

기존 처분/금액 파서와 최종 상태 판정, 취하 처분 제거가 끝난 뒤 `supplement_case_fine` / `supplementCaseFine`을 호출한다. 완료 상태(수용·일부수용·불수용·기타·답변완료)의 빈 처분 또는 미확인에만 적용한다. 명시액(0원 포함)·기존 과태료·범칙금·벌점·경고와 취하/이송/진행 상태는 유지한다.

답변의 문장·항목 경계를 유지하고, 실제 관측한 위반 확인→부과 결정, 완결된 부과 예정 문장, 사전통지서 발송, 구조화된 `처리결과: 수용(과태료 부과)`를 인식한다. 해당 사건의 부과 불가와 충돌하면 보완하지 않는다. 불수용 상태라도 본문에 해당 사건의 부과가 명확하면 처분을 과태료로 보완하되 원본 상태는 바꾸지 않는다. 구조화된 수용 결과가 명시된 경우에만 표시 처리상태도 수용으로 보완한다. 기존 메뉴별 수용 정책과 최소 추정 유형/금액/RULE_VERSION은 유지한다. 법규 저장·복수 조문 선택·조/호 오타 보정 및 기신고 전용 분기는 추가하지 않는다.

정본 구현은 Python `services/case_fine_supplement.py`와 Dart `lib/services/case_fine_supplement.dart`. 인식용 사본에만 기본 HTML entity/숫자 entity, 전각 ASCII, 공백 정규화를 적용하며 원문은 보존한다. `contracts/case-fine-supplement-vectors.json`은 실제 관측 답변 발췌에서 식별정보를 제거한 공통 회귀 입력이다. 원본 백업·개인 식별정보는 계약 벡터에 포함하지 않는다.

파서 버전은 pc-parser-9/mobile-parser-9. 기존 버전 기반 재전송은 journal의 원래 금액 판정을 보존하며 추정 필드만 재계산한다. 이번 변경에 과거 답변 자동 재파싱/DB 보정은 포함하지 않는다. 새 상세 수집에 적용되며 기존 데이터의 일괄 보정은 별도 작업이다.

2026-10-16 보완: `재차`·`경우` 외에 미래 조건(`다시 적발`, `적발 시`, `적발될 시`, `적발되면`, `위반 시`, `위반하면`, `~될 시`, `~할 시`, `~되면`, `~하면`, `~않으면`; 공백 제거 사본 기준)이 있는 문장은 보완 근거로 쓰지 않는다. 본문이 경고·계도 조치(`경고 조치하였`, `경고장 발부`, `계도 조치하였`, `교통질서 안내장 발송` 등)를 이미 했다고 말하면 다른 문장에 부과 표현이 있어도 과태료로 보완하지 않는다. 문장 경계의 공백·목록 번호는 명시 공백 집합과 `[0-9]`로 Python·Dart를 같게 했다. 제공 백업 15,804행에서 보완 결과 변경 0행, Python/Dart 차이 0행.

2026-10-17 보완(독립 검수 회귀 수정): 경고·계도 조치 표현 바로 뒤가 `하지`·`되지`이면(`경고장을 발부하지 않았습니다`) 이미 한 조치로 보지 않는다. 제공 백업 15,804행에서 10-16 결과 대비 보완 결과 변경 0행, Python/Dart 차이 0행.

2026-10-19 보완: 조치 표현에 `과태료 (부과) 사전통지서를 발송·통지·발부할 예정/예정/하였/했/되었/하겠/합니다`를 더했다(공백 제거 사본 기준). 근거 표현(`확인한 결과 … 확인되어` 등)이 같은 문장에서 앞서야 하는 조건, 미래 조건·부정·경고 제외 규칙은 그대로다. 관측 사례: 서울시 전용차로 답변 `신고자료를 확인한 결과, … 차량으로 확인되어 전용차로 통행위반 과태료 사전통지서를 발송할 예정`(처리유형 기타)이 미확인으로 남던 문제. 계약 벡터에 관측 사례 1건과 경계 3건(근거 없음·재위반 조건·발송하지 않음, 모두 미확인 유지)을 더했다. 205 서버 자료 3,143행에서 결과 변경 1행(해당 사례), Python/Dart 차이 0행. 파서 버전은 올리지 않았다(10-16·10-17 보완과 같음). 기존 저장값은 재파싱(DB 최적화)이나 재수집 때 바뀐다.


## 법규 인식 보완 (2026-10-15)

기존 법규 정규식 결과를 먼저 얻고 공통 법규 인식·사건 근거 판정으로 보완한다. 원문과 인용 위치를 유지하며 법률·시행령·시행규칙을 구분한다. 위반 확인은 과태료 처분을 필수 조건으로 삼지 않는다. 일반 안내·적용 배제·신고포상금·경고 지침을 사건의 위반 근거와 구분한다. 제2조를 제2호로 추측 보정하지 않는다.

기존 인식값의 의미가 같으면 기존 표기를 유지한다. 파서 버전은 pc-parser-11/mobile-parser-11이며 기존 DB나 journal을 자동 덮어쓰지 않는다. 과거 답변에 개선을 적용하려면 명시적인 재수집/재파싱이 필요하고 사용자 수정값의 우선순위는 유지한다. 금액·최소 추정 정책 변경은 없다.

공통 계약은 `contracts/law-recognition.json`과 `contracts/law-parser-vectors.json`이다. 후자는 식별정보 없는 관측 문법 발췌와 경계 조합이며 실데이터 파일을 포함하지 않는다.

2026-10-16 보완(인식용 사본 규칙, `law-recognition.json`의 `normalization_policy`):
- 숫자와 숫자 사이의 공백 묶음은 공백 하나로 남기고 나머지 공백·가운뎃점은 지운다. 조문 문법은 이 공백을 항·호 앞에서만 허용하므로 `제32조의2 1항`은 `제32조의2제1항`, `제17조의2 3항`은 `제17조의2제3항`이 된다(이전에는 `제32조의21`처럼 가지번호와 항 번호가 합쳐졌다). 원문에 공백이 없는 `제32조의21항`은 가지번호와 항의 경계를 정할 수 없어 기존 해석(`제32조의21`)을 유지한다. 제공 백업에는 이런 표기가 0행이다.
- 숫자는 `[0-9]`만 인식한다(전각 숫자는 NFKC로 ASCII가 된 뒤 인식, 아랍 숫자 등은 인식하지 않음). 같은 조 상속 항(`같은 조 제３항에`)도 ASCII 숫자만 쓴다.
- 공백 집합은 Python·Dart `\s`의 합집합(U+001C-U+001F, U+0085, U+FEFF 포함)을 명시한다. 기존 정규식(`_legacy_violation_law`/`legacyViolationLaw`)은 Dart(JS) `\s` 집합과 ASCII 숫자를 Python에서도 명시해 같은 결과를 낸다.
- HTML entity는 세미콜론으로 끝나는 토큰만 푼다(`&nbsp`는 문자 그대로). 이름 참조는 WHATWG 표와 최장 접두 규칙, 숫자 참조는 HTML5 대체표(0→U+FFFD, 0x80-0x9F 표)를 쓰며 서로게이트·U+10FFFF 초과는 U+FFFD, 그 밖의 제어·비문자 코드포인트는 유지한다(Python `html.unescape`처럼 지우지 않음). 숫자 참조는 자릿수를 제한해 직접 풀어 Dart html 파서가 큰 숫자에서 예외를 던지던 경로를 막았다.
- 기존 정규식(`_legacy_violation_law`/`legacyViolationLaw`)은 공백을 지울 때 가지번호와 항 번호가 맞닿으면(`의2` + `1항`) 사이에 `제`를 넣어 `도로교통법 제32조의2제1항`으로 저장한다. 두 숫자가 맞닿지 않는 `제13조 3항`→`제13조3항`과 원문에 공백이 없는 `제32조의21항`(기존 해석 `제32조의21`)은 기존 표기를 유지한다. `law_values`의 정규화는 Python `fullmatch`와 Dart 앵커 전체 일치로 같은 결과를 내며, 합성 차등 시험 14,000건에서 Python/Dart 차이 0건이다.
- 파서 버전은 pc-parser-12/mobile-parser-12다. 버전이 바뀌면 앱 시작 뒤 한 번 기존 공유 신고의 journal 최신 payload에서 `fine_estimate`만 다시 계산하는 보충이 돈다(답변 재파싱·저장값 변경 없음). 이번 변경은 저장값과 추정 판정 입력을 바꾸지 않으므로 제공 백업 15,804행 기준 새 payload 차이 0건, 즉 새 전송 이벤트가 없어야 한다. 후보 전체를 한 번 훑는 비용만 있다.

법규 정규화 의존성: `html` 0.15.6을 직접 의존성으로 명시하여 HTML entity 토큰만 해제하며, `unorm_dart` 0.3.3(MIT, https://pub.dev/packages/unorm_dart)로 Python과 같은 NFKC 정규화를 수행한다. 두 모듈 모두 답변 원본을 변경하지 않는다.


## 복수 법규 TEXT 저장·검색 계약

최종 파서는 기존 정규식 인식에 B 보완을 적용한다. 사건 근거로 채택된 조문 중 가장 높은 근거 순위의 조문들을 중복 제거하여 기존 `위반법규` TEXT에 LF로 연결한다. 대표 조문을 첫 줄에 놓고 나머지는 원문 순서로 둔다. 위반 확인 근거가 있으면 일반 처분·시정 근거를 함께 저장하지 않는다. 같은 인용 묶음에 있는 기존 파서의 조문도 보존하되, 명시 배제·조건부·일반 안내로 판정한 조문은 제외한다. 법령명 없는 조 번호를 임의로 연결하거나 제2조를 제2호로 바꾸지 않는다.

예: `도로교통법 제32조\n도로교통법 제33조\n도로교통법 제34조`. 테이블·열·자료형·스키마 버전은 변경하지 않는다. 단일 문자열은 계속 읽으며, 의미가 같은 단일 인식값의 기존 표기는 유지한다. 읽기는 CRLF/LF와 Unicode 줄 구분자를 허용하고 새 파서의 저장은 LF로 통일한다. 사용자 수정값은 기존 우선순위대로 적용한다.

`law_values.py` / `law_values.dart` / `law-values.js`가 개별 법규를 분리·정규화한다. 웹 상세 링크·통계 선택 목록·모바일 상세/선택 목록은 조합 전체가 아닌 개별 조문을 제공한다. API는 기존 문자열 필드에 LF를 JSON escape하여 전달한다. 쉼표는 OR, `&`는 AND이며 신고 행을 조문 수만큼 늘리지 않는다. 상위 조·항 검색은 같은 조문의 하위 항·호·목을 포함한다. 제17조와 제170조 또는 제17조의2는 구분하고 법률·시행령·시행규칙도 구분한다. 기존 클라이언트가 LF 조합 전체를 보낸 경우 각 줄의 AND로 읽는다.

서버는 SQLite 결정적 검색 함수를 WHERE에 적용하고 COUNT/LIMIT 전에 필터한다. 모바일은 같은 읽기 트랜잭션에서 DISTINCT 저장값을 읽어 개별 조문으로 판정한 뒤 해당 원본 문자열들의 SQL IN 조건을 COUNT/LIMIT 전에 적용한다. FFI의 선두 BOM 제거를 피하려고 DISTINCT 값을 BLOB으로 읽고 원문 바이트를 복원한다. IN 값은 UTF-8 hex TEXT literal로 만들어 따옴표·호스트 바인드 개수 제한을 피한다. 새 인덱스·FTS·관계 테이블은 없다. 두 방식 모두 전체 스캔 비용이 남으므로 대규모 DB 성능은 별도로 측정해야 한다. 캐시는 문자열 판정만 저장하며 신고 행·건수는 캐시하지 않는다.

법규별 통계에는 동일 신고가 복수 법규에 소속될 수 있다. 법규별 건수를 더하면 전체 고유 신고 수와 다를 수 있으며 화면에 이를 표시한다. 전체 건수·금액은 고유 신고 기준이고, 같은 상위 조문에 여러 하위 조문이 걸려도 그 조문에서는 한 번만 센다. 기존 금액 오타 보정·최소 추정 분류는 대표 조문인 첫 줄만 사용한다. 추가 조문으로 금액을 올리거나 후보 금액을 합산하지 않는다.

### 통계 막대·드릴다운 불변식과 법규 검색 capability (2026-10-16, 서버와 같은 계약)

- **저장 키 소속 판정** `matchesLawKeys`(서버 `matches_law_keys`, 웹 `SrLawValues.matchesKeys`): 질의는 저장 키 그대로(여러 줄은 AND).
  행의 키 중 하나가 그 키이거나 하위 항·호·목이면 속한다. 쉼표·`&` 분해, 법령명 접두·법령명 없는 조 번호 검색은 없다.
  `lawMemberships`(법규 막대 집계)와 같은 규칙이라 막대 건수 == 드릴다운 행 수.
- 이 판정을 쓰는 곳: Standalone 통계 법규 선택(`computeStatsBundle(law:)`), 통계 행 드릴다운과 상세 법규 링크의 `ReportFilter(lawExact: true)`
  (Standalone `getReportPage`, Client 검색 API 필터 `lawExact`, 구서버 순회 fallback `ReportFilterSpec.matchesLaw(exact:)`).
  검색 시트에서 법규를 바꾸지 않고 적용하면 lawExact 를 유지하고, 바꾸면 검색 의미(`matchesLaws`)로 돌아간다.
- 구조화된 한 키로 완전히 읽히지 않는 값(`도로교통법 제32조, 제33조`, `… 제32조 제33조`, `… 및 제33조`)은 원문 공백을 지킨 한 개의 키다.
  Dart 키 정규식은 앵커(`^…$`) 백트래킹 전체 일치로 Python `fullmatch`·JS 와 같다(예전 `matchAsPrefix` 는 `도로교통법 제32조의21항` 을 못 읽었다).
- 공통 벡터 `contracts/law-search-vectors.json` v2(`cases`·`canonical_cases`·`key_cases`·`stats_cases`), 서버와 바이트 동일.
  `test/services/law_stats_invariant_test.dart` 가 로컬 DB 통계 막대 == 목록·통계 필터 건수를 확인한다.
- **capability**: 서버 `/api/v1/app/config` 의 `capabilities` 에 `law_search_v2` 와 `law_search_version: 2`(추가 필드, `ServerContract.supportsLawSearch`).
  Client 모드는 이 신호를 확인한 서버에만 정규화한 개별 키·`lawExact` 를 쓴다. 신호가 없거나 아직 모르는 서버(v3.3.0 이하)에는
  `ReportProvider.lawKeySearchSupported == false` 로 예전처럼 저장 원문 값(앞뒤 공백 제거)을 선택지·상세 링크(한 개)·검색 값으로 쓰고,
  `lawExact` 는 보내지 않으며(구서버는 모르는 키 400), 순회 fallback 도 저장값 완전 일치로 판정한다. `report_search_version` 은 1 그대로다.

CSV/Excel 및 DB 백업·양방향 변환은 원본 LF 문자열과 사용자 수정값을 그대로 전달한다. 웹·모바일 편집기는 여러 줄을 유지한다. 웹 textarea가 CRLF로 제출해도 기존 유효값과 줄바꿈 외에 차이가 없으면 법규 수정값을 새로 만들지 않는다. 커뮤니티 업로드 `violation_law`는 기존 60자 계약에 맞춰 대표 조문만 기존 정제기에 전달한다. 외부 저장 구조·업로드 계약은 바꾸지 않는다.

구버전은 LF 문자열을 보관할 수 있어도 개별 법규 선택·검색·금액 보정을 보장하지 못한다. 서버와 모바일은 함께 갱신해야 한다. 파서 버전은 pc-parser-11/mobile-parser-11이다. 기존 DB 일괄 보정은 수행하지 않는다. 과거 답변에 새 인식을 적용하려면 별도의 명시적 재파싱이 필요하며 사용자 수정값을 덮어쓰면 안 된다.


## 2026-10-18 통계 전체 분류 (추가형)

`GET /api/v1/stats`의 `data.all`을 추가한다. 기존 분류·`available_years`·`traffic_total_fine`·`dedupe_mode`는 유지한다.
`all`은 요청 taxonomy의 모든 분류에 동일 필터·projection·취하 설정을 적용한 행을 다시 집계하며 기존 분류와 같은 표/법규 목록/금액 구조다.
기관·담당자 키별 건수·처분 수·확정액·추정액은 분류별 합과 같다. 평균은 행 원자료의 합·표본 수로 계산한다.
법규표(`by_law`)는 분류별 합이 아니다. 전체는 모든 분류의 완료 신고를 한 범위로 묶어 상위 조문에 하위 조문을 포함한다(다른 분류에만 있는 하위 조문도 포함). 전체 탭의 법규 필터·요약 법규 막대(`overview.all`)와 같은 소속 규칙이다(2026-10-18 Opus 검수 결정).
`available_laws`/`has_empty_law`는 법규 필터 전 분류별 합집합/OR다. 확정액과 추정액은 별도 필드로 유지한다.

모바일 `AgencyStats.all`은 nullable이다. 값이 있으면 전체를 기본으로 사용하고, 구서버처럼 키가 없으면 전체 칩을 숨기고 교통위반으로 전환한다.
로컬 `computeStatsBundle`은 `all`과 분류별 `by_law`를 함께 계산한다. 요약은 기존 `StatsOverview.all`을 재사용한다.
DB 스키마·교환 컬럼·인증·WS 계약은 바뀌지 않는다. 공통 합성 입력은 `contracts/stats-all-vectors.json`이다.

전체 기관/담당자 카드의 모바일 목록 이동은 `FilteredListScreen(category: all)`에 화면 전용 `reportFilter`를 전달한다. 완료 상태·연도·법규와 함께 기관 키·담당자 정확값을 COUNT·LIMIT 전에 판정한다(아래 식별 조건 계약). 공용 목록 필터는 바꾸지 않는다.


## 통계 기관·담당자 목록 검색 식별 조건 (2026-10-18)

- `agencyKey`(string, 기본 빈 값)는 통계와 같은 기관 집계 키를 비교한다. 서버 `resolve_stats_agency(code, name)[1]`, 모바일 `registryKeyedAgency(code, name).key`를 그대로 사용한다. 키가 있으면 `agency` 이름 검색은 무시하며 모바일 요청에는 이름 조건을 넣지 않는다. 모델의 기관 표시명은 제목·칩과 구서버 fallback을 위해 유지한다.
- `managerExact`(bool, 기본 false)가 true면 `manager` 전체를 공통 문자열 정규화 후 simple lowercase로 비교한다. 쉼표 OR·`&` AND로 나누지 않는다. 빈 질의도 빈 담당자와 정확 비교한다. 일반 검색은 기존 부분 검색을 유지한다.
- `/api/v1/app/config`의 `capabilities`에 `report_search_identity_v1`을 추가한다. `report_search_version: 1`과 기존 키·응답은 유지한다. Client는 지원 신호를 확인한 경우에만 두 키를 전송한다. 미확인·구서버에서는 기관 표시명·담당자 부분 검색으로 열며 카드와 정확한 건수 일치를 보장하지 않는다. Standalone은 항상 지원한다.
- 서버는 SQLite 검색 UDF, 모바일은 읽기 트랜잭션 안의 기관 TEMP lookup(`stats_key`) 및 담당자 DISTINCT 원문 판정 후 SQL IN 조건으로 COUNT·LIMIT 전에 필터한다. 담당자는 BLOB 읽기로 BOM을 보존하고 Dart 정규화·소문자 비교를 적용하므로 SQLite의 ASCII 한정 lower()에 의존하지 않는다. 영구 DB 스키마·교환 컬럼은 바꾸지 않는다.
- 통계의 전체·분류별 카드만 새 조건을 사용한다. 연도(답변일)·법규·답변 완료·대표건 조건을 유지하며 조회 뒤 predicate로 제거하지 않는다. 검색 시트에 새 입력은 추가하지 않는다. 기존 기관·담당자를 바꾸지 않고 적용하면 정확 조건을 유지하고, 해당 이름을 바꾸거나 칩을 지우면 해당 정확 조건도 해제한다.
- 두 저장소 `contracts/client-search-vectors.json`에 기관 키 우선·담당자 정확값·구분자 리터럴 사례를 추가했다.

### 코드 대조 정정

| 기존 설명 | 현재 코드와 계약 |
|---|---|
| 전체 카드가 기관·담당자 조건을 좁힌 뒤 키를 대조한다 | 조회 후 대조는 없다. 정확 조건을 COUNT·LIMIT 전에 적용한다. 구서버 fallback은 이름 부분 검색이다. |
| 명세 배경의 웹 담당자 이름 부분 검색 | 기존 서버 SQL은 `담당자 == person` 원문 완전 일치였다. 기존 링크는 보존하고 `personExact=true`에서만 정규화한 정확값 비교를 추가한다. |


## 원본 JSON 전환 후보 (미출시, 2026-10-21)

계획: `../plans/raw-json-ingest-20261021.md`, 계약: `contracts/community-ingest-v2`.
동의 active + 새 원본 정책 일치 + status.ingest.contracts의 2를 모두 확인한 capture만 원본 스냅숏을 journal에 고정한다.
community.db 스키마 4는 source_journal.raw_event_json을 추가한다. 개인 신고 DB·원본 표와 PC↔모바일 교환 형식은 바꾸지 않는다.
업로더는 v1·v2를 섞지 않고 20건·압축 전 1MiB·gzip 전송 512KiB를 적용한다. stored와 parse_pending을 구분한다.
확인 불가 상태의 로컬 사용은 같은 계정·DB의 마지막 G1 뒤 72시간뿐이며, 시계 되돌림·동의 없음·outdated는 잠근다.
확인된 철회·기존 계정의 카카오 연결/기여자 삭제는 신고 DB와 주인을 보존한 소프트 리셋을 한다.
전송 거부를 먼저 기록하고 writer/context를 해제하며 outbox를 blocked로 만들고 raw_backfill 표시를 지운다.
철회 요청 실패 시 토큰과 `revoke_pending`을 남겨 잠근 채 재시도한다. 원본 일괄 전송·캡처 전환 규칙은
`community-upload.md`의 원본 일괄 전송·철회 후속 규칙을 따른다. 실제 앱·소켓 검수는 별도다.

### 보충 해시 판정과 대체 wire 해시 캐시 (b36, 2026-12-09)

서버가 보충(supplement)을 정규화한 JSON으로 해시할 때와 앱이 저장한 원문 바이트를 그대로 해시할 때는
줄바꿈·탭·CR·U+0001 같은 제어문자가 든 보충에서 값이 갈린다. b36은 이 판정을 보충 하위 한정(B-0)으로
좁혀, raw 본문에 이스케이프가 있어도 보충 자체에 제어문자 후보(`\`+`[btnfru]`)가 없으면 보충을 읽거나
해시하지 않는다(`normalJournalMayNeedWireHash`). 후보일 때만 원문에서 보충을 꺼내 대체 wire 해시를
계산하고, 그 계산은 같은 (텍스트, digest) 입력에서 반복되지 않도록 프로세스 안 순수 함수 LRU 캐시
(최대 16,384개, `NormalObservation._wireHashCache`)에 담는다. 캐시는 계산 결과만 기억하며 schema·wire
형식·해시 계약은 바꾸지 않는다. 계약 벡터 `contracts/community-ingest-v2/vectors/wire.json`의
`supplement_hash_cases`(newline·tab·crlf·0001)는 서버형 해시와 literal 저장 해시가 다른 모든 입력에서
위 판정이 1이 됨을 고정한다.


## 동일 isolate DB 연결과 초기 열기 수명 (2026-11-02)

- `sqflite_common`의 writable transaction은 `exclusive:false`여도 `BEGIN IMMEDIATE`다. 같은 isolate의 두 FFI 연결이 한 파일에서 쓰기를 기다리면 단일 native worker의 busy 대기가 다른 연결의 COMMIT 처리를 늦출 수 있다. 전역 busy timeout 증가로 이 조건을 해결하지 않는다.
- bounded duplicate rebuild는 원본의 공유 연결 하나를 사용한다. `_pending[db]`로 전체 rebuild를 직렬화하고, 긴 계산은 주 DB 쓰기 transaction 밖에서 진행하며 최종 revision 비교/게시는 짧은 transaction에서 수행한다. revision 불일치는 최대 3회 재시도한다.
- TEMP 표는 고정 이름의 `temp.sr_dup_*` 6개만 정리한다. `sr_dup_output` ATTACH는 작업이 소유한 정확한 staging 파일일 때만 해제한다. 첫 ATTACH 직후 실패, 복사/게시/DETACH 실패도 finally에서 정리한다. 정리 오류는 최초 작업 예외를 가리지 않는다. 회수하지 못한 자원은 연결별 소유권을 남겨 다음 실행에서 다시 정리하며 공유 DB를 닫지 않는다. unrelated TEMP/영속 표/ATTACH는 건드리지 않는다.
- `ReportProvider.init()`은 하나의 future를 공유한다. 30초가 지나도 실제 DB open이 완료되지 않으면 `isInitialized=false`를 유지한다. splash는 지연 안내를 보이며 안전한 복구 정책은 대기 또는 앱을 완전히 종료한 뒤 재실행이다. 미완료 open을 취소/방치하고 병렬 open·마이그레이션·파일 삭제/초기화를 시작하지 않는다. 실제 성공/실패로 끝난 뒤에만 기존 화면/복구 흐름에 진입한다.
- 로그인 DB 오류 안내는 `describeDbFailure(includeDetails:false)`를 쓴다. 진단은 allowlist의 단계·분류·primary code(5/6/13/other)·transaction 문장 종류·DB 파일 이름만 출력하고 StackTrace를 별도 인자로 전달한다. 원 예외는 `developer.log(error:)`에도 넘기지 않는다. 경로 획득은 DB를 열지 않으며, 경로/로그 실패는 원 실패를 바꾸지 않는다. 상세 진단용 기존 `describeDbFailure` 기본값은 안전한 로그로 취급하지 않는다.
- 적용 한계: 이 구조 개선은 보고된 사용자 로그인 오류의 종단 원인을 확정하지 않는다. 계정 준비의 후속 admission/복구 계약은 아래 절을 따른다. `_withFileExclusive` 자체는 여전히 isolate 안의 파일 작업 보호이며 전역 파일 mutex가 아니다.


## 공식 계정 변경의 personal_sync 참여와 재시작 (2026-11-02)

- `prepareStandaloneAccount`는 SyncEngine·DbOptimize·RawBackfill에 중단을 요청한다. stop을 종료 완료로 취급하지 않는다. 남은 admission owner는 busy로 거절하고, 획득 뒤 `_withFileExclusive`로 진행 중 개인 DB 작업을 drain한다. 순서는 admission → file gate → community transaction → personal transaction이다.
- `runAccountChange`는 lease 획득과 최초 generation/context/dataset snapshot을 같은 community transaction에 고정한다. 기존 `run`을 상속하지 않고, account zone도 일반 sync owner zone을 제공하지 않는다. heartbeat 실패/lost는 되돌리지 않는다. 해제 SQL은 자기 owner token만 대상으로 한다.
- `AccountChangeGuard.check()`의 인증·경로 갱신은 transaction 밖에서만 한다. `currentKakaoId()`의 HTTP/legacy ID 저장은 admission 전 한 번이고, 이후에는 `readAccountChangeIdentity`의 단일 secure-storage read(HTTP/갱신/저장 없음)를 쓴다. transaction 안 검사는 메모리 identity revision/Provider/Gate 세대와 community executor만 사용한다. session 교체/해제 시작은 비동기 저장 전 메모리 revision을 바꾼다. 정상 토큰 회전은 session identity 교체로 취급하지 않는다.
- guard.write는 scope를 갱신한 뒤 community transaction의 명시 executor로 lease/generation/context를 검사하고, 이미 열린 personal DB의 transaction을 실행한다. 개인 commit 직전에도 **community executor**로 검사한다. 잘못된 DB executor와 중첩/동시 write는 큐 진입 전에 거절한다. 개인 DB open/migration, HTTP, 확인 UI, 백업, secure storage I/O는 이 transaction body에 넣지 않는다.
- Gate의 deactivation과 dataset 회전은 선언된 자기 효과만 영수증으로 기록한다. operation ID, owner token, generation, before/after context 및 dataset을 같은 transaction에 저장한다. 외부 inactive/null context, 새 계정/connection, 외부 generation 변화는 자기 전이로 승인하지 않는다. secure storage 연결 삭제는 전후 guard 검사 사이 **transaction 밖**에서 끝낸 뒤 `connection_cleared` 효과를 기록한다. 일반 삭제/로그아웃 경로는 이 권한을 얻지 않는다.
- `sync_meta.official_account_change_phase_v1`은 v1 JSON이다. 대상 공식 계정은 원문 대신 hash, 인증 session fingerprint/connectedAt, 백업 경로, 원래/예정 dataset ID, operation/receipt 증거를 저장한다. 스키마 버전/교환 컬럼은 바꾸지 않는다.

| 단계 | durable 의미와 재개 |
|---|---|
| P / prepared | 백업 성공 후 개인 pending=true와 준비 정보. 중앙 결과 불명이면 그대로 보존하고 새 guard에서 해제 확인을 재시도 |
| C / central_released | guarded callback이 중앙 성공·로컬 공유 정리·연결 해제를 끝냈음. 이후 재개는 중앙 호출을 반복하지 않음 |
| R / community receipt | 새 dataset과 자기 전이 영수증을 한 community commit으로 기록. 개인 phase가 여전히 C여도 예정 dataset/영수증을 대조해 R 완료를 판별 |
| W / personal_reset | 개인 표/수정값/중복 판단/감시목록 초기화와 owner/phase/pending을 개인 한 transaction에 기록. native 실패면 rollback, outer fence 오류면 실제 남은 W phase로 재개 |
| F / completed | restart=true, completed phase, pending 제거를 개인 한 transaction에 기록. fence 종료 오류를 성공 반환으로 바꾸지 않음. 재시작은 session/dataset/영수증/backup/restart를 대조해 이미 끝난 reset을 반복하지 않음 |

- W→F 재개 시 개인 자료/수정값/판단 표와 추가 sync_meta가 비어 있는지 검사한다(보존하는 geocode cache와 FTS shadow metadata 제외). 새 자료가 생겼으면 지우거나 완료로 승격하지 않고 pending을 유지한다. completed 이후 새 자료는 재시도에서 보존한다.
- F와 Provider 설정 활성화는 서로 다른 저장소 작업이다. completed phase의 대상 hash가 현재 저장된 공식 계정 설정과 맞기 전에는 `requireAccountChangeComplete`가 이전 설정 worker를 차단한다. restart 결과 조회/가져오기 후 재적용은 real DB admission 안에서 끝내며 Provider는 밖에서 DB를 재열어 읽거나 쓰지 않는다.
- **completed 기록의 설정 수명:** `resetConfig`·재인증·가져오기는 completed target을 무조건 폐기하지 않는다. `prepareOfficialAccountChange`는 Provider의 이전 username/localReset 및 중앙 binding 유무와 독립적으로 디스크의 completed target과 후보를 비교한다. 다르면 같은 완료 작업의 재개가 아니라 새 변경으로 처리해 확인→백업→P/C/R/W/F를 거친다. 거절/백업 실패 전에는 이전 phase를 덮어쓰지 않는다. 같은 C로 반복 재로그인하는 경우도 이전 B target이 남아 있으면 이 경로로 복구하며, 성공한 C의 completed target은 C와 일치해야 한다. 미완료 pending/phase의 scope 검증과 F→설정 활성화 사이 target 비교는 그대로 유지한다.
- 여러 SQLite 파일과 secure storage의 원자 commit을 주장하지 않는다. 백업/개인 phase/community 영수증은 부분 commit과 응답 유실을 구별하는 재시작 증거다. 불명확한 marker/receipt/session scope는 자동 성공으로 처리하지 않는다. 모든 DB 접근을 새 전역 파일 mutex로 막거나 사용자 기기의 원래 code 5 경로를 종단 확정한 변경도 아니다.

## 2026-11-12 보완 첨부 칸 (코드 대조 정정)

- 모바일 스키마는 19다. 기존 문서의 version 8·17~18 표기는 과거 설명이다. 복원 지원은 모바일 17~19, PC 6~7이다.
- 변환 대상에 `보완_첨부사진 TEXT`, `보완_첨부파일 TEXT`를 추가한다. 각 칸은 줄바꿈으로 이은 주소이며 모든 보완 회차를 차수 순서로 모은다. 원본 `첨부사진`·`첨부파일`과 중복되는 주소는 제외한다. 완료 여부와 무관하게 응답에 있는 파일을 읽는다.
- 18→19는 기존 행을 보존하고 두 칸을 NULL로 추가한다. 17 백업은 17→18→19 체인을 거친다. PC DB에 칸이 없으면 NULL로 가져오며, 값이 있으면 NULL·빈 문자열·줄바꿈을 그대로 보존한다. 모바일 백업·복원과 모드 전환 가져오기도 같은 경로다.
- 저장 계약 `contracts/storage-contract.json`의 두 칸은 모바일 추가 열(`server: []`)이다. 배포가 중단된 PC의 스키마는 바꾸지 않는다. 모바일→PC 역변환은 보장 대상이 아니다(PROJECT_RULES 모바일 일원화 예외).
- 파서 입력에는 저장된 앱용 envelope의 `native.detail.splmntList`에서 파일 목록을 따로 읽어 건넨다. 저장용 envelope·raw 해시·커뮤니티 전송 원문에는 필드를 추가하지 않는다. `ParsedReport`는 현 코드에 없고 공용 `Report` 모델이 파싱 결과다.
- 사진 촬영 시각 추출·추정 금액은 계속 원본 사진 칸만 사용한다. 6개월 보존 기한과 동영상 토큰 해석은 기존 첨부와 같다. iOS/Darwin도 공용 Dart 스키마·변환 코드를 쓴다.
- 기존 신고는 다음 상세 갱신 때 채워진다. 일괄 재조회는 추가하지 않았다. 필요 시 `보완횟수 > 0 AND 신고일 >= attachmentCutoff`를 세고 같은 조건의 ID를 기존 상세 갱신 대기열에 한 번 넣는 방법을 검토할 수 있다. 규모는 개인 DB의 보유 신고와 마지막 동기화 시점에 따라 다르다.


## 2026-11-12 보완 제출 완료 상태 (D149, 코드 대조 정정)

- 앱용 원본의 보완 제출 여부는 요약 `splmntCmptnYn` 기준이다(공식 앱과 같음, 2026-11-12 사용자 결정). `nativeSupplementCompletionFromEnvelope` 한 함수가 요약 값을 읽고, 파서의 명시적 인자 `nativeSupplementCompletion`으로 전달한다. 맵 복사·빈 값 채우기·`result.SPLMNT_CMPTN_YN` 덮어쓰기는 하지 않는다.
- `normalizeNativeDetail`의 기존 차수·명시 값 불일치 거절은 유지한다. 보완 상세가 명시적으로 N/Y이고 요약과 다르면 `native_snapshot_changed`다. 요약 번호가 있으면 최신 차수와 대조하고, 기존처럼 번호 누락/빈값은 허용하되 상세·이력 최신 번호는 일치해야 한다. 로컬 실제 보완 표본104건은 세 번호가 모두 존재·일치했다.
- 요약이 없는 옛 앱용 raw/호출 또는 요약값 null은 요약 없음으로 전달한다. 파서는 요약 Y/N을 우선 읽고, 없으면 상세의 명시 Y/N을 읽는다. 둘 다 없으면 요청 차수>0·답변 없음·C_NOW=0에서 기존 앱용 정책대로 보완요청/미응답 Y다. 두 명시값이 다르면 거절한다. 보완 이력 자체가 없는 신고는 보완요청을 만들지 않는다.
- 직접 파싱 진입점은3곳, 원천 호출처는7개다: `SyncEngine.captureAndSaveDetail`(전체/증분/재수집, 개별/알림 큐, fresh raw backfill의3개 호출처), `DbOptimize.parseStoredResult`(저장 원본/새 조회2개), `RawBackfillRuntime._reportFromSnapshot`(보충/재캡처2개). 모두 한 추출 함수를 거친다. 기관코드 재사용의 답변 전용 합성 파싱1곳과 staging 합성 seed2곳은 native 원본 파싱 경로가 아니다.
- 앱용 판정은 요약이 있으면 그 값, 없으면 상세의 명시값이 기준이며 Y는 처리중/미응답 N, N 또는 둘 다 없음은 보완요청/미응답 Y다(진행 중·답변 없음 조건). 기한 종료 여부는 앱용에 없어 기한과 관계없이 본다는2026-10-25 결정은 그대로다. 포털/PC 판정은 기존 두 필드가 모두 N인 조건을 유지한다. 답변·취하·이송은 기존 종결 우선이다.
- 앱용 보완 완료 시각 표시는 `SPLMNT_CMPTN_DT`(사용자 자료 제출 시각)를 쓴다. 기존 화면 ‘응답 완료/완료 일시’와 공식 앱의 ‘보완완료 일시’ 의미에 맞춘 최소 교정이며 기관의 최종 처리 시각이 아니다. 포털/PC의 기존 FNSH_DT 표시는 이 작업에서 바꾸지 않는다. 앱용 차량·장소 갱신도 같은 읽기 우선순위를 쓰되 기존 완료시각 존재·N이 아닌 조건은 유지한다.
- raw 내용·해시는 불변이다. 서버 파서는 raw[result]를 독립 파싱한다(`safetyreport-community-parser/parse_report.py:96`). 이번 미답변 진행 건은 보완요청·처리중 모두 eligible=false여서 공유 이벤트/지도·통계에 영향없다(`contracts/community-ingest/observation.md:45`, parser `community_adapter.py:10`). 서버 코드 미수정.
- 종결여부 N인 기존 보완요청 건은 다음 정상 동기화의 상세 대상이며 같은 요약 입력으로 바로잡힌다. 일괄 재조회·파서 세대 변경은 추가하지 않는다.


### 요약이 없는 실제 호출 경계 (D149 최종 읽기 우선순위)

- 요약 번호의 누락/빈값과 **요약 완료값의 부재는 다르다**. 전자는 기존 native 차수 검증이 허용하며, 완료 Y/N이 있으면 그 요약 값을 읽는다. 이 경우를 상세 값으로 대신하지 않는다.
- 저장된 옛 앱용 raw의 native 요약/완료값이 없거나, `parseStoredResult` 같은 함수가 envelope 없이 호출되면 이름 있는 요약 입력은 null이다. 앱용 표식이 있는 파서는 상세의 명시 Y/N을 읽고, 둘 다 없으면 기존의 보완 중 규칙을 쓴다. 원래 두 인자만 받던 파서 호출도 같은 동작을 보존한다.
- 포털 보강/PC raw에는 native 요약이 없지만 앱용 표식도 없으므로 **기존 포털 두 플래그 규칙**을 적용한다. 앱용 우선순위를 포털 입력에 섞지 않는다.
- API 수집의 기존 완전성 검증도 유지한다. 예를 들어 상세 N·요약 null인 fresh native 응답은 기존 `native_snapshot_changed` 판정/포털 보강 대상인 합성 계약이 있다. 파싱 단계의 옛 raw 읽기 우선순위 때문에 이 기존 수집 검증을 몰래 완화하지 않는다. 두 명시 값이 충돌하는 parser 직접 호출도 같은 오류로 거절한다.

## 코드 대조 정정 — D178 단일 앱 백업 복원 (2026-11-13)

이 절이 본문의 과거 PC→모바일 변환·Client DB 전환·서버6~7 지원 설명보다 우선한다.

- 복원 계약은 **앱 형식의 파일 하나**다. `reports`+`category`가 있어야 하며, `mysafety`로 시작하는 표가 하나라도 있으면(대소문자·두 형식 혼합 포함) 거절한다. PC 변환 본체는 제거했고 과거 public import/preflight 이름은 거절만 하는 호환 입구다.
- 기존 앱 지원 범위17~19, 동일 카카오 주인, 사본 migration17→18→19, 무결성 검사, 계정/설정 세대 재확인, 배타/닫힘 ACK·checkpoint, dataset+파일 교환 journal/hash·복구, 최근3개 undo/되돌리기는 유지한다. 내부 `.bak`도 같은 앱 형식·소유자·버전 검사로 복원한다.
- 2.7.6 통합에서는 주인 확인 티켓(직전 직접 카카오 확인의 일회용 증표)을 그대로 요구한다. `replaceFromBackup`/`replaceFromBackupFiles`/`applyPending`의 `ticket`은 필수 인자이고, 티켓이 없거나 무효하면 적용하지 않는다. 설정 복원은 앱 백업이 아니면 카카오 확인을 묻기 전에 거절하고, 저장된 `convert:`는 카카오 확인·계정 준비 전에 거절한다. 그 밖의 대기 가져오기는 입력 검사 → 계정 준비(한 번) → 카카오 확인(티켓 발급) → 티켓 검증·적용 순서다(`applyPending`의 필수 `ticketFor`가 검사·준비 뒤에 불린다). 쓸 수 없는 대기 파일은 카카오 확인을 묻기 전에 거절된다.
- Android 선택기는 단일 선택이다. 준비·서비스의 목록 입구도 원래 입력 개수=1/유효 경로를 검사하며 여러 파일이면 사본 준비·SQLite 열기 전에 거절한다. 새 private 준비 경로에는 본체만 복사한다. 외부 WAL/SHM/journal을 찾거나 함께 복사하지 않는다. 기존 내부 DB의 WAL snapshot과 목적지 sidecar 정리는 별개의 무결성 보장으로 유지한다.
- Android는 닫은 WAL DB를 복사한 옛 앱 백업(v2.6.4 방식, 헤더2/2)도 받는다. 원래 폴더 옆 파일 조사·원본 잠금/identity 재검증·새 checked-import는 추가하지 않았다. 파일 바이트만으로 생성 출처나 본체 밖 최신 행의 유무를 확증할 수 없다는 기존 한계는 남는다. 파일명은 출처 증명이 아니며 표식/manifest를 새로 요구하지 않는다.
- iOS native 선택 경계는 그대로다: 입력1개, 옆 파일·WAL 헤더 거절, 원본/사본 변경 검증. **옛 방식 Android WAL 헤더 백업은 iPhone에서 열리지 않는다.** Android와 iOS의 이 차이를 공통 문구 일치와 혼동하지 않는다.
- 기존 Client의 첫 실행은 자료 다운로드 없이 설정을 지우고 직접 로그인·동기화로 전환한다. `pcRestoreHintPending`은 폐기하며 나중에 복원하라는 안내를 만들지 않는다. 저장된 `convert:`는 해석해 명시적으로 거절하고 기존 실패/버리기 결정을 거친다. 조용히 삭제하지 않는다. `file:`/`copy:`도 입력 검사 뒤에만 계정 준비를 실행한다.
- 설정의 서버 DB 백업·복원과 3-way DB 이관 경로는 닫았다. Client API/WS 전체를 삭제한 것은 아니다. 이미 모바일에 가져온 자료와 기준선 메타 reader는 유지한다.
- 파일 관리의 묶음 삭제·공유·내보내기는 유지한다. 목록에 보이는 DB/딸린 파일이 복원 가능한 앱 백업이라는 보증은 하지 않는다. 공유 진단 `.db`도 복원 입력이 아니다.

근거: `lib/services/local_db_service.dart`의 `requireSingleBackupFile`, `validateBackupFiles`, `_dbKind`, `_prepareExternalDbSnapshot`, `replaceFromBackupFiles`; `pending_db_import_action.dart`, `client_retirement_screen.dart`, `settings_screen.dart`, `setup_screen.dart`. 시험: `test/storage/single_backup_input_test.dart`, `server_import_test.dart`, `backup_restore_test.dart` 및 pending/전환/undo 회귀.

## 코드 대조 정정 — Android 재확인 중 DB 연결 (2026-11-27)

- Android의 `dbDrain` 알림은 다른 Flutter 엔진으로 간다. 재확인 후보 조회·확정, 기존 로그인 봉인, 자동 채택이 호출 엔진의 개인 DB까지 비워야 할 때는 `LocalDbService.withStorageExchange`가 연결을 닫고 새 열기를 막은 뒤 native 배타 잠금을 받는다. 세션·생성 잠금을 이미 가진 작업과 기존 로컬 작업이 서로 기다리는 상황은 busy로 끝낸다.
- 호스트에서 명시 경로를 교환할 때는 파일 가족 이름과 열린 앱 연결로 로컬 파일 가드가 필요한지 판단한다. 순수 SQLite 복사에도 `DatabaseStorage.withExchange`의 배타 잠금을 적용한다.
- 공유 DB에서 승인을 저장할 때 `CommunityStore.withFileExchange`가 기존 SQLite 연결을 닫고 잠금이 풀릴 때까지 일반 SQL을 기다리게 한다. 이후 같은 파일을 다시 열어 게이트·지도·전송이 갖고 있던 저장소와 DB 객체를 계속 사용한다. SQL 트랜잭션과 전송 목록·동기화에 쓰는 TEMP 표는 사용 중인 연결을 고정한다.
- Android native `dbDrain`과 `dbExchange`는 개인 DB 가족에 적용한다. 공유 DB의 일반 연결은 호출 엔진의 연결 차단과 SQLite 트랜잭션으로 보호한다. 같은 전경 Flutter 엔진에서 같은 범위의 후보 조회는 작업 하나를 공유한다. 확정이 시작되면 진행 중이던 후보 조회가 끝난 뒤 확정하고, 새 후보 조회는 확정이 끝난 뒤 현재 범위를 확인한다.
- 생성 파일 잠금이나 DB 교환이 사용 중이면 획득한 잠금을 반환하고 다시 시도한다. 후보 조회의 재시도 예산은 2.5초, 확정의 재시도 예산은 10초다. 확정은 매 시도 전 현재 카카오 세션과 상태 응답의 유효성을 재검증하며, 잠금을 얻어 승인 구간에 진입한 뒤에는 재시도하지 않는다. 재확인이 이 오류로 끝나면 진단 사유는 파일 잠금 `hold_busy`, DB 교환 `storage_busy`다.
- 상태 확인은 실제 요청의 정착과 조회용 공유 DB의 닫힘을 기다린 뒤 승인 저장에 들어간다. 응답 대기가 시간 초과되어도 이미 시작한 요청은 실제 정착까지 정리한다. 응답의 데이터셋은 `official_account.dataset_key`에서 읽고, `connection`에 동일 필드가 있으면 함께 대조한다. 현재 버전이 충족한 공지는 진입을 차단하지 않으며 유효한 필수 버전 요구와 426 표식은 계속 검사한다.
- 안전신문고 계정 변경 전 서버 조회에서 공유 세션이 폐기되면, 게이트가 접근 차단과 동의 이력 기록을 끝낸 뒤 인증 오류를 반환한다. 그다음 계정 변경이 개인 DB와 안정된 공유 범위를 다시 읽고, 남은 원격 의무를 보존한다.
- 카카오 로그인과 서버 요청 사이에는 파일 교환 잠금을 반환한다. 로컬 증거를 읽을 때 세션 쓰기 잠금을 잡아 같은 세션의 토큰 갱신이 끝난 값을 읽는다. 새 승인 전 개인 동기화와 계정 변경이 공용으로 쓰는 개인 쓰기 리스가 살아 있으면 잠금을 반환한다. 카카오 로그인 전후의 읽기는 2.5초 예산 안에서 증거 전체를 다시 읽고, 저장 시점에도 리스가 살아 있으면 승인을 보류한다. 사용자 확인과 상태 조회에는 같은 토큰을 보내고, 승인 저장까지 원래 토큰의 만료 시각과 현재 세션의 소유자·회원·발급처·세션 ID·연결 시각·로그인 표식을 대조한다.
- 일반 상태 확인과 원본 보충은 시작할 때 공유 DB의 명시적 거절, 거절 개정 번호, 공식 계정 변경 기록과 재확인 승인을 읽는다. 미해결 공유 범위가 있으면 포그라운드의 일반 게이트도 연결을 활성화할 수 없다. 재확인을 마친 기기는 남아 있는 변경 기록을 원래 영수증, 현재 파일·권한·세션 및 수집 근거와 대조한 뒤 일반 공유를 재개한다.

## 재확인 maintenance 대기열 판정 (2026-12-10, 이슈 176)

정의: **maintenance 대기열 판정은 「이 승인으로 다시 켜지는 지금 writer의 전송 경로가 다른 주인(contributor_fingerprint)·네임스페이스·공식 계정(dataset_key)·동의(consent_grant_id)·연결·epoch의 행을 지금 또는 나중에 고르지 않고(P1), 남은 미전송 행이 모두 이 설치의 같은 주인·허용 계보로 귀속 설명된다(P2)」를 확인한다.** 판정은 SELECT만 하고 대기열 행을 바꾸지 않는다(`lib/community/reconfirmation/post_bind_reapproval.dart`).

| 조건 | 보는 것 | 결과 |
|---|---|---|
| P1: 보낼 수 있는 행 | legacy L1 pickable·L2 426 되살림·L3 outbox 없는 미ACK 재등록(`lib/community/upload/sendable_queue.dart`) 중 지금 writer가 고를 수 있는 행 | 그 행이 지금 epoch·dataset이 아니면 거절 |
| P2: outbox 귀속 | 현재 local: journal이 있고 ns·fp·dataset이 같으며 (connection, epoch, grant)가 현재·fence 원래·사이(현재/원래 grant) 계보 | 설명되면 통과, 아니면 거절 |
| P2: 물러난 local outbox | `dataset_history`의 물러난 local이고 ns·fp가 같으며, epoch가 NULL 또는 정수 ≤ 지금이고 지금 연결이면 지금 epoch만 | 통과. 모르는 local·손상 epoch/연결은 거절 |
| P2: v3 pending | scope가 현재·fence 원래·물러난 local의 현재/원래 context scope, 또는 capture_link·legacy handoff·`reupload_source` 기록으로 설명 | 설명되면 통과, 아니면 거절 |
| 연결이 다름 | fence 원래 epoch | 지금 epoch보다 작아야 한다(모든 모드) |

- capture_link는 링크의 state scope(`v3StateScope(owner, journal dataset, journal local)`), obligation scope(그 journal grant의 `normalObligationScope`), `queue_item_id`, journal의 ns·fp·dataset·local·grant가 모두 맞을 때만 근거다. 링크만 있으면 통과하지 않는다.
- 이슈 179: 계정 변경(`applyPreviousOfficialAccountDeletionIn`·`rotateDataset`)으로 물러난 옛 dataset_key·local scope의 v3 pending도 위 세 기록(링크·handoff·reupload)이 있으면 통과하고, 없으면 거절한다.
- `requeueForReupload`는 enqueue와 같은 트랜잭션에서 meta `reupload_source:<queue_scope>:<item_id>`(`source_id`·`initial_identity`·`resolved_identity`와 귀속 필드 8개: `project_namespace`·`owner`·`contributor_fingerprint`·`local_dataset_id`·`dataset_key`·`consent_grant_id`·`connection_id`·`writer_epoch`)를 남기고, `setIdentity`가 같은 트랜잭션에서 `resolved_identity`를 갱신한다. 기존 `reupload_done`은 requirement id·revision만 있어 scope·item_id를 특정하지 못한다.
- **앞선 writer 행은 남고 판정을 막지 않는다.** 요구 변경: 사용자 결정 D614(U1) — 판정은 행을 바꾸지 않으므로, 보낼 수 없는 앞선 writer의 retained outbox·journal·v3 행이 남아 있어도 일반 maintenance를 통과시킨다. 변조·귀속 불명 행은 계속 거절하고, 승인·업로드 뒤에도 retained 행은 바이트 그대로다(d370 repeated takeover).
