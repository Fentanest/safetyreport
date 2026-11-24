# 커뮤니티 계정 연결 (safeauth.worklazy.net · Supabase Auth · 카카오)

2026-09-25 추가. 커뮤니티 지도(`safetyreport-community-map`)에 쓰는 **카카오 계정**을 앱/서버에 연결한다.
안전신문고 계정(`standalone_auth_service.dart`)과는 완전히 별개다. 계정 연결만으로 신고 데이터가 업로드되지는 않는다
(업로드·동의는 이번 범위 밖 — 세션 공급 인터페이스까지만).

프로토콜 정본: `safetyreport-community-auth` 레포 `docs/protocol.md`(§6 Supabase Auth REST, GoTrue v2.197.0 기준).
인수 기준: 인계 키트 `04_TESTS_AND_ACCEPTANCE.md` M01–M10.

## 1. 두 모드, 두 주인

| | Standalone | Client(`AppMode.server`) |
|---|---|---|
| 인증·세션 주인 | **이 앱** | **연결된 safetyreport 서버** |
| 폰이 부르는 곳 | Supabase Auth REST 직접(`/auth/v1/*`) | 서버 API `/api/v1/community-auth/*` (`X-API-Key`)만 |
| 폰에 저장되는 것 | 세션(access/refresh token)·대기 로그인 — `flutter_secure_storage` 만 | **없음**(토큰을 받지도 저장하지도 않음, M06) |
| 브라우저 | 카카오 authorize 주소를 외부 브라우저로 | 서버가 만든 1회용 `bootstrap_url`(safeauth.worklazy.net)을 외부 브라우저로 |
| 중계(relay) | 쓰지 않음 | 서버가 씀 |
| 코드 | `lib/services/community_auth_service.dart`, `lib/widgets/community_account_card.dart` | `lib/services/community_server_link_service.dart`, `lib/widgets/community_server_account_card.dart` |

모드 분리(M05): 두 쪽은 코드·저장소를 공유하지 않는다. `ReportProvider.resetConfig()`(실제 모드 변경)는
`CommunityAuthService.clearForModeChange()` 로 Standalone 세션·대기 로그인·소비 표시를 지우고(서버 로그아웃은 best effort, 기다리지 않음),
서버의 커뮤니티 계정은 건드리지 않는다. `setConfig`/`setStandaloneConfig` 는 토큰을 어디로도 복사하지 않는다.
Client 에서 서버에 닿지 못하면 오류만 보이고 Standalone 로그인으로 바꾸지 않는다(M07).
**Client 는 서버와 같은 카카오 계정만**(2026-10-22, 아래 코드 대조 정정 표). 계정이 같으면 동의가 하나라 철회·지도·업로드가 같은 계정 기준이다.
community-account 의 모든 요청에는 `X-Client-Version`(앱 버전)·`X-Client-App`(`mobile/android`)을 붙인다(서버 기록용, `CommunityAccountClient.versionHeaders`).

## 2. Standalone 흐름

```
설정 > 커뮤니티 계정 > "카카오 계정으로 연결"
  CommunityAuthService.startLogin()
    ├ verifier = base64url(Random.secure 32바이트) 43자, challenge = base64url(SHA-256(verifier))
    ├ 대기 로그인 {v, attempt_id, verifier, started_at} → secure storage `community_pending_login_v1`  (브라우저 열기 **전**)
    └ launchUrl(externalApplication):
        {SUPABASE}/auth/v1/authorize?provider=kakao
          &redirect_to=com.fentanest.mysafetyreport%3A%2F%2Fauth%2Fcallback
          &code_challenge=<S256>&code_challenge_method=s256
카카오 로그인(외부 브라우저 — 앱 WebView 에서 비밀번호를 받지 않는다, RFC 8252)
Supabase → com.fentanest.mysafetyreport://auth/callback?code=<uuid>   (실패: error/error_code/error_description, query 또는 fragment)
MainActivity(onCreate/onNewIntent) → 보관함 → MethodChannel community_auth → CommunityAuthService.handleCallbackLink
    ├ scheme/host/path 정확히 일치 아니면 무시(M10)
    ├ 소비 표시(`community_consumed_callback_v1` = SHA-256(kind|code))와 같으면 무시 — 새 대기 로그인이 있어도 (M02)
    ├ 대기 로그인 없음 / 10분 지남 → 무시 + "로그인을 다시 시작해 주세요"
    ├ 교환 **전에** 소비 표시 쓰고 대기 로그인 삭제 (어떤 경로로 다시 와도 두 번 교환하지 않음)
    ├ access_denied → 취소 안내 / 그 밖의 error → 다시 시작 안내
    ├ POST /auth/v1/token?grant_type=pkce {auth_code, code_verifier}
    │    bad_code_verifier·flow_state_not_found·flow_state_expired·네트워크 → 실패(같은 코드 재교환 안 함)
    ├ GET /auth/v1/user (Bearer) → id, user_metadata 닉네임(없으면 "카카오 사용자"), email 유무
    │    실패 → 새 세션 logout?scope=local 후 실패
    └ 후보를 **메모리에만** 두고 상태 confirmRequired
전역 확인 창(CommunityAuthPrompt, 어느 화면에서든) / 카드 버튼
    ├ "이 계정으로 연결" → secure storage `community_session_v1` 한 키에 한 번 쓰기. 옛 세션은 logout?scope=local(best effort)
    └ "취소" → 새 세션 logout?scope=local 후 버림. 기존 연결 그대로
```

- 다른 계정이 이미 연결돼 있으면(저장된 `user_id` ≠ 새 `id`) 확인 창·카드에 "지금 연결된 X 계정이 이 계정으로 바뀝니다" 경고.
- 후보는 메모리에만 있다. 확인 전에 프로세스가 죽으면 후보 세션은 저장되지 않고 서버 쪽에서 자연 만료된다(로그아웃 호출은 못 함).
- "이 계정으로 연결"은 한 번에 하나만 실행하고, 보안 저장소에 새 세션 저장이 성공한 뒤에만 후보를 지운다. 실패하면 확인 화면·후보를 유지하고
  "다시 눌러 주세요" 안내를 보인다. 확정 중에 누른 취소는 확정 결과를 기다린다(2026-10-04 서버 기술일지 D2-05, 서버 영속 후보와 같은 동작).
- Client 모드 서버 계정 카드: 서버 후보의 `is_different_data_owner` 를 읽어 웹과 같은 "서버의 신고 내역은 다른 계정의 것" 경고를 보이고(D2-06),
  관리 권한이 있으면 연결됨 화면에 "다른 계정으로 다시 연결"(서버 `/start`)을 둔다(D2-08).
- Supabase PKCE flow state 는 authorize 호출부터 300초. 앱의 10분 창은 늦게 온 링크에 "다시 시작" 안내를 하기 위한 것이고, 교환 자체는 Supabase 가 거부한다.

### 계정 연결이 막힌 화면의 후보 확인

`SetupScreen(accountRecovery: true)`에서도 `CommunityCandidateConfirmation`이
`confirmRequired` 후보의 이름·계정 변경 안내·“이 계정으로 연결”·“취소”를 표시한다.
설정 카드와 온보딩도 이 위젯을 사용한다. 전역 확인 창이 닫혀도 화면에서 다시 확인할 수 있다.
후보는 메모리에만 두며 `confirmCandidate()` 성공 전에는 저장 세션·토큰을 바꾸지 않는다.
확인이 끝나 `connected`로 바뀌면 기존 `CommunityGate._onAuthChanged()`가 저장된 새 세션으로
다시 검사한다. 취소하면 후보 세션만 로그아웃하고 기존 계정과 안전신문고 로그인 입력은 유지한다.
후보가 없으면 기존 안전신문고 로그인·다른 카카오 계정 로그인 동작을 유지한다.

`CommunityAccountClient`는 서버의 오류 문장을 화면으로 전달하지 않는다.
`services/server_error_message.dart`의 코드별 한국어 문구를 우선하고, 알 수 없는 코드는
기본 안내를 쓴다. 카카오 로그인 안내는 `auth_required`·`kakao_required`와
HTTP 401이면서 분류 결과가 `server_error`인 경우(본문에 오류 코드가 없는 거절)에 적용한다.
`client_upgrade_required` 등 다른 코드의 401은 해당 코드의 안내를 유지한다.
오류 코드·HTTP 상태·재시도 여부·대기 시간·부가 정보는 기존 분류 결과를 그대로 사용한다.
업데이트와 버전 안내는 사용자가 할 수 있는 앱 업데이트 안내로 통일한다.
설정의 공유 동의 상태는 표시할 때만 `동의함`·`동의 안 함`·`다시 동의 필요`·`확인 필요`로 바꾼다.
게이트와 카드는 `gate_state.dart`의 `hasCurrentConsent`를 함께 사용한다.
카드에 버전·해시 비교 조건을 따로 두지 않는다. `active`라도 이 판정을 통과하지 못하면 재동의를 안내한다.
다만 `requiredPolicyVersion`이 비었거나 없으면 재동의 안내 대신 `확인 필요`로 표시한다.
이 표시 예외가 실제 게이트 판정을 바꾸지는 않는다.
원래 응답·동의 저장값은 그대로 두고, 계정 연결 안내에는 카카오 계정이라는 말을 쓴다.

문구 대체는 외부 오류 응답을 사용자 안내로 바꾸는 경계에서만 한다.
`koreanServerText`는 입력 출처를 판별하지 않으므로 앱이 만든 로그나 결과에 사용하지 않는다.
작업 상태의 `message`·`label`·`log`, 복원된 작업 로그, 저장된 별점 결과,
동기화 로그 스트림과 그 안의 신고번호·코드는 원문 그대로 표시한다.
점검·업데이트 공지 같은 운영 안내도 오류 응답이 아니므로 문구와 저장값·공지 해시·판정을 유지한다.
`DbOptimize.fetchEnvelope`에서 새 실패 진단을 만들 때만 빈 결과는 `missing_result`,
영문 오류 문장·예외는 `fetch_failed_auth`·`fetch_failed_permanent`·`fetch_failed_retryable`로 기록한다.
기존 코드형 오류와 한글 안내는 보존하며, 원래 오류로 먼저 분류한 뒤 note만 만든다.
이미 저장된 note·로그·신고번호에는 이 변환을 적용하지 않는다.

공식 로그인 거절 사유는 한글이 있으면 SMS·Wi-Fi·CSV·EXIF 같은 약어가 섞여도
원문을 그대로 표시한다. 한글이 없는 외부 거절 문장에만 한국어 기본 안내를 사용한다.
기존 RSA 실패의 일시 오류 분류는 유지한다.
공지 본문·동의문·신고 원문·사용자 이름·파일명에도 오류 문구 대체를 적용하지 않는다.

### 세션 공급 (`getAccessToken` / `getAccessTokenResult`)

- 만료 60초 전부터 `POST /auth/v1/token?grant_type=refresh_token {refresh_token}`. 동시 호출은 `Future` 하나를 공유(single-flight) → 갱신 한 번.
- 성공: **회전된 access+refresh 를 한 번에** 저장. 갱신 중 저장된 refresh token 이 바뀌었으면(연결 해제·교체·다른 isolate 의 갱신) 덮어쓰지 않고 현재 값을 쓴다.
- `refresh_token_not_found` / `refresh_token_already_used` / `session_not_found` / `session_expired`(또는 400 `invalid_grant`) → 토큰을 지우고 계정 표시 정보만 남긴 채 `reauth_required`("다시 로그인 필요").
- **카카오 연결 끊김 확인(D290, 2026-11-17).** 위 응답만으로는 "끊어서 지워진 계정"과 "로그인 만료"를 가를 수 없어 서버 신호 함수 `community-kakao-unlink-check`에 묻는다. 요청·응답 모양(경로·본문·답 분류)은 `lib/community/gate/kakao_unlink_signal.dart` 한 파일에 있고, 전송은 `CommunityAccountClient.kakaoUnlinkCheck`가 공통 전송 경로로 한다(전송 패킷을 만드는 파일 목록을 늘리지 않는다).
  - 칸 `community_kakao_unlink_probe_v1`(보안 저장소): `user_id`·`login_instance`·`access_token`(묻기 전)·`stage`. 단계는 `ask` → `confirmed` → `notice` 순서로만 간다. `ask`는 새로고침이 invalid grant로 끝난 자리(`_refreshLocked`)에서 토큰을 지우기 전에 쓴다(못 쓰면 토큰을 지우지 않는다). `_retireExpected`에는 두지 않는다(다른 발급처 세션 폐기도 지나간다).
  - 묻기·적용은 게이트(`CommunityGate._kakaoUnlinkStep`)가 한다. 게이트는 앞쪽 isolate에만 있으므로 다른 isolate의 새로고침은 칸만 남긴다. 한 확인에 한 번 묻고, 철회 대기 판정보다 앞이다.
  - 200 `unlinked:true`만 "예"다. `false`·코드 `auth_required`가 있는 401은 칸을 지운다. 그 밖(코드 없는 401·404·429·5xx·네트워크)은 칸을 남기고 다음 확인에 다시 묻는다. 400은 칸을 남기고 하루 뒤에만 다시 묻는다.
  - 토큰이 없는 폰은 저장 세션 `user_id` + `community_connection_v1`의 `connection_secret`(같은 서버에 등록한 것만)으로 묻는다. "아니오"는 저장하지 않고 물은 때만 커뮤니티 DB meta `kakao_unlink_asked`에 적어 하루 뒤 다시 묻는다.
  - 적용(`stopSharingAfterKakaoUnlink`)은 로컬 정리를 계정 변경 줄 **밖**에서 먼저 한다. `CommunityReset.complete`의 `stopWork`가 작업 세대를 올리고 문맥을 지우므로 줄 안에서 하면 그 줄의 `AccountChangeGuard.check()`가 늘 실패한다. 세션 끊기(`retireKakaoUnlinkedSession`)만 줄 안에서 하고, 저장 세션이 칸의 세션이 아니거나 로그인이 진행 중이면 `beforeBegin`에서 멈춘다(미완 전환이 남지 않는다). `disconnect()`는 쓰지 않는다(로그인 후보를 버리고 누구 세션이든 지운다).
  - 로그인 확정(`confirmCandidate`)은 진행 중인 적용이 끝날 때까지 기다린다.
  - 묻기 전에 대기를 본다: 서버 전체 대기(`CloudAvailability.coolingDown`) 중이면 묻지 않고, 신호 함수가 429·503에 준 `Retry-After`(커뮤니티 DB meta `kakao_unlink_retry_at`)가 남아 있어도 묻지 않는다. 칸은 그대로다. 신호 함수의 429·503은 공용 대기에 적지 않는다(`RoutePolicy.keepsOwnWait` — 그 함수만의 한도라 업로드·상태 확인을 멈출 이유가 아니다).
  - 묻기의 오류: 시간 초과·네트워크만 "답 없음"이다. 공통 전송 경로의 거절과 내부 오류는 `KakaoUnlinkCheckFault`(`egressRefused`·`internalError`)로 올라가 진단에 따로 남고(`CommunityGate.kakaoUnlinkFault`), 공유·칸은 건드리지 않는다.
  단, 그 사이 다른 isolate 가 이미 회전했으면(저장값이 바뀜) 재로그인 상태로 바꾸지 않는다.
- 네트워크·5xx·429 → 세션 유지. access 가 아직 유효하면 그대로 주고, 만료됐으면 `temporarilyUnavailable`.
- 백그라운드 isolate(예: workmanager)에서도 보안 저장소를 읽어 쓸 수 있다. single-flight 는 isolate 안에서만 유효하므로
  isolate 사이 동시 갱신은 위 "저장값 비교"와 GoTrue 의 refresh token 재사용 허용 간격으로 완화한다(완전한 프로세스 락은 아님).
- **세션이 있다고 백그라운드 실행 권한이 생기지 않는다**(M09). 실행 시점은 Android 스케줄러·기존 서비스가 정한다. 아직 이 세션을 쓰는 업로더는 없다.

### 카카오 로그아웃 (`disconnect()`)

`disconnect()`: 진행 중 갱신을 기다린 뒤 `POST /auth/v1/logout?scope=local`(Bearer, best effort; access 가 만료됐으면 먼저 갱신) →
로컬 세션 삭제. 결과에 서버 로그아웃 확인 여부(204/200)를 돌려주고 안내 문구를 나눈다.
**scope 를 빼면 GoTrue 기본값이 global(모든 기기 로그아웃)이므로 항상 `scope=local`.**
이 함수 자체는 신고 자료를 건드리지 않는다. 화면의 "카카오 로그아웃"은 `lib/community/kakao_logout.dart` 를 거쳐 자료를 먼저 지운다(아래).

### 카카오 로그인 필수·자료 주인 (2026-09-27 사용자 결정, PC `services/account_data.py` 와 같은 규칙)

- 카카오 로그인 없이는 쓸 수 없다(게이트·온보딩). 로그인만 푸는 "연결 해제"(설정 카드 버튼, Client 카드의 서버 연결 해제,
  `CommunityServerLinkService.disconnect`, `ServerContract.communityAuthDisconnectPath`)는 주석 처리했다. 서버 경로도 없앴다.
- **카카오 회원번호** `kakaoMemberId(user)`: `/auth/v1/user` 의 `identities[provider=kakao]` → `identity_data.provider_id` → `sub` → `id`(숫자만).
  `user_metadata` 는 쓰지 않는다. 로그인 확정 때 세션 `kakao_id` 로 저장(재로그인 필요로 바뀌어도 남김). 이 기능 전 세션은 `currentKakaoId()` 가 한 번 받아 채운다.
  실패는 `CommunityKakaoIdUnavailable(code: auth_unavailable|user_mismatch|kakao_id_missing)`.
- **주인 표시**: 개인 DB `sync_meta['kakao_member_id']`(서버 `mysafety_sync_meta` 와 같은 키, 교환 때 그대로). 게이트(Standalone writer)의 `checkOwner`는 읽기만 하며, 비어 있으면 `empty`를 돌려준다.
  초기 설정에서 카카오 로그인 결과를 사용자가 확인한 뒤 `adoptOwnerIfEmpty`가 빈 주인만 기록한다.
  기록 트랜잭션 안에서 DB·공식 설정 범위와 기존 표시·보호 설정을 다시 확인한다.
  게이트는 기존 주인이 맞는 경우만 연결 등록·갱신을 진행하고 성공 뒤 공유 context를 켜기 전에 주인을 재확인한다.
  연결만 일시 실패하면 주인이 확인된 자료를 계속 열 수 있다. 연결 재시도 대기 중에도 같은 로그인·모드의 상태 확인 캐시(10분)가 유효하면 한국어 연결 안내와 재시도 버튼을 보인다. 서버 대기 중에는 버튼을 잠그고 기다려야 한다는 안내를 붙인다.
  일시 실패의 대기 마감에 포그라운드 타이머와 기존 백그라운드 복구 작업을 함께 예약한다.
  대기 중 수동 재시도가 캐시를 돌려줘도 타이머는 남긴다. 로그인·모드 변경으로 무효화되면 타이머와 이전 목록 오류를 지운다.
  로그아웃 상태에서는 목록 오류를 표시하지 않으며, 이전 로그인에서 시작한 목록 응답은 기존 scope 검사로 버린다. 이미 주인이 확인된 자료의 업로드 연결 충돌 때 로컬 사용은 유지한다. 이미 잘못 적힌 표시는 자동으로 바꾸지 않고 기존 사용자의 자료 지우기 버튼으로 처리한다.
- **카카오 로그아웃**(설정 카드·온보딩): 확인 창 "로그아웃하면 이 기기에 저장된 신고 내역이 모두 지워집니다…" → `LocalDbService.wipeReportData('kakao_logout')`
  (커뮤니티 데이터셋 선회전 → 한 트랜잭션에서 `geocode_cache`·`android_metadata`·FTS 보조 표 밖의 모든 표 행 삭제, `sync_meta` 는 `watchlist` 만 남김, 백업 없음)
  → 게이트 무효화 → `disconnect()`. 동기화·지도 변환 중이면 `DbBusyException` 으로 아무것도 지우지 않고 로그인 유지.
  삭제는 백업·복원과 같은 파일 배타 구간에서 한다(막 시작한 작업은 끝날 때까지 기다리고, 새 작업은 삭제 뒤에 돈다).
  주인 표시를 읽지 못하면 로그아웃하지 않는다("주인 없음"으로 보고 남의 자료를 지우지 않게).
  지우지 않는 경우: Client·데모 모드, 지금 계정이 주인과 **다르다고 확인된** 경우(남의 자료).
- **가져오기·복원 거절**: `importFromServerDb`(서버 DB `mysafety_sync_meta`)·`replaceFromBackup`(백업·직전 DB 되돌리기, `sync_meta`)은
  버전 검사 바로 뒤, 무엇이든 바꾸기 전에 `_refuseForeignOwner` — 주인이 없거나 다르거나 로그인 계정 번호를 모르면 `ForeignDatabaseException`.
  Client 모드의 서버 업로드 복원은 서버가 같은 규칙으로 409 를 준다.

## 3. Android 딥링크

- `AndroidManifest.xml` MainActivity 에 intent-filter `VIEW`/`DEFAULT`/`BROWSABLE`,
  `scheme="com.fentanest.mysafetyreport" host="auth" path="/callback"`(path 는 정확히 일치).
  `<queries>` 의 `appsafetyreport`(공식 안전신문고 앱 실행, outbound)와 별개다.
- 같은 activity 에 `flutter_deeplinking_enabled=false` meta-data. Flutter 3.27+ 는 기본으로 intent data 를 Navigator 라우트로 밀어 넣는데,
  이 앱은 named route 가 없어 오류가 나고 인가 코드가 라우트 이름으로 새므로 끈다. 기존 알림·바로가기 intent 는 data 가 없어 영향 없음.
- `MainActivity.captureCommunityAuthLink()`: `onCreate`(super 전)와 `onNewIntent`(super 전)에서 scheme/host/path/userInfo/port 가 정확히 맞을 때만
  링크를 companion 보관함(한 칸, 프로세스 범위)에 넣고 `intent.data = null` 로 지운다. `savedInstanceState != null`(프로세스 복원)이나
  `FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY`(최근 앱에서 다시 열기)면 받지 않는다 — 시스템이 옛 intent 를 다시 주는 경우라서.
  기존 `handleNavIntent`(extras `nav_tab` 등)는 그대로 이어서 불린다.
- MethodChannel `com.fentanest.mysafetyreport/community_auth`:
  - Dart → Kotlin `takePendingLink`: 보관함 링크를 돌려주고 비운다. 첫 호출 때 Kotlin 이 "Dart 준비됨" 표시.
  - Kotlin → Dart `onCommunityAuthLink`(인자 없음): 준비된 뒤 새 링크가 오면 신호만. Dart 는 다시 `takePendingLink`.
  - 링크 원문은 `takePendingLink` 한 경로로만 전달된다. 로그에 남기지 않는다.
- Dart 핸들러는 `main()` 에서 `CommunityAuthLinkChannel.start` 로 등록 → SetupScreen·설정 등 어느 화면에서든 콜드 스타트 링크를 받는다
  (기존 `permissions` 채널 핸들러는 MainNavigationScreen 에서만 등록됨).
- 확인 창·안내는 `MaterialApp.navigatorKey/scaffoldMessengerKey`(`communityAuthNavigatorKey`/`communityAuthMessengerKey`) +
  `MaterialApp.builder` 의 `CommunityAuthPrompt` 로 띄운다.
- `launchMode="singleTop"`, `taskAffinity=""` 는 바꾸지 않았다. 브라우저가 새 task 로 액티비티를 하나 더 만들더라도
  대기 로그인·소비 표시가 보안 저장소에 있어 새 엔진에서도 한 번만 교환된다(두 엔진이 **동시에** 같은 링크를 받는 경우의 완전한 원자성은 없음 — 실기기 미검증).

### 보안 메모

- 커스텀 스킴은 다른 앱도 등록할 수 있다. PKCE(verifier 는 이 기기 밖으로 나가지 않음)가 가로챈 코드의 교환을 막는다.
  향후 강화: 검증된 Android App Links(https 복귀 주소, `assetlinks.json`)로 바꾸기. redirect 는 `CommunityAuthConfig.redirectUri` 한 곳에 있다.
  운영 도메인 없이 App Links 를 완료라고 하지 않는다.
- `allowBackup="false"` 그대로. `flutter_secure_storage` 는 `encryptedSharedPreferences: true`(Keystore) — 안전신문고 비밀번호와 같은 설정, 다른 키.
- 비밀 키 방지: `sb_secret_` 키와 role 이 `service_role` 인 JWT 는 설정 단계에서 거부.

## 4. 빌드 설정

```sh
flutter build apk --dart-define=COMMUNITY_SUPABASE_URL=https://<project>.supabase.co \
                  --dart-define=COMMUNITY_SUPABASE_PUBLISHABLE_KEY=sb_publishable_...
```

- 둘 중 하나라도 없으면 "설정되지 않음"(로그인 버튼 없음). URL 은 https 만. 디버그 빌드에서만 `http://127.0.0.1`·`http://10.0.2.2`(로컬 Supabase) 허용.
- 기존 릴리즈 스크립트(`build_android_*.sh`)에는 아직 넣지 않았다(서명·릴리즈 경로는 승인 범위 밖). 넣을 때 공개값만 넣는다.
- **Supabase 대시보드 Auth > URL Configuration > Redirect URLs 에 `com.fentanest.mysafetyreport://auth/callback` 을 정확히 등록해야 한다.**
  (웹 중계 콜백 `https://safeauth.worklazy.net/callback.html` 과 별개 항목.) Kakao provider 활성화도 필요.

### 코드 대조 정정 — 빌드 설정 (2026-10-08)

위의 "릴리즈 스크립트에는 아직 넣지 않았다"는 초기 구현 기록이다. 현재는
`build_android_common.sh:prepare_community_public_config`가 두 공개값을 빌드에 주입한다.
GitHub의 정식·개발 APK 워크플로는 Repository Variables의 `LOCAL_SUPABASE_URL`과
`LOCAL_SUPABASE_PUBLISHABLE_KEY`를 읽어 기존 `COMMUNITY_SUPABASE_URL`·
`COMMUNITY_SUPABASE_PUBLISHABLE_KEY` 환경변수로 전달한다. Dart define 이름은 그대로다.
GitHub 값만 변경하면 이미 설치된 앱에는 적용되지 않으며, 새 빌드부터 적용된다.

### 로컬 운영 도구의 셀프호스트 접속

에이전트/CLI의 접속 설정은 레포 루트 `.env.supabase.local`에서 읽는다.
변수 목록과 용도는 `.env.supabase.local.example`에 두며, 실제 파일은 gitignore 대상이고 권한 600을 사용한다.
`LOCAL_SUPABASE_URL`·`LOCAL_SUPABASE_PUBLISHABLE_KEY`는 API 접속용,
`LOCAL_SUPABASE_DB_URL`은 PostgreSQL 접속용이다. 관리자 API 작업 시에는 서버가 제공하는
`LOCAL_SUPABASE_SECRET_KEY` 또는 `LOCAL_SUPABASE_SERVICE_ROLE_KEY`를 사용한다.
서버가 같은 호스트에 있으면 `LOCAL_SUPABASE_COMPOSE_DIR`에 Compose 파일 디렉터리를 둘 수 있다.
설정값을 로그·채팅·커밋에 출력하지 않는다. 파일이 존재해도 접속 성공을 의미하지 않는다.
이 파일은 앱/CI에 자동 주입되지 않으며, 클라우드 CLI 로그인과 프로젝트 link를 바꾸지 않는다.
셀프호스트 DB 명령은 해당 접속 문자열을 명시해 실행한다.

## 5. Client: 서버의 커뮤니티 계정

- 서버 `/api/v1/app/config` 의 `capabilities` 에 `community_account` 가 있을 때만 설정 > "서버 연결" 아래 카드를 보인다
  (`ReportProvider.communityAccountSupported`). 없으면 카드 없음. 있는데 404 면 "서버가 이 기능을 아직 지원하지 않습니다".
- 경로(`ServerContract.communityAuth*Path`): `GET status`, `POST start {device_label?}`, `POST confirm {request_id}`,
  `POST cancel {request_id?}`. 성공 `{"data": STATUS}`. (`POST disconnect` 는 2026-09-27 에 없앴다 — 서버의 카카오 로그아웃은 서버 관리자 화면에서만, 자료가 지워진다.)
  Kotlin `ServerContract.kt` 에는 넣지 않았다 — Kotlin 은 이 API 를 부르지 않고, 그 파일은 Kotlin 이 쓰는 경로만 둔다.
- 오류: 403(`permission_required`) → "서버 관리자 화면에서 이 기기의 커뮤니티 계정 관리 권한을 허용해야 합니다." / 404 → 미지원 /
  503 `community_disabled`·`community_unconfigured` / 409 `no_pending`·`request_mismatch`·`invalid_state` / 410 `expired` /
  429 `rate_limited` / 502 `relay_unavailable` / 네트워크 → "서버에 연결할 수 없어 요청을 시작하지 못했습니다"(시작 때).
  `code` 는 최상위·`detail.code`·`error.code` 어디서든 읽는다.
- start/confirm/cancel 은 자동 재시도하지 않는다(중복 부작용 방지). 상태 조회만 카드가 보이고 앱이 앞에 있으며
  상태가 `pending`/`confirm_required` 일 때 3초마다.
- `bootstrap_url` 은 1회용 민감 링크: https 일 때만 외부 브라우저로 열고, 화면에 글자로 보이거나 복사·로그·저장하지 않는다.
  화면에는 비교코드(`display_code`)를 크게 보이고 "브라우저에서 비교코드가 같은지 확인하세요".
- 로그인 뒤 "연결된 서버를 확인해 주세요" + 서버가 검증한 표시 이름 + "이 계정으로 연결"/"취소"(`is_different_account` 면 교체 경고).
- `can_manage=false` 면 조작 버튼 대신 권한 안내.

## 6. 왜 supabase_flutter 를 쓰지 않았나

- `PROJECT_RULES.md` §1: 광범위 SDK/패키지 추가는 별도 승인 없이 하지 않는다. supabase_flutter 는 app_links·gotrue·realtime 등을 함께 끌어오고,
  기본 세션 저장소가 SharedPreferences 라 토큰 정책(M08)에 맞추려면 저장 adapter 를 따로 검증해야 한다. 자동 딥링크 처리와 MainActivity 처리의
  중복 교환(M02) 위험도 생긴다.
- 필요한 것은 REST 네 개(authorize URL, pkce 교환, user, refresh, logout)뿐이라 기존 의존성(`http`, `crypto`, `url_launcher`,
  `flutter_secure_storage`)으로 좁은 어댑터를 만들었다. 계약 기준: GoTrue v2.197.0(protocol.md §6). Supabase Auth 가 응답 모양을 바꾸면 이 파일을 고친다.
  오류 코드는 `error_code` → 문자열 `code` → `error` 순으로 읽는다.

## 7. 저장 키 (모두 FlutterSecureStorage)

| 키 | 내용 | 지우는 때 |
|---|---|---|
| `community_session_v1` | JSON `{v, access_token, refresh_token, expires_at(초), user_id, display_name, has_email, connected_at, state, kakao_id?}` | 카카오 로그아웃, 모드 변경. 재로그인 필요 시 토큰만 비움 |
| `community_pending_login_v1` | JSON `{v, attempt_id, verifier, started_at(ms)}` | 복귀 링크 처리(모든 결과), 취소, 모드 변경, 브라우저 열기 실패 |
| `community_consumed_callback_v1` | 마지막으로 소비한 복귀 링크의 SHA-256 hex(코드 원문 아님) | 모드 변경 |

토큰·세션은 SharedPreferences·sqflite 에 넣지 않는다. 백업·DB 내보내기 대상 아님.
예외(2026-09-27): 자료 주인 카카오 회원번호만 개인 DB `sync_meta['kakao_member_id']` 에 둔다(스키마 변경 없음, 교환 대상).

## 8. 검증 상태 (2026-09-25)

- 단위/위젯 테스트: `test/services/community_auth_pkce_link_test.dart`, `community_auth_service_test.dart`,
  `community_server_link_service_test.dart`, `test/widgets/community_account_cards_test.dart` — MockClient·보안 저장소 mock 만 사용.
- **미검증(NOT RUN)**: 실기기/에뮬레이터 콜드 스타트·onNewIntent 복귀(M01), 실제 hosted Supabase + 카카오 로그인, 두 액티비티 인스턴스 경합,
  백그라운드 isolate 에서의 실제 갱신(M09), 실서버(safetyreport) 커뮤니티 API 연동. **iOS 는 구현·검증하지 않았다**(URL scheme 등록 없음).

## 공식 계정 바인딩 계약 확장

중앙 계정 1개와 공식 계정 해시 1개를 양방향 1:1로 연결한다. `status`의 `official_account`
(`dataset_key`, `bound_at`)는 호출한 사용자 자신의 바인딩이다. 연결 등록의 409
`official_account_mismatch`는 재로그인/계정 변경 안내, `official_account_taken`은 운영자 문의 안내로 표시한다.
상대 계정 정보는 표시하지 않는다.

`contributions-delete` 응답의 `official_account_released:true`를 확인해야 로컬 계정 초기화를 완료한다.
해제 확인 없는 구서버 응답도 성공으로 간주하지 않는다. 공식 계정 ID/해시는 개인 DB에 저장하지 않고,
복원은 카카오 주인만 검사한다. 세부 규칙은
[data-contracts.md](data-contracts.md#공식-계정과-개인-db-소유권), 진입/장애 정책은
[community-gate.md](community-gate.md#공식-계정-11-대조와-복구)를 따른다.

### 코드 대조 정정 — 모바일 공유의 묶임 확인 (2.7.7)

모바일 공유 설정은 현재 개인 DB 주인과 일치하는 세션으로 `binding-check` v1을 읽는다. 다른 계정에 묶인 경우에만 서버가 반환한 가린 닉네임과 이메일을 표시한다. 다른 계정의 임시 세션은 묶임 변경 번호를 재확인하는 데 사용한다. 자료 주인 변경을 사용자가 확인하고 개인 DB와 보호 자격을 확정한 뒤에야 임시 세션을 일반 공유 후보로 넘긴다. 동의는 계정별로 확인해 재사용하고, 다른 writer가 있는 기기 전환은 사용자 선택을 기다린다. 마지막 연결 등록이 묶임 충돌로 거절되면 현재 묶임을 다시 읽는다.

후보 표시와 취소는 기존 공유 세션의 정착 상태를 바꾸지 않는다. 실제 공유 세션 변경은 공유 접근을 재검사하며, 개인 DB·공식 계정·설정 범위에 유효한 개인 열람 근거를 유지한다. 자료 주인 변경이 DB에 기록된 상태에서 원래 공식 로그인 범위를 잃으면 저널이 개인 DB 열기를 막는다. 기존 안전신문고 계정과 DB에 기록된 카카오 주인을 화면에서 확인하면 기존 저널 마무리 절차를 다시 실행한다.

## 다시 불러오기에서 서버 로그인 복구

Client의 다시 불러오기 조회·시작·재개가 `server_login_required`를 받으면 서버 안내 문구와
`서버 커뮤니티 계정 로그인` 버튼을 표시한다. 버튼은 `CommunityServerAccountCard`를 별도 화면에서 열며,
기존 PC 페어링·브라우저 인증·계정 확인 흐름을 사용한다. 화면을 닫으면 다시 불러오기 상태를 재조회한다.

구버전 PC의 `user_token_required`는 서버 세션 부재도 포함한다. 휴대폰 인증 상태가 `connected`이고
해당 요청에 사용 가능한 토큰이 있었으면 서버 로그인 필요 가능성을 안내한다. 이 판단은 화면 이동에만
사용하며 사용자 일치·관리 권한 검증을 대체하지 않는다. 휴대폰 로그인이 없으면 기존 휴대폰 온보딩을,
`cloud_unavailable`이면 기존 재시도를 유지한다.

### 코드 대조 정정 — Client 인증 주체

| 기존 설명 | 코드 기준 정정 |
|---|---|
| "계정이 다르면 이 앱의 계정으로 따로 동의"(2026-09-27 안내 카드) | 2026-10-22 정정: **Client 는 서버와 같은 카카오 계정만** 쓴다. 휴대폰 status 의 `account.fingerprint` 와 PC 게이트의 `account.fingerprint` 가 둘 다 32자리 16진이고 다르면 게이트 `client_account_mismatch` 잠금(동의·철회 불가, "로그아웃 후 다시 로그인" — 휴대폰 세션만 지움). 닿지 못함·형식 이상·지문 없음은 잠그지 않고, 같은 계정 확인 또는 서버 계정 정보가 사라지면 푼다. 판정 `serverAccountMismatch`·`clientAccountVerdict`(gate_state.dart), 잠금은 PC 주소·키 범위로 prefs `community_client_account_lock_v1` 에 둔다. |
| Client 폰에 세션이 없고 서버 API만 호출 | 위 모드 표는 서버 계정 연결용 세션만 설명한다. 현재 Client에서도 앱 필수 게이트용 휴대폰 세션은 별도로 저장하며, 민감한 서버 작업에는 그 사용자 토큰을 전달해 서버 계정과 일치하는지 확인한다. 서버 계정 세션은 계속 PC에만 저장한다. |

## 다른 휴대폰이 공유를 시작한 뒤 다시 연결 (D133)

저장 연결의 status가 `superseded`이거나 업로드가 `writer_superseded`를 받으면 게이트는 표시용 `writerSuperseded` 상태를 세운다. 기존 신고 열람과 계정·신고 주인 확인은 유지하고, 업로드만 멈춘다. 설정 계정 카드, 접힌 업로드 패널 위, 데이터 로딩·오류 중에도 보이는 대시보드 배너에 같은 안내와 **이 휴대폰에서 다시 연결** 버튼을 쓴다. 확인 창에서 다른 휴대폰의 업로드가 멈춘다고 설명한 뒤 기존 `requestTakeover()`를 호출한다. 취소와 로그인 범위 변경에는 등록 요청을 하지 않는다.

업로드 결과 `writer_superseded`는 일반 `blocked_gate`와 구분한다. 로컬 community DB v5는 `upload_runs` 표의 기존 행을 그대로 복사해 이 결과 코드를 허용한다. 2.6.4의 저장 연결은 새로 로그인하거나 저장 값을 바꿀 필요 없이 첫 게이트 확인에서 안내 대상이 된다. 앱 시작·주기 확인은 자동으로 업로드 연결을 가져오지 않는다.

재연결 전에 이전 연결·계정·동의·신고 범위를 `writer_reconnect_pending_v1`에 기록한다. 새 연결이 수락되고 context가 활성화되면, 같은 범위의 최신 미전송 신고만 새 event/revision으로 복사해 보낸다. 기존 journal과 신고 원본은 지우거나 덮어쓰지 않는다. 같은 범위·같은 신고의 이전 미전송 대기 행은 새 대기 행으로 원자적으로 바꿔, 전송 성공 뒤 이전 차단 건수가 남지 않게 한다. 다른 사유로 보류된 행은 유지한다. payload·해시·수집 시각·원문은 보존하며 새 연결의 ID·epoch를 쓴다. 이미 저장 확인된 자료, 다른 계정·동의·자료 묶음, 삭제·보류된 신고, 개인 저장 실패는 재전송하지 않는다. 의도 표시는 처리와 같은 트랜잭션에서 지우므로 중단 후 다시 시작해도 중복 발급하지 않는다. v3로 전환된 범위의 이전 기록은 기존 v3 복구 경로가 처리하며 이 복사는 건너뛴다.

성공 뒤 백그라운드 작업을 등록하고 업로드 제어기를 `recovery`로 깨운다. `writer_superseded`는 반복 타이머를 예약하지 않는다. `UserActionNotifier`는 같은 사유를 한국 날짜 기준 하루 한 번 알리고, 알림 권한이 없어도 앱 안 안내를 보존한다. 백그라운드 업로더도 저장된 사유를 읽어 일반 연결 오류와 구분한다. 연결 확인이 성공하면 이 사유만 해제한다.

동의 이력의 계정별 쓰기 큐는 가장 최근 작업이 끝났을 때만 목록에서 제거한다. 뒤에 대기 중인 쓰기는 앞 작업의 완료·실패 후에도 순서를 유지한다. 완료된 Future가 이전 실행 범위에 남아 다음 쓰기를 붙잡는 현상을 막으며, 위젯 확인 뒤 같은 계정의 업로드 시험을 연속 실행해 검증한다.


### D133 검수 후속: 로그인으로 이어진 takeover

이 앱에서 카카오 로그인 또는 동의를 마쳐 `_claimRequested`로 저장된 `superseded` 연결을 가져오는 경우도, 연결 등록 전에 버튼 경로와 같은 `_prepareWriterReconnect`를 거친다. 같은 계정·동의·자료 범위의 `writer_reconnect_pending_v1`을 기록하고, 연결 성공 후 `_activateContext`에서 동일한 원자 교체를 수행한다. 현재 게이트 확인이 끝난 뒤 작업 등록과 `recovery` 깨우기를 이어서 실행한다. 자동 갱신만으로 takeover하지 않는 규칙은 유지한다.

필요한 계정 확인값·동의·연결·자료 범위가 없거나 로컬 기록이 실패하면 `ReconnectPreparationFailure` 또는 고정된 실패 코드로 구분한다. 연결 등록 전에 멈추고 원본과 대기를 보존한다. `SR_RECONNECT prepare_failed (<고정 코드>)` 로그에는 계정값·연결값·비밀값·원문·예외 문장을 넣지 않는다. 게이트의 `reconnectPreparationFailed` 상태는 업로드 패널 등 공통 안내에 “다시 연결할 준비를 마치지 못했어요. 신고는 그대로 있어요. 잠시 뒤 다시 눌러 주세요.”를 보여 준다. 준비 성공 또는 로그인·자료 범위가 바뀌면 이 안내를 해제한다.

`_setWriterSuperseded`는 값이 같으면 알림 갱신을 호출하지 않는다. 업로드 저장소가 있는 새 게이트의 첫 확인에서는 저장된 표시 상태를 읽어 복원하므로, 백그라운드에서 기록한 중단 표시도 현재 연결이 정상임을 확인한 뒤 한 번만 해제한다. 표시 저장소를 읽지 못해도 실제 연결 확인은 계속한다.

## 공유 패널과 이전 연결 대기 복구 (D136)

Terra의 공유 패널·백업·서버 대조 조사와 D136을 기준으로 구현했다. 조사에 사용한 개인 신고 DB에는 공유 이력이 없으므로 화면의 851행과 다시 공유 후보 2,939행의 건별 유래는 여전히 미확정이다. 로컬 표시 결함을 고쳤다는 사실을 사용자 실자료의 누락 판정으로 해석하지 않는다. 임의 재연결·재공유를 해결책으로 안내하지 않는다.

Legacy 패널 집계는 `report_latest`가 가리키는 최신 saved·eligible 행만 읽는다. local dataset·project namespace·dataset key·fingerprint·consent grant가 현재 범위와 같아야 하며 연결 ID는 제한하지 않는다. 대기·보류·전송 불가·로그인 필요는 미ACK 최신 행으로 각각 신고당 한 번만 센다. 이전 이벤트와 outbox는 진단 증거로 남지만 현재 실패 건수에는 들어가지 않는다. 마지막 저장 확인 시각도 최신 신고의 ACK 기록에서 읽는다. v3 활성 범위의 지난 실행 숫자는 내부 진단용으로 유지하고 legacy와 더하지 않는다. `countsAreReports=false`로 표시하여 패널에서 현재 신고 건수·현재 실패로 쓰지 않고 마지막 저장 확인 시각만 보인다.

패널은 한 줄 요약과 별도 줄의 대기·확인 필요·로그인 필요 건수 및 확인 시각만 보인다. 완료된 backfill의 실행 통계, filled/unfilled 작업 횟수, 과거 ACK/지도 건수·projection, 요청 번호·내부 오류 코드·예외 원문은 표시하지 않는다. 진행 중 backfill의 sent/available은 해당 실행의 신고 진행량으로만 표시한다. 서버의 현재 공개 여부를 조회하지 않으므로 ‘지도에 나왔음/지도 대기’로 단정하지 않는다. 버튼은 Wrap으로 배치하고 좁은 화면·큰 글자 위젯 시험을 한다.

D133의 명시적 재연결 또는 로그인 후 takeover가 기존 복구 의도를 기록한 뒤, 같은 범위의 `context_mismatch` blocked 대기도 복구 후보에 포함한다. 여러 번 연결을 바꾸기 전의 대기도 최신 신고이면 포함하되 현재 project namespace까지 확인한다. 개인 저장 성공·eligible·미ACK·허용된 연결 차단 사유만 새 event/revision을 발급한다. payload·원문·수집 시각은 보존하고 현재 연결 ID·epoch를 쓴다. 새 이벤트와 최신 포인터 변경 및 교체 대상 옛 outbox 정리는 한 트랜잭션이다. 삭제 표시를 트랜잭션 안에서도 다시 확인하고, 삭제·제외·다른 범위·이미 ACK·개인 저장 실패·sticky-v3 기록과 진행 중 in-flight는 재발급하지 않는다. 옛 journal은 수정하지 않으며 실패하면 전체 롤백한다.

‘이전에 모은 신고 다시 공유’는 서버에 이미 저장된 신고까지 후보로 잡았으므로 패널에서 숨겼다. 내부 reshare API의 의미는 이 변경에서 바꾸지 않는다. 다시 노출하려면 서버 저장 여부를 제외하는 동일한 후보/실행 정의부터 확정해야 한다.

### 공유 DB 진단 사본

일반 `backup_data_*.db`의 기존 개인 DB 복원 호환성을 유지한다. 공유 DB를 그 파일에 병합하거나 복원하면 오래된 연결·ACK·삭제 표시를 되살릴 수 있으므로 **공유 기록 저장**을 별도로 제공한다. `sharing_records_<시각>.db`에는 community.db의 모든 표·인덱스·view·trigger·메타값(공유 범위, journal, outbox, report_latest, ACK, 삭제 보호 등)이 담긴다. 토큰·연결 비밀은 기존대로 secure storage에 있고 내보내지 않는다. 신고 원문과 계정 식별 정보가 포함되는 진단용 개인 자료임을 UI에 알리며 자동 전송하지 않는다.

SQLite 트랜잭션과 `copyReadOnlyDatabaseSnapshot`으로 WAL을 포함한 일관된 사본을 만들고 행·값·타입·무결성을 검사한다. 원본 DB를 닫거나 체크포인트·교체·삭제하지 않는다. 새 private 임시 파일만 사용하고 실패한 사본은 지운다. 기존 파일과 원본 경로에 덮어쓰지 않는다. Documents 저장/Android 7~9 위치 선택과 취소/완료 안내는 기존 DB 저장 경로를 쓴다. 임시 사본은 finally와 기존 캐시 정리로 제거한다. 개인 DB와 공유 DB 두 파일을 동시에 찍은 스냅샷은 아니며 각각의 생성 시각을 기준으로 대조해야 한다. 파일 관리에서도 ‘공유 기록 (문제 확인용)’으로 표시하고 복원용 DB 백업 분류에서 제외한다. 공유 사본은 개인 DB 형식 판정에서 unknown이므로 DB 복원에 사용할 수 없다. 새 스키마·복원 기능·연결 자동 활성화는 추가하지 않는다.


## 연결 확인 후 최신 미전송 자동 복구 (851 수정, 2026-11-08)

사용자 결정(안 B)에 따라 명시적 재연결 의도가 없는 정상 연결에서도 최신 `blocked/context_mismatch` 이벤트를 복구한다. `CommunityGate._activateContext`가 서버 status의 계정 fingerprint와 현재 로그인 계정을 대조하고, `official_account.dataset_key`가 활성 context와 같으며, status가 저장된 연결 ID를 `active`·`bound_to_current_session=true`로 확인한 경우에만 `recoverVerifiedOutbox`를 호출한다. 이 경로 앞에서 기존 게이트의 동의·정책·공식 계정·개인 DB 소유자 검사가 통과해야 한다. 연결 등록이나 rebind 응답만으로 자동 복구를 허용하지 않으며 다음 정상 status 확인을 기다린다. 전체 게이트 확인을 마친 뒤 복구 건수가 있으면 기존 업로더에 `recovery`를 알린다.

`unconfigured`는 수집 당시 서버 URL이 비어 있던 namespace다. 이 값 자체는 현재 서버의 증거가 아니다. 위 정상 status 확인과 함께 현재 local dataset·account fingerprint·consent grant·server dataset이 모두 비어 있지 않고 같아야 현재 운영 namespace로 새 이벤트를 발급한다. 다른 명시적 namespace는 포함하지 않는다. 복구 트랜잭션 안에서 전달한 context 전체와 local dataset을 다시 대조하고, 삭제 대기 표시와 sticky-v3 활성 기록을 재확인한다. 최신 신고가 eligible·개인 저장 성공·미ACK이고 허용 차단 사유인 경우만 발급한다. 같은 범위의 같은 신고에 `deleted_by_user` 이력이 있어도 제외한다. 다른 계정·동의·자료, 이미 ACK, in-flight와 다른 보류 사유는 그대로 둔다.

자동 복구와 명시적 재연결은 `_recoverOutbox`의 이벤트 복사·최신 포인터 변경·옛 outbox 교체를 공유한다. 원래 journal·내용·해시·수집 시각은 보존하고 새 event ID/revision·현재 namespace/connection/epoch만 발급한다. 처리 도중 범위가 바뀌거나 쓰기가 실패하면 전체 롤백한다. 재시작 후 최신 포인터가 이미 새 pending 또는 ACK 이벤트를 가리키면 다시 발급하지 않는다. 일반 업로더의 `_enqueueUnacked`도 같은 범위의 더 최신 `reshare`가 대체한 옛 journal을 다시 넣지 않는다. 이후 새 수집으로 최신 포인터가 또 바뀌어도 보존한 재발급 journal을 근거로 제외한다. 이 보호가 없으면 현재 connection·namespace가 옛 이벤트와 같은 경우 원본 증거가 다시 전송될 수 있다. 재발급 건수만큼 HTTP 요청을 한 번에 보내지 않으며 요청당 20개·실행 예산·간격·백오프는 기존 업로더 규칙을 유지한다. `stored`, `duplicate`, `stale_ignored`의 정상 ACK는 기존 응답 처리로 journal에 기록하고 outbox에서 제거한다.

안내줄 `pendingUploads()`와 공유 패널은 `latestUploadFrom`으로 같은 최신 신고 범위를 사용한다. 안내줄은 미ACK이며 outbox에 남은 최신 신고만 센다. 과거 미ACK journal·다른 namespace·다른 계정/동의/자료·개인 저장 실패·부적격은 세지 않는다. 일시 오류로 context가 inactive여도 마지막 동일 계정의 범위는 표시용으로만 읽으며, 업로드 권한으로 쓰지 않는다. 0건일 때는 ‘연결되면 공유 상태를 다시 확인해요.’로 표시해 상태 확인 실패를 공유 완료 판정으로 표현하지 않는다.

#### 코드 대조 정정 (2.7.6 지도 공유 상세)

위 집계 설명은 legacy 전송에 해당한다. v3는 업로더의 로컬 활성 판정을 공유하고, 첫 실행 결과가 기록되기 전부터 현재 공유 범위의 신고 의무와 검증된 영수증으로 대기 건수를 계산한다. 마지막 저장 확인은 같은 계정·로컬 자료·서버 자료·동의·연결의 검증된 저장 ACK가 기록된 시각이다. 실행이 진행 중이거나 이후 단계에서 실패해도 앞서 저장된 확인은 읽을 수 있다.

원문 보충은 대기 항목의 정확한 journal 이벤트가 v3의 최신 관측과 일치하고 영수증 및 관측 이력 검증을 통과하면 저장 완료로 집계한다. 독립적인 보류 건수와 동기화·점검·공식 로그인 대기는 상세에 표시한다. manifest 준비 실패는 원문 보충 표식을 직접 갱신하지 않는다.

### 코드 대조 정정

위 D136 절의 ‘851행의 건별 유래 미확정’은 당시 개인 DB만 본 조사 결과다. 이후 별도 공유 DB 사본 조사로 최신 미저장 이벤트 851개 전부 `unconfigured`·옛 connection·`blocked/context_mismatch`이고 이전 서버 저장본이 있음을 확인했다. 이번 구현 시험은 그 모양을 합성 DB로 재현한 것이며 사용자 원본 DB·실기기·운영 서버에는 쓰지 않았다. `test/community/verified_outbox_recovery_test.dart`는 합성 851건을 정상 status → 재발급 → 실제 업로더의 가짜 stored/duplicate/stale_ignored ACK → 안내줄 0으로 검증하고 보호 조건·반복 실행·롤백을 검사한다.


## 정상 확인 증거와 백그라운드 동작 (D137, 2026-11-08)

`gate/access_evidence.dart`의 `community_processing_identity_v1`은 실제 정상 status와 현재 계정·개인 DB 주인·공식 계정 dataset을 확인한 증거다. `last_success_at`은 그 성공 시각만 저장한다. `verified_at`은 최근 시도 결과의 표시/기존 짧은 캐시용이며, 실패 시각을 7일·24시간 허가의 기준으로 사용하지 않는다. 기존 `last_g1`의 실제 성공 시각은 사용할 수 있으나 `seeded:true`나 날짜 없는 이력을 지금 시각으로 바꾸지 않는다. 구버전 이관은 정상 status 전환에 실제 기록된 원래 시각과 계정·자료 증거가 있을 때만 한다. DB가 그 뒤에 회전했다면 새 정상 확인이 필요하다.

7일 열람·가져오기와 24시간 백그라운드 업로드는 별도 판정이다. 두 경계는 정확히 만료 시각까지 포함하고, 미래·손상된 시각은 거절한다. 포그라운드 새 공유 작업의 60초 신선도와 기본 캐시의 600초는 유지한다. 성공 기록은 현재 인증 principal/login instance, 카카오 회원의 개인 DB 소유자, 공식 dataset, 로컬 dataset, DB incarnation, 설정 변경 번호와 서버 namespace에 묶인다. 개인 DB owner는 안전신문고 ID가 아니라 카카오 회원 ID와 대조한다.

명시적 철회·정지·재인증·다른 계정·소유자 불일치·필수 업데이트·writer 교체·revoke pending은 유예보다 우선한다. SQLite의 거절 번호와 별도 native 변경 번호를 요청 시작 때 고정하고 성공 저장 때 다시 검사한다. 다른 isolate에서 먼저 받은 거절, logout/restore/work generation 변경 뒤의 늦은 성공은 기존 증거를 갱신하지 못한다. 거절 저장이 실패해도 별도 캐시·변경 번호를 무효로 해 이전 증거로 재허용하지 않는다. 거절은 native stamp와 앱 화면에도 전달한다. `SyncOperationAdmission`은 새 입장과 외부 await 뒤/개인 저장 직전에 같은 거절 번호를 검사하며, 실패한 큐를 성공 ACK하지 않는다.

포그라운드에서 계정·동의·자료를 방금 정상 확인했고 공유 연결만 다른 기기로 바뀐 경우에는 기존의 내 신고 열람 동작을 유지한다. 이 결과를 7일 유예나 24시간 업로드 허가로 쓰지 않는다. 그 뒤 통신이 실패하면 저장된 writer 차단이 열람 유예보다 우선한다. 연결 정지는 즉시 차단하고 재시작 뒤에도 새 정상 확인 전까지 유지한다. 공유 context는 끄며 headless의 `blocked`/`needsForeground`도 그대로 중단한다. 첫 writer 안내는 처리 주체가 저장된 뒤 게시해 같은 실행의 무명/계정별 중복을 막는다.

### 알림 큐와 가져오기

`ClientGateGuard`의 처리 주체는 현재 게이트 캐시의 ok/owner 제거와 분리된 안정적인 identity에서 읽는다. 현재 확인이 일시 실패해도 큐 범위가 변하지 않는다. 다른 계정·DB/로컬 dataset·설정 범위가 되면 다른 큐 범위를 사용한다. 로그인·연결·동의가 바뀌면 실행 stamp가 바뀌어 진행 중 작업은 중단된다. 새 실제 정상 확인이 같은 회원·자료 연속성을 증명한 재로그인만 기존 개인 처리 의무의 큐 범위를 유지할 수 있다. 구버전 큐에는 DB/login 번호가 없으므로 실제 같은 회원·dataset·로그인 확인 이력이 있고 DB 회전 이력이 없을 때만 기존 owner 범위를 채택한다. 증거가 없는 이전 범위는 합치거나 ACK하지 않고 보존한다. 같은 계정의 구버전 범위에 남은 미확인 항목은 별도 판정해 ‘현재 큐가 비었다’는 성공으로 보고하지 않는다. 처음 범위를 모르는 워커도 pending 존재를 발견해 인증·자료 검사를 시작할 수 있지만, 그 검사 전에는 항목을 읽거나 ACK하지 않는다.

`notification_access.dart`는 먼저 실제 headless 확인 기회를 준다. 정상 확인은 새 증거를 기록한다. `transient`만 유효한 7일 증거로 수집을 계속할 수 있으며 `blocked`/`needsForeground`는 우회하지 않는다. 만료/이력 없음은 실제 확인 시도 실패 뒤 조치를 안내한다. 유효한 서버 대기나 다른 probe의 lease 때문에 HTTP가 없었던 경우에는 새 만료 푸시를 만들지 않는다. 현재 범위를 검증할 수 없는 상태도 ‘유예 만료’로 뭉개지 않는다.

공유용 manifest가 없어도 유효한 7일 범위의 개인 저장은 가능해야 한다. 이 경우 기존 `offline_capture`에 같은 원래 context를 보존하고 context를 공유 비활성 상태로 바꿔 journal-only 경로를 쓴다. `UploadScope`와 저장/재시도 보존 조건은 유지한다. 가져오기 뒤 공유를 깨우되, 실제 업로드는 별도 워커가 자기 조건으로 다시 판정한다. 개인 저장에 실패하면 큐와 원문 의무를 보존한다. 수집 도중 계정/자료/동의 context나 거절 번호가 달라져도 개인 쓰기와 ACK 전에 중단한다.

### 공유의 24시간 허용 범위와 한계

`CacheGateCheck(background:true)`와 일반 업로드 task만 실제 정상 확인의 24시간 증거를 사용할 수 있다. 현재 인증·DB·connection/dataset/grant, 무효화·revoke/reset·writer·업데이트·pause를 다시 확인한다. status 일시 실패 뒤 protocol 1/2가 보내려면 완전한 현재 소유권 view가 있어야 하며, 소유권의 기존 **1시간 viewValidity**, 가장 높은 권한 revision, 최종 egress publication fence와 서버의 revision 검사도 그대로 통과해야 한다. 증거가 없거나 만료/보류된 소유권 경로는 계속 보류한다. 따라서 12시간 전 정상 확인 기록만으로 모든 전송 경로가 성공한다고 보장하지 않는다.

v3의 짧은 status 캐시와 upload session 검사를 늘리지 않는다. 24시간 허용으로 캠페인, challenge, 새 동의 catch-up/backfill, 재연결 또는 851 `unconfigured` 재발급을 시작하지 않는다. 851 재발급은 방금 받은 status가 현재 active connection/session/account/dataset을 확인한 기존 조건을 유지한다.

### 연결 대기와 사용자 안내

`CloudAvailability`의 영속 대기는 실제 429/503만 기록한다. Retry-After의 초/HTTP-date와 JSON 힌트를 따르며, 힌트가 없으면 300초 기준 ±20%에서 최대 1800초 기준까지 제한된 fallback을 사용한다. HTTP-date는 응답 Date를 기준으로 계산한다. 네트워크·timeout·408·500 등은 영속 점증에 넣지 않는다. 상위 게이트도 그 대기를 다시 만들지 않는다. foreground 시작/복귀/수동 ‘다시 확인’은 실행별 지연을 건너뛰고 status를 시도하지만 유효한 서버 대기와 공통 probe lease는 지킨다. 원인을 구분하지 않던 옛 transport 대기는 새 정책의 서버 지시로 간주하지 않는다. 오래된 probe 성공이 더 긴 새 서버 대기를 지우지 않는 보호를 유지한다.

답변 알림의 접수·성공·일시 실패 공통 푸시를 제거했다. 이미 게시된 `notification-work/7302`는 Application/리스너 연결/워커의 안전한 시작 지점에서 취소한다. 저장 또는 작업 예약 자체가 실패해 Dart를 실행할 수 없을 때의 제한된 native 안내는 남긴다. 조치 푸시는 `UserActionNotifier`와 공통 `NativeUserAction` 게시 지점으로 모으며, 같은 범위/사유/KST 날짜에 대한 영속 claim을 원자적으로 먼저 저장한다. 서로 다른 엔진이 동시에 판단하거나 재시작해도 중복 게시하지 않는다. 권한이 없으면 claim을 소비하지 않고 앱 안 안내를 남긴다. 성공 재확인 후 해당 안내를 지우고, 다른 평가자가 활성 조치 목록을 재구성해도 독립된 게이트 사유를 잃지 않는다. 다른 계정의 목록/하루 제한도 상속하지 않는다.

7일 안의 일시 실패에는 24시간/3회 실패 경고를 채택하지 않는다. ‘앱을 열면 바로 가져온다’는 약속도 하지 않는다. 7일 만료 뒤 다음 실행에서 실제 확인이 실패했을 때만 확인 조치를 안내한다. 실행되지 않은 시각에 자동으로 푸시가 생성된다고 보장하지 않는다. 만료 화면에는 인터넷 연결 뒤 ‘다시 확인’이라는 구체적인 행동을 제공한다.

`SR_U2`의 제한된 진단은 실행/종료 사유, status 요청의 실제 raw submit 여부·HTTP 코드, 실제 정상 확인 나이, 서버 대기 연속 횟수·재시도 초, 현재 큐의 전후 건수만 남긴다. token, 회원·신고 번호, 원문, URL, 큐 범위 해시는 기록하지 않는다. `source`는 기존 process/isolate 진단 상관값이며 큐 범위가 아니다. Android의 실제 워커 실행 시각/Doze 효과는 별도 기기 시험으로 확인해야 한다. iOS의 Android 알림 리스너/WorkManager 및 기기 증명 어댑터 부재는 이 변경으로 해결하지 않는다. Dart의 같은 7일 판정과 앱 안 안내 외에 iOS 백그라운드/푸시 성공을 주장하지 않는다.

일일 공식 로그인 점검의 실제 수동 로그인 사유도 별도 native 푸시를 만들지 않고 같은 UserActionNotifier 게시 경로로 보낸다. 기존 점검 요청의 72시간 간격은 영속 요청 시각으로 유지하며, 실제 공식 로그인 성공은 해당 조치를 해제한다. 커뮤니티 재확인 성공으로 공식 로그인 사유를 잘못 지우지 않는다.

### 다른 휴대폰과 공유 연결이 겹칠 때

일반 연결 등록이 `409 writer_conflict`로 거절되면 앱은 서버 프로젝트·공유 계정·안전신문고 자료·현재 공유 동의의 범위 지문을 보안 저장소에 남긴다. 같은 범위의 일반 등록은 앱을 다시 열어도 멈춘다. 전환 창을 취소하거나 닫을 때도 화면에서 확인한 범위가 유효하면 이 판정을 적용한다. 동의 철회나 공유 초기화 때 거절 기록을 지우며, 새 동의의 첫 연결은 서버에서 다시 확인한다. 이 휴대폰의 활성 연결이 확인되거나 사용자가 직접 상태를 다시 확인하거나 기기를 전환할 때도 새로 판정한다. 상태 조회가 돌려주는 연결은 이 휴대폰이 보낸 ID의 연결이다. 빈 응답이나 이 휴대폰의 연결 폐기만으로 다른 휴대폰의 공유 종료를 확인할 수 없다.

로그인과 개인 신고 열람은 각자의 판정을 사용한다. 앱의 공유 작업은 활성 연결까지 확인한 뒤 시작한다. WorkManager는 서버 상태를 확인하며 연결 등록은 포그라운드 게이트에서 맡는다.
