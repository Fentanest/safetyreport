# 남는 공통 제어 장치 (캠페인·재조회 검사 제거 뒤)

- 기준: `feat/optlink-control-cleanup` (Dart `hotfix/2.7.x-ledger-dart`의 `8bbb107c` + 제품 56개·시험 79개 삭제).
  Kotlin `hotfix/2.7.x-ledger-kotlin` `54f9d5df`, Dart 담당 작업은 읽기만 했다.
- 캠페인·재조회 검사의 실행 코드·예약만 걷어내고, 공유 로그인·계정 변경 보호·공유 쓰기가 쓰는 부분은 남긴다.
  끝난 기록은 실행 중에 회수한다 (ACK·terminal GC). 아직 구현되지 않은 것은 "구현 전"으로 표시한다.

## 1. 공유 로그인 준비

- `lib/community/auth/auth_product_lifecycle.dart:55`의 `productBootstrap`이 공유 인증용으로
  canonical community DB를 열고 검증한다. 같은 파일 `:85`의 `business.withUnit` 2구간이 공유 인증 설치다.
  (직접 카카오 owner·개인 앱 시작은 이 경로를 부르지 않는다.)
- `lib/services/community_auth_service.dart`가 지도 공유 로그인·토큰 retirement(:313 `_retireExpected`)·
  startup recovery를 맡는다. PKCE 토큰 교환(`:745` `grant_type pkce`)은 유지된다.
- 앱·백그라운드 진입(`lib/main.dart`, `lib/staging_main.dart`, `lib/services/background_login_check.dart`,
  `lib/services/notification_background.dart`)의 `registerM1fAuthProduct`·`registerAuthProductConsumers` 호출은
  유지 파일(`slice/auth_product_adapters.dart` 등 부분 추출 4개)을 향한다. 제품 activation/protocol/directive
  등록은 Dart 담당이 덜어낸다 (구현 전).
- `lib/community/auth/auth_transition.dart:401-449`의 공유 쪽 officialScope 보호는 기존
  personalDestructive stop/drain/protected 흐름을 그대로 쓴다. 개인 owner 비교·공식 설정은 OWNER 갈래의
  기존 AccountChangeGuard가 맡는다.

## 2. 계정 변경 보호

- `lib/community/auth/auth_transition.dart`가 acquireStop → drain → begin/enterProtected →
  closeProtected → releaseStop 순서로 공유 보호 구간을 닫는다. 호출자는 `official_account_change.dart`의
  공유 쪽과, 실제 공유 세션이 남아 있을 때의 보호 reset 입구(`secure_storage_migration.dart`의 공유 의무 경로)다.
  개인 로컬 owner·공식 credential 복구를 이 공유 설치에 묶지 않는다 (구현 전 — OWNER·FLOW와 접점 patch로 맞춘다).

## 3. 공유 쓰기

- `lib/community/auth/auth_commit_fence.dart:515` `withAuthWrite` + `:427` `captureTicket`이
  인증된 쓰기마다 beginWrite/enterWrite/actualTxnEnd를 실제 SQL Future 완료 뒤에 닫는다 (permit 1, receipt 3).
- 공개 API 모양은 유지한다: `businessUnits.withUnit` → `AuthCommitFence.withAuthWrite` → 원
  Transaction+AuthWriteContext. `lib/community/v3/product_authority.dart`(CONTROL Dart 소유)의
  `LegacyProductAuthority` 정상 이행이 이 API를 쓴다. 개인 SQLite에 가짜 206 ticket·별도 공유 writer를 붙이지 않는다.
- `lib/community/auth/product_auth_fence.dart`의 일반 ProductAuthFence·기존 auth API 배선만 남기고,
  campaign activation/status/directive 등록은 새로 하지 않는다.

## 4. 종료

- 정상 auth 종료는 원 owner의 예약/입장·실제 실행 start/suppress·cleanup 의무를 반영한 뒤
  기존 `finishDriverWithoutPlan`(원 driver 종료 사유)·Coalesced·revoke·release로 닫는다.
  평가 event·unit outcome·retry/backoff는 만들지 않는다 (기능 제거).
- Worker 종료는 `lib/services/background_login_check.dart`의 `sendWorkerFinish`와
  `lib/services/worker_finish.dart`의 `finishWorkerAfterDbClose`가 맡는다. 후자의 반환을 종료 증거로 쓰지 않는다.
- Native 쪽 closeAdmission·queue drain·terminal GC를 같은 직렬 경계에서 확인하는 것은 Kotlin·Dart 담당 작업이다 (구현 전).

## 5. 연동하지 않은 폰에서 시작되지 않는 이유

- 유일한 판정은 FLOW의 `SharingStatusService`다. `lib/community/community_wiring.dart:77-90`이 총괄이 정한
  두 함수(`mayQueryServer`, `isSharingActive`)를 조립한다 — 실제 조립은 FLOW가 한다 (구현 전).
- 지도 버튼 뒤의 auth·정책 준비는 `mayQueryServer=true`에서 가능하지만, 실제 JSON·공유 업무·공유 worker 예약은
  실제 `isSharingActive` 확인 뒤에만 한다. auth 준비까지 `isSharingActive`를 선행하면 순환 대기가 재발하므로
  두 판정을 구별한다.
- 옛 task는 native get·attach·Auth 등록·로그·WorkLog·DB open 전에 tombstone으로 분류한다
  (`lib/services/retired_community_work.dart`의 옛 task 이름 목록이 그 기준이다).
  일반 upload·개인 daily login·알림 recovery는 blanket 취소하지 않는다.
- 아래는 아직 구현 전이라 이 문서의 "시작되지 않는다"는 완성이 아니다:
  lazy native attach (메모리 배선만 하고 SQLite root 발급·Bootstrap은 공유 판정 뒤),
  early classification 순서 고정 (`backgroundTaskDispatcher`의 등록/dispatch가 분류보다 먼저),
  개인 secure reset 분리. Dart 담당이 한다.

## 6. 무엇이 없어졌는지

- 제품 scheduler·delivery/claim·평가·WM repair·unit outcome/retry·evaluation_event·campaign recovery·
  `requestEvaluation` 등 제품 계획/평가 8메서드. `finishDriverWithoutPlan`의 outcome 문자열은 원 driver
  종료 사유일 뿐 campaign retry/backoff를 만들지 않는다.
- 옛 campaign·challenge ticket은 valid/claimed/obsolete를 가리지 않고 업무 0·행 0·예약 0·retry 0.
  정상 업로드·개인 알림 예약은 보존한다.
- U-C.local·U-M2 같은 native unit 문자열은 일반 인증 업무(`withUnit`, `registerAuthProductConsumers`)에도
  쓰이므로, 제품 descriptor 제거와 이 공통 label 삭제를 혼동하지 않는다.
