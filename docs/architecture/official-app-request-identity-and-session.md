# 공식 안전신문고 앱의 요청 식별정보·쿠키·인증 토큰

## 1. 범위와 결론

코드 대조 기준일은 2026-10-25다. 분석 대상은 로컬 `kr.go.safepeople-328/`의 Android 디컴파일 소스·웹 자산과 현재 모바일 작업 트리다.
[AndroidManifest.xml](../../kr.go.safepeople-328/resources/AndroidManifest.xml)의 선언은
패키지 `kr.go.safepeople`, 버전 `3.2.8`, versionCode `165`다.
우리 앱의 앱용 API 구현에는 미커밋·미추적 코드가 포함되어 있으므로 이 문서는 출시 APK의 동작을 보증하지 않는다.

핵심 결론은 다음과 같다.

- 공식 앱의 일반 운영 API 요청은 코드상 `User-Agent: TECH_REAL`을 사용한다.
- JSON 본문의 `head`에 앱 이름·버전·앱 ID·OS·기기 정보를 넣는다. 이 `head`는 HTTP 헤더와 별개다.
- 쿠키 저장소를 재사용하고 WebView와 동기화한다. 기본 세션 이름 `JSESSIONID`에 대한 별도 저장·명시적 전송 경로도 있다.
- 회원 조회에서는 로그인 응답의 `accessToken`을 JSON `body`에 넣는다. 쿠키와 토큰은 함께 존재할 수 있다.
- 우리 앱의 앱용 API는 별도 UA `MySafetyReport/official-read`를 사용하며, 저장·재전송하는 쿠키 이름은 `JSESSIONID`, `WMONID` 두 개로 제한한다.
- 앱 이름·UA·버전 표식은 클라이언트 식별 단서다. 이 값만으로 공식 앱 실행의 진위를 증명하거나 회원 권한을 부여한다고 볼 수 없다.
- 일반 JSON API와 별도로, 네이티브 신고 업로드(Retrofit/OkHttp)에는 Play Integrity 토큰을 `x-integrity-*` 헤더로 보내는
  `api/usr/preflight` 단계와 별도 access/refresh 토큰 저장소가 구현되어 있다. 다만 로컬 웹 자산의 두 업로드 호출은
  `isPlayIntegrityCheckEnabled: false`로 이 단계를 끈다(11절).
- 자동 로그인(`api/sys/commCd`), OTP 로그인, 푸시 등록, SSO 링크는 저장된 회원 ID·암호화 저장 비밀번호·푸시 CUID 등 추가 식별값을 쓴다(11절).

이 문서의 근거는 **정적 코드 분석**이다. 실제 패킷 캡처, 공식 서버 구현 확인, 쿠키 유무에 따른 로그인 비교 실험은 하지 않았다.
소스에 보이는 동작, 코드 흐름으로 도출한 예상값, 서버 검증이 필요한 사항을 구분한다.
실제 계정·비밀번호·쿠키 값·JWT·기기 식별값은 포함하지 않는다.
앱용 읽기 API의 데이터 계약은 [official-app-read-api.md](official-app-read-api.md)를 함께 참고한다.

## 2. 어떤 종류의 정보인가

| 종류 | 대표 필드 | 식별 대상·역할 | 해석의 한계 |
|---|---|---|---|
| 앱·클라이언트 정보 | UA, `app_name`, `app_version`, `appid` | 어떤 클라이언트인지 설명 | 클라이언트가 보낸 선언값이며 그 자체로 진위 증명은 아님 |
| 실행 환경 | `system_name`, `system_version`, `device_md` | OS·기기 모델 | 같은 환경을 사용하는 여러 사용자에게 공통 |
| 기기 식별 후보 | `device_id` | 단말 구분을 시도하는 값 | 권한·분기에 따라 `UNKNOWN`이므로 항상 고유하지 않음 |
| 프로토콜 버전 표식 | `jwtClientVersion`, `capabilityClientVersion` | 인증 처리 버전 구분 | 인증 토큰 자체가 아니며 모든 요청에 붙지도 않음 |
| 서버 쿠키 | `Cookie`, 응답 `Set-Cookie` | 서버가 발급한 상태의 유지 | 쿠키별 실제 서버 용도·필수 여부는 별도 확인 필요 |
| 회원 인증 토큰 | `body.accessToken` | 로그인으로 발급된 회원 자격 | UA·앱 이름과 구분해야 함 |
| 목적 제한 인증 토큰 | `body.capabilityToken` | 비회원 조회 등 특정 목적의 자격 | 회원 access token과 별도 저장·첨부 계약 |
| 업무 입력 | `cId`, `cNo`, `sttemntNo` 등 | 로그인 대상·조회할 신고 지정 | 입력값만으로 조회 권한이 증명되는 것은 아님 |
| 앱 무결성 증명 | `x-integrity-platform`, `x-integrity-token` | 네이티브 업로드 사전 검증(preflight) | 웹 자산 설정상 기본 비활성. 11.1 참고 |
| 업로드 전용 토큰 | `secure_token_prefs`의 `access_token`, `refresh_token` | preflight 응답 저장·다음 preflight 재전송 | 일반 JSON API의 `body.accessToken`과 다른 저장소 |
| 푸시 사용자 식별 | CUID(`cId` 또는 `GUEST_ID`) | 푸시 서버의 수신자 구분 | 회원 인증 토큰이 아님. 11.4 참고 |

여기서 “유니크”는 앱 종류, 설치 기기, 로그인 세션, 개별 요청 중 무엇을 구분하는지에 따라 달라진다.
예를 들어 `TECH_REAL`은 여러 사용자가 공유하는 값이고, `screen_id`도 전 세계적으로 유일한 요청 ID로 확인된 값이 아니다.

## 3. User-Agent: 요청 경로별 차이

### 3.1 일반 JSON API의 UA

일반 API 호출의 연결 순서는 다음과 같다.

1. `common_api.js`의 `mnethttp()`는 `params.server`가 없으면 `CONSTANT.SERVER_NAME`을 사용한다.
2. `constant.js`의 해당 값은 `TECH_REAL`이다.
3. `xb/b.java`의 `a0()`는 서버 이름 `aVar.f12099g`를 `initFoundationInfo()`의 두 번째 인자로 넘긴다.
4. 네트워크 `http/b.java`는 이를 `_agent`에 저장한다.
5. `http/a.java` 생성자는 `HttpProtocolParams.setUserAgent(..., str)`로 설정한다.

따라서 **기본 운영 서버를 사용하는 이 경로의 예상 UA는 `TECH_REAL`**이다.
`safepeople`이나 Android 패키지명이 UA에 직접 들어간다고 확인한 것은 아니다.
`params.server`를 따로 지정하거나 다른 전송기를 사용하는 요청에는 이 결론을 그대로 적용하지 않는다.
UA 인자가 null일 때 전송기 기본값은 `Morpheus Platform`이다.

근거: [constant.js](../../kr.go.safepeople-328/resources/assets/res/www/js/common/constant.js),
[common_api.js](../../kr.go.safepeople-328/resources/assets/res/www/js/common/common_api.js) `mnethttp`,
[xb/b.java](../../kr.go.safepeople-328/sources/xb/b.java) `a0`,
[http/b.java](../../kr.go.safepeople-328/sources/m/client/android/library/core/networks/http/b.java) `initFoundationInfo`,
[http/a.java](../../kr.go.safepeople-328/sources/m/client/android/library/core/networks/http/a.java) 생성자.

### 3.2 WebView·별도 전송기

| 경로 | 코드에서 확인한 UA 설정 | 적용 범위 |
|---|---|---|
| 일반 운영 JSON API | 서버 이름을 사용하므로 기본 `TECH_REAL` | 위 네이티브 HTTP 경로 |
| WebView | 기존 WebView UA에 `Morpheus/NT` 추가 | WebView에서 발생하는 요청; 전체 문자열은 기기·WebView에 의존 |
| NetExt addon | 기본 `M Addon NetExt Agent`, 제공된 `User-Agent`로 변경 가능 | 해당 addon 호출 경로만 |
| 영상 플레이어 | `Util.getUserAgent(this, "safetyreport")` 사용 | 영상 HTTP 데이터 소스; 일반 조회 API와 다름 |
| 네이티브 신고 업로드·preflight | 앱 코드에 UA 지정 없음 → OkHttp 기본 `okhttp/4.12.0` | Retrofit/OkHttp 경로. 11.1 참고 |

근거: [MainActivity.java](../../kr.go.safepeople-328/sources/m/client/android/library/core/view/MainActivity.java) `setUserAgentString`,
[xb/b.java](../../kr.go.safepeople-328/sources/xb/b.java) `f24961m`,
[NetExt b.java](../../kr.go.safepeople-328/sources/m/client/library/addon/netext/b.java),
[ActivityForVideoPlayerV2.java](../../kr.go.safepeople-328/sources/kr/go/safepeople/kotlin/activities/ActivityForVideoPlayerV2.java).

## 4. JSON `head`의 앱·기기 식별정보

[HttpDefaultNetworkManager.java](../../kr.go.safepeople-328/sources/kr/go/safepeople/implementation/HttpDefaultNetworkManager.java)의
`setRequestHeader()`가 만들고, `setRequestData()`가 `{ "head": ..., "body": ... }`로 감싼다.

| 필드 | 코드상 출처·값 | 주의점 |
|---|---|---|
| `app_version` | PackageManager의 `versionName` | 대상 Manifest는 `3.2.8` |
| `app_name` | Android `app_name` 문자열 리소스 | 기본 `안전신문고`, 영문 `Safety e-Report`; 리소스 선택에 의존 |
| `appid` | 프레임워크 설정의 `application_id` | 실제 값을 추출하지 않았으며 패키지명과 같다고 단정하지 않음 |
| `screen_id` | 호출부의 정수 `i10`을 문자열로 변환 | 응답 처리에서 화면·콜백 연결에 사용; 고유 단말 ID 아님 |
| `system_version` | `String.valueOf(Build.VERSION.SDK_INT)` | Android API 수준이며 `Android 15` 같은 표시 버전과 다름 |
| `system_name` | 프레임워크 초기값 `Android` | OS 종류 |
| `device_id` | `f24990z` | 아래 기기 식별 분기 참고 |
| `device_md` | `Build.MODEL` | 기기 모델 |
| `callback_request_data_flag` | `n` | 프로토콜 제어값 |
| `action` | `aVar.f12106n`의 `action` | 공통 JS 기본값 `defensiveCode` |
| `service_id` | `aVar.f12106n`의 `service_id` | 공통 JS 기본값 `smartOffice` |

앱 버전·기기 정보 초기화는 [xb/b.java](../../kr.go.safepeople-328/sources/xb/b.java),
앱 이름은 [기본 strings.xml](../../kr.go.safepeople-328/resources/res/values/strings.xml)과
[영문 strings.xml](../../kr.go.safepeople-328/resources/res/values-en/strings.xml)에 있다.

`device_id` 초기화에는 `TelephonyManager.getImei()` 호출 시도와 예외 시 `UNKNOWN` 대입이 있다.
별도 `KEY_IS_FOR_KIDS` 분기에서는 `z.k(context)`를 사용한다. 따라서 “항상 IMEI가 전송된다”거나
“설치마다 유일한 ID가 반드시 있다”고 해석하면 안 된다. 실제 단말의 반환값은 미확인이다.

공통 JS의 `params.userData`에는 `userBasicInfo`도 지정되지만, 확인한 네이티브 `setRequestHeader()`가
이 사용자 지정 객체에서 명시적으로 복사하는 값은 `action`, `service_id`다.
JS에 선언되어 있다는 이유만으로 `head.userBasicInfo`가 실제 전송된다고 표에 포함하지 않았다.

## 5. 기타 HTTP 헤더

`setRequestHttpHeader()`에는 다음 분기가 있다. 이는 위의 JSON `head`와 구별해야 한다.

| 조건 | 명시적으로 생성하는 필드 |
|---|---|
| `RESOURCEUPDATEURI` 조회값이 null | `user_data_type`, `user_com_code`, `user_data_enc`, `service_code` |
| 해당 조회값이 null이 아님 | `content_type`, `Accept: application/json`; `aVar.f12100h` 설정 |

첫 분기의 `user_data_type` 초기값은 `json`, `user_data_enc`는 호출 설정에 따라 `y`/`n`,
`service_code`는 해당 boolean 설정에 따라 `dummy`/빈 문자열이다. `user_com_code`에는 호출 코드 문자열이 들어간다.
둘째 분기는 코드상 키가 **`content_type`**이다. 이를 표준 `Content-Type`으로 임의 정정하지 않는다.
실제 최종 `Content-Type`은 entity·전송기 처리까지 포함하여 패킷에서 확인해야 한다.
모든 요청이 이 필드를 전부 보낸다는 뜻은 아니며, URI 설정 분기별 최종 헤더는 미캡처 상태다.

확인한 일반 JSON API 헤더 생성부에는 `X-Requested-With: kr.go.safepeople` 같은 패키지명 헤더를
명시적으로 넣는 코드가 없다. WebView의 자동 헤더를 포함해 앱 전체에 그런 헤더가 없다고 확정한 것은 아니다.

## 6. 공식 앱의 쿠키 저장·전송

### 6.1 일반 쿠키 저장소와 WebView

[http/b.java](../../kr.go.safepeople-328/sources/m/client/android/library/core/networks/http/b.java)의 관련 메서드는 다음과 같다.

| 메서드 | 확인한 동작 |
|---|---|
| `connect()` | 기존 HTTP 클라이언트의 CookieStore를 가져와 새 연결에도 전달 |
| `c(CookieStore)` | 전달받은 저장소가 있으면 재사용. 없으면 `CookieManager.getCookie(_defaultConnectionURL)` 값을 HTTP 쿠키 저장소에 반영 |
| `d()` | 응답 처리 중 HTTP 저장소 쿠키를 WebView CookieManager로 동기화. `A0`가 false면 생략 |
| 응답 콜백 | `d()`와 `jc.f.d0(headers)`를 호출하는 경로 존재 |

즉, JavaScript의 각 조회 함수가 직접 쿠키를 작성하지 않아도 네이티브 HTTP 계층에서 쿠키가 이어질 수 있다.
다만 쿠키가 없는 최초 요청까지 반드시 비어 있지 않은 `Cookie` 헤더를 보낸다는 의미는 아니다.

### 6.2 기본 `JSESSIONID`의 별도 저장 경로

일반 CookieStore 외에 아래 경로도 존재한다.

1. [jc/f.java](../../kr.go.safepeople-328/sources/jc/f.java)의 `F(context)`는 설정 `KEY_SESSIONID`를 읽고, 비어 있으면 `JSESSIONID`를 사용한다.
2. `d0(Header[])`는 `Set-Cookie` 이름을 포함하는 응답 헤더 중 그 세션 이름을 포함하는 값을 찾는다.
3. 찾은 **헤더 값 문자열**을 `k0(sessionName, value, true)`로 저장한다.
4. `k0()`는 키·값 변환 후 세션 전용 저장 경로 `xb.b.e0()`로 보낸다. `K(..., true)`는 대응 값을 읽어 복원한다.
5. `http/b.java`의 `requestAndReceiveData()`는 값이 있으면 `Cookie` 필드에 넣는다.
6. `http/a.java`의 POST 전송부도 같은 값을 읽어 `httpPost.setHeader(COOKIE, strK)`를 수행한다.

`ExtendWNInterface.exWNGetSession()`도 `jc.f.K("JSESSIONID", true)`를 반환한다.
이는 **공식 소스에서 `JSESSIONID`라는 이름을 의도적으로 다루는 근거**다.
단, 실제 서버가 현재 로그인 때 발급하는 쿠키 목록이나 특정 API에서 이 쿠키를 필수로 검사한다는 증거는 아니다.

특히 `d0()`는 해당 `Set-Cookie` 헤더 값을 통째로 저장하며, 위 전송부에서 `name=value`만 따로 추출하는 처리는 보이지 않는다.
일반 CookieStore와 명시적 `Cookie` 헤더가 공존하므로 최종 패킷에 쿠키·속성이 어떻게 결합되는지는 미확인이다.
디컴파일 코드만으로 속성까지 실제 송신되었다고 단정하거나, 이 동작을 표준 구현으로 그대로 복제하지 않는다.
해당 전용 저장소의 프로세스 종료 후 지속성·보안 수준은 이 분석에서 확정하지 않았다.

### 6.3 쿠키별 확인 수준

| 이름 | 공식 앱 소스 | 우리 앱 코드 | 서버 측 용도·필수 여부 |
|---|---|---|---|
| `JSESSIONID` | 기본 세션 이름, 응답 저장·요청 전송·브리지 getter 확인 | 저장·재전송 허용; 포털 로그인 완료 조건에도 사용 | 앱용 API의 필수 여부는 미확인 |
| `WMONID` | 이번 확인 범위에서 명시적 취급 근거를 확보하지 않음; 일반 저장소가 처리할 가능성과 구분 | 저장·재전송 허용 | 이름만으로 모니터링·인증 용도를 확정하지 않음 |
| 그 밖의 이름 | 일반 CookieStore 경로 존재 | 현재 `OfficialSession`의 신규 응답 병합·복원에서 제외 | 실제 발급 목록 미확인 |

## 7. 회원 access token과 capability

### 7.1 회원 로그인·조회 흐름

공식 [M_MEM_02_S0001.js](../../kr.go.safepeople-328/resources/assets/res/www/js/ui/M_MEM_02_S0001.js)는
`api/usr/login`에 `cId`, `cPass`를 넣고 공통 호출부를 통과한다.
공통부는 화면·언어 조건에 따라 `langType`을 붙인다.

`common_api.js`의 `JwtManager` 동작은 다음과 같다.

1. 발급 대상 응답에서 `response.accessToken`을 추출하고 응답 객체에서 즉시 삭제한다.
2. 로그인 응답의 `resCd == 0`이고 사용 가능한 토큰이면 `M.data.global('accessToken', token)`에 저장한다.
3. JWT payload의 `exp`를 읽고 30초 여유를 둔 만료 검사를 한다. 이는 클라이언트의 만료 사전 검사이며 서명 검증과 다르다.
4. `injectObservationToken()`은 입력의 기존 `accessToken`, `jwtClientVersion`을 제거한다.
5. 대상 API 목록에 포함되면 `jwtClientVersion: jwt-attach-d8a-v3`를 붙인다.
6. 로그인 상태이고 사용 가능한 토큰이 있을 때만 `body.accessToken`을 다시 붙인다.

대상에는 `mySingoList`, `mySingoDetail`, `selectVhclSafeReport`, `selectMySafeReportSplmnt`,
`getExtensionHistory` 등이 있다. 모든 URL에 무조건 회원 토큰을 보내는 구현은 아니다.
토큰 저장은 프레임워크 global API를 사용한다. 영구 비밀번호 저장과 동일하게 취급하지 않는다.
발급 대상으로 `loginotp`, 자동 로그인용 `commCd`도 소스에 있지만 이 분석에서 호출하지 않았다.

회원 조회의 확인된 토큰 위치는 **JSON `body.accessToken`**이다.
이 경로를 포털의 `Authorization: BEARER ...`와 혼동하면 안 된다.

### 7.2 목적 제한 capability

`CapabilityManager`는 회원 토큰과 별개다.

- 버전 표식: `capabilityClientVersion: nis-auth-capability-t2-v1`.
- 토큰 필드: `capabilityToken`.
- 소스의 목적: `password_reset`, `member_phone_change`, `guest_reports`.
- 상태 저장: `M.data.global`의 별도 키 `nisCapabilityState` 등.
- `injectForRequest()`는 발급·소비 대상 API에만 버전 표식을 넣는다.
- 토큰은 소비 대상, 요청 목적, 만료 등 사용 가능 조건, 전화번호 metadata가 맞을 때만 붙인다.

버전 표식이 있다는 사실은 capability 토큰이 있다는 뜻이 아니다.
비회원 조회 자격을 회원 로그인 실패의 대체 인증으로 해석하지 않는다.
서버가 서명·소유권·목적을 실제로 검사하는 세부 구현은 이 클라이언트 분석 범위 밖이다.

## 8. 우리 앱의 앱용 API 세션

> **2026-10-25 구현 변경(사용자 결정, 미출시):** 아래 8.1~8.3절의 "현재 구현"은 변경 전 기록이다. 지금은 공식 앱과 같은 식별정보를 보낸다
> (`lib/services/safepeople_client_identity.dart`):
> - `User-Agent: TECH_REAL`, `content_type: application/json; charset=utf-8`, `Accept: application/json`, `Accept-Encoding: gzip`,
>   `Content-Type: text/plain; charset=utf-8`(공식 앱의 문자열 엔티티와 같게), Referer 없음, 쿠키가 없으면 Cookie 헤더 없음.
> - JSON `head`: 4절 표의 키 전부. `app_version 3.2.8`, `app_name 안전신문고`, `appid kr.go.safepeople`(라이선스 `mcore.mobile.lic`),
>   `screen_id`=프로세스 패킷 순번(0부터), `system_version`=SDK, `system_name Android`, `device_id UNKNOWN`(항상), `device_md`=Build.MODEL,
>   `action defensiveCode`, `service_id smartOffice`.
> - body: `langType K`. `jwtClientVersion`·`accessToken`은 `JwtManager.OBSERVATION_TRCODES` 경로에만, `capabilityClientVersion`은
>   `CapabilityManager.CONSUMER_TRCODES` 경로에만. **로그인에는 버전 표식을 붙이지 않는다.** 기관 검색 `insttSub3`에는 토큰·표식이 없다.
> - 쿠키: 앱용 세션은 앱용 주소가 준 쿠키를 이름 제한 없이 모두 저장·전송한다(`OfficialSession.allCookies`). 포털 세션은 그대로 두 이름.
>   앱용 주소의 첨부·사진(사진 촬영 시각 포함)은 앱용 쿠키, 포털 주소는 포털 쿠키, 다음·카카오 지도에는 쿠키 없음.
> - 토큰 재사용은 공식 `JwtManager.isUsable`처럼 만료 30초 전까지. 요청 간격 0.5초(2026-10-25 사용자 결정).
> - 실측(2026-10-25, 본인 계정, 읽기만): 이 형식으로 로그인·목록·상세·차량·`insttSub3`·첨부 GET 모두 HTTP 200·`result_code 200`·`resCd 0`.
>   로그인 응답이 준 쿠키는 `WMONID` 하나였다.

근거: [safepeople_api_service.dart](../../lib/services/safepeople_api_service.dart),
[standalone_auth_service.dart](../../lib/services/standalone_auth_service.dart),
[official_session.dart](../../lib/services/official_session.dart).

### 8.1 전송하는 값

| 위치 | 현재 구현 |
|---|---|
| 서버 | `https://m.safetyreport.go.kr` |
| `User-Agent` | `MySafetyReport/official-read` |
| `Accept` | `application/json` |
| `Content-Type` | `application/json; charset=UTF-8` |
| `Referer` | JSON POST에서는 `https://m.safetyreport.go.kr/` |
| `Cookie` | `session.cookieHeader`; 세션 없는 로그인에서는 빈 문자열 |
| JSON `head` | `callback_request_data_flag: n`만 명시 |
| 로그인 `body` | `cId`, `cPass`, `langType: K`, capability 버전 표식 |
| 조회 `body` | 업무 입력 + `langType: K`, `accessToken`, JWT·capability 버전 표식 |

현재 앱용 `_post()`의 허용 경로는 로그인, 기본 신고 상세, 차량 상세, 보완 상세 네 개다.
공식 앱의 앱 이름·버전·appid·기기 정보 전체를 복제하지 않는다.
이 차이가 서버에서 거절·속도 제한의 원인이라는 실증은 없다.

버전 표식의 첨부 범위도 완전히 같지는 않다. 공식 `CapabilityManager.injectForRequest()`의
발급·소비 목록에는 `api/usr/login`이 없어 이 공통 훅은 로그인에 capability 버전 표식을 넣지 않는다.
우리 앱은 로그인 body에 그 표식을 명시적으로 넣는다. 이를 공식 로그인 요청을 그대로 재현한 것으로 설명하지 않는다.

### 8.2 저장·갱신·계정 경계

1. 로그인 응답의 `body.accessToken`과 허용된 `Set-Cookie`를 하나의 `OfficialSession`으로 묶는다.
2. `FlutterSecureStorage` 키 `official_app_session_v1`에 JSON으로 저장한다.
3. 세션에는 `token`, `username`, `epoch`, `expires_at`, `cookies`가 포함된다.
4. 재사용할 때 계정명·epoch를 확인하고, API 실행 전후에 계정·실행모드·generation 경계를 확인한다.
5. 앱용 `_session()`은 토큰과 만료를 검사하고, 만료까지 60초 이하이면 새 로그인으로 갱신한다.
6. 만료값은 JWT `exp`를 읽는다. 읽을 수 없을 때 코드의 기본값은 15분이며, 이는 서버 보장 유효기간이 아니다.
7. 성공한 조회 응답의 `Set-Cookie`는 현재 저장된 토큰·쿠키가 보낸 세션과 일치할 때 병합한다.
8. 일반 읽기의 인증 401은 한 번 새 로그인 후 재시도한다. 403·소유권 오류 등을 모두 같은 재로그인 조건으로 취급하지 않는다.
9. `clearToken()`은 포털 세션과 앱용 세션을 삭제하고 epoch를 변경한다.

`OfficialSession.ready`는 토큰과 `JSESSIONID`를 요구하지만, 앱용 `_session()`의 재사용 판정은
`ready`를 호출하지 않는다. 따라서 **우리 앱의 앱용 구현이 JSESSIONID 부재만으로 반드시 로그인을 거절한다고 설명하면 부정확하다.**
Client 모드와 데모 모드는 앱용 회원 조회의 자격 취득·scope 검사에서 제외된다.

### 8.3 쿠키 처리의 구체적 범위

- `cookieNames = ['JSESSIONID', 'WMONID']`이며 `cookieHeader`도 이 이름만 조합한다.
- 응답의 허용 쿠키를 이름→값 맵으로 병합한다. 빈 값, `Max-Age <= 0`, 또는 Max-Age가 없고 이미 지난 Expires는 삭제로 처리한다.
- 병합된 `Set-Cookie`를 분리할 때 Expires 날짜의 쉼표가 구분자로 오인되지 않도록 처리한다.
- 잘못된 형식의 쿠키는 파싱에서 제외한다.
- 저장 모델은 Domain, Path, Secure, HttpOnly, SameSite, 미래의 쿠키 만료 시각을 보존하지 않는다.
  응답 수신 시 삭제 조건 검사는 하지만, 저장 후 시간 경과에 따른 쿠키 자체 만료를 일반 cookie jar처럼 재평가하지 않는다.
- API URL 제한과 리다이렉트 금지로 전송 범위를 제어하지만, 브라우저 cookie jar 전체 동작과 동등한 구현은 아니다.

첨부 GET은 HTTPS·호스트 `m.safetyreport.go.kr`·443 포트·`/fileDown/` 경로 등을 검사하고,
앱용 세션의 쿠키와 UA·Referer를 보낸다. 이 함수는 JSON 회원 토큰이나 포털 Bearer 헤더를 추가하지 않는다.
URI 자체의 쿼리 토큰 유무는 별개다. 현재 첨부 함수에는 응답 쿠키를 `updateNativeCookies()`로 병합하는 호출이 없다.

## 9. 우리 앱의 포털 API와 비교

| 구분 | 앱용 API | 포털 API |
|---|---|---|
| 호스트 | `m.safetyreport.go.kr` | `www.safetyreport.go.kr` |
| 주 구현 | `SafepeopleApiService` | `StandaloneApiService` + `StandaloneAuthService` |
| UA | `MySafetyReport/official-read` | Android 10·Chrome 131 형태의 고정 브라우저 UA |
| 회원 토큰 위치 | JSON `body.accessToken` | HTTP `Authorization: BEARER ...` |
| 쿠키 | 허용 이름의 `Cookie` | 허용 이름의 `Cookie` |
| `X-Requested-With` | 공통 앱용 헤더에 없음 | `XMLHttpRequest` |
| 세션 저장 키 | `official_app_session_v1` | `official_session_v1` |
| 로그인 완료 조건 | 앱용 토큰 확인; JSESSIONID 필수 조건 없음 | 로그인 처리에 JSESSIONID 확인 존재 |

포털 UA의 정확한 설정 문자열은 다음과 같다.

```text
Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36
```

이는 우리 앱 코드의 설정값이며 공식 앱 네이티브 API의 UA가 아니다.
포털 로그인 공통 헤더에는 `Origin`, `Accept-Language`도 있지만 포털 조회 공통 헤더와 동일한 목록은 아니다.
같은 쿠키 이름을 사용하더라도 두 호스트·두 인증 흐름의 쿠키와 토큰을 서로 교환 가능한 것으로 취급하지 않는다.

## 10. 비밀값 없는 요청 구조 예시

다음은 공식 일반 회원 조회의 **설명용 구조**다. 패킷 캡처나 완전한 헤더 목록이 아니며,
각 필드의 출처·조건은 앞 절을 따른다. `<...>`는 모두 자리표시자다.

```http
POST /api/singo/mySingoDetail HTTP/1.1
Host: m.safetyreport.go.kr
User-Agent: TECH_REAL
Cookie: <저장된 쿠키 문자열; 존재 시>
```

```json
{
  "head": {
    "app_version": "3.2.8",
    "app_name": "안전신문고",
    "appid": "<application_id>",
    "screen_id": "<호출 화면 식별값>",
    "system_version": "<Android API 수준>",
    "system_name": "Android",
    "device_id": "<기기 식별값 또는 UNKNOWN>",
    "device_md": "<기기 모델>",
    "callback_request_data_flag": "n",
    "action": "defensiveCode",
    "service_id": "smartOffice"
  },
  "body": {
    "cNo": "<조회 입력>",
    "sttemntNo": "<신고번호>",
    "cPhoneNumber": "",
    "langType": "K",
    "accessToken": "<회원 토큰>",
    "jwtClientVersion": "jwt-attach-d8a-v3",
    "capabilityClientVersion": "nis-auth-capability-t2-v1"
  }
}
```

회원 토큰, 쿠키, 업무 입력이 같은 요청에 있어도 각각의 역할은 다르다.
서버가 어떤 조합을 요구하는지나 앱 진위 확인을 추가로 수행하는지는 이 예시로 판단할 수 없다.

## 11. 일반 조회 외 경로의 식별정보·토큰

1~10절은 `mnethttp()` → `HttpDefaultNetworkManager` 경로가 중심이다. 이 절은 같은 앱에서 **다른 전송기나 다른 화면 흐름**이
보내는 식별값을 정리한다. 모두 정적 분석이며 호출·패킷 캡처는 하지 않았다. 우리 앱은 이 경로들을 구현하거나 호출하지 않는다.

### 11.1 네이티브 신고 업로드: Play Integrity preflight와 업로드 토큰

웹 자산 `reportCommon.js`가 `M.execute('uploadReportData', 파일목록, submitData, options, callback)`을 호출하면
`ExtendWNInterface.uploadReportData()` → `SubmitReportActivity` → `db/g.java`의 `s()` → WorkManager `ReportUploadWorker` 순으로 진행한다.
전송은 Morpheus HTTP가 아니라 **Retrofit/OkHttp**(`kotlin/network/e.java`, 기준 호스트 `https://m.safetyreport.go.kr/`)다.

| 단계 | 요청·필드 | 코드상 출처 |
|---|---|---|
| 0. 활성 여부 | `options.isPlayIntegrityCheckEnabled`가 true일 때만 1~3단계 수행. false면 `integrity_token` 없이 업로드 작업 등록 | `db/g.java` `s()` |
| 1. 요청 해시 | `cId`, `cAW`, `cAE`, `ssnpcType`, `ssnpcCd`, `fromOfAttachFiles`, `createdOfAttachFiles`, `rescode`, `deviceId`, `timestamp`(ms)를 `\|`로 이어 SHA-256 | `eb/j.java` `b()` |
| 2. 무결성 토큰 | Play Integrity Standard API. warm-up의 cloud project number는 `88695425636` | `eb/k.java`; 토큰 요청 메서드 `d()`는 디컴파일 실패 |
| 3. preflight | `POST api/usr/preflight`, 헤더 `x-integrity-platform: android`, `x-integrity-token: <무결성 토큰>`, JSON body `{accessToken, refeshToken, cId}` | `eb/c.java`, `kotlin/network/h.java`, `TokenRequestDto.java` |
| 4. 응답 저장 | `resCd == "0"`이면 응답 `accessToken`·`refreshToken`을 저장. `sessionStatus == "expired"` 또는 401이면 만료 처리 | `h.java`, `TokenResponseDto.java` |
| 5. 업로드 | 파일 `@Multipart POST`(`urlToSaveFile`), 데이터 JSON/multipart `POST`(`urlToSaveData`). 두 인터페이스 모두 `Authorization` 헤더 인자를 가짐 | `eb/m.java`, `eb/l.java`, `kotlin/network/g.java` |

- `deviceId`는 `Settings.Secure.ANDROID_ID` 원값이며 없으면 `UNKNOWN_DEVICE`다(`db/g.java`). 일반 `head.device_id`(4절)와 출처가 다르다.
- preflight body의 키는 소스 그대로 **`refeshToken`**(오타 형태)이다. 응답 DTO 쪽은 `refreshToken`이다.
- 토큰 저장소는 `androidx.security.crypto` EncryptedSharedPreferences 파일 `secure_token_prefs`의 `access_token`, `refresh_token`이다.
  암호화 저장소 생성에 실패하면 평문 `secure_token_prefs_fallback`을 사용한다(`db/h.java`).
  이 저장소는 일반 JSON API의 `M.data.global('accessToken')`(7.1절)과 **별개**다.
- 업로드 데이터 JSON 본문은 `{head: {system_name}, body: {...submitData, attachFiles}}` 형태다(`g.java` `o()`).
  일반 경로의 `head`(4절)처럼 앱 버전·기기 정보를 채우는 코드는 이 경로에서 확인하지 못했다.
- `submitData`에는 웹 자산이 `system_name`, `langType`, `rescode`(`CONSTANT.RESOUCECODE`, 로컬 자산값 `20251104`),
  로그인 시 회원 기관 코드류(`nfvnzCd`, `sidoInsttCode` 등)를 넣는다.
- **`Authorization` 헤더에 실제로 넣는 값은 확정하지 못했다.** 업로드 코루틴(`g.java`의 `h.a.q`, `i.q`)이 디컴파일되지 않았다.
  저장된 업로드 토큰이 들어간다고 추정할 수 있으나 `Bearer` 접두사 유무를 포함해 검증되지 않았다.
- OkHttp 클라이언트에 cookie jar나 UA 설정이 없으므로, 이 경로에는 OkHttp 기본값(`Cookie` 없음, `User-Agent: okhttp/4.12.0`)이 적용된다고
  읽힌다. 무결성 검사를 끈 기본 설정에서 서버가 이 경로를 무엇으로 인증하는지는 확인하지 못했다.

로컬 웹 자산의 업로드 호출 두 곳(국문 `fileUploadV2`/`singoWriteForIllegalV2`, 영문 `fileUpload`/`singoEngWrite`)은 모두
`isPlayIntegrityCheckEnabled: false`다. 서버의 리소스 자동 업데이트로 실기기 자산이 바뀌었을 수 있으므로(12절) 런타임 값은 미확인이다.

### 11.2 자동 로그인 `api/sys/commCd`

`utils.js`의 `commCd()`는 일반 `mnethttp()` 경로로 다음 body를 보낸다.

| 필드 | 값의 출처 |
|---|---|
| `cId` | 영구 저장소(`mdata('storage')`)의 `userInfo.cId` |
| `cPass` | 같은 `userInfo.cPass`를 `M.sec.decrypt()`로 복호화한 **평문 비밀번호**. 비어 있으면 공백 한 글자 |
| `pageCnt` | 화면별 조회수 통계(`pageViewCounter.setInfo()`). 보낸 뒤 로컬 통계를 비움 |

- 로그인 성공 시 `M_MEM_02_S0001.js`는 비밀번호를 `M.sec.encrypt()`로 암호화해 `userInfo.cPass`에 넣는다.
  자동 로그인을 체크하면 이 `userInfo`가 영구 저장소에 남는다(`setPublicInfo('userInfo', ...)`, `c01=1`).
- `JwtManager`는 이 응답의 `userInfo === '0'`이고 토큰이 사용 가능할 때만 `accessToken`을 저장한다(7.1절의 `AUTO_LOGIN_TRCODES`).
- 즉 자동 로그인은 쿠키 재사용이 아니라 **저장된 ID·비밀번호로 서버에 다시 인증**하는 방식으로 읽힌다.
  `M.sec`의 암호화 키·알고리즘은 이 분석에서 확인하지 않았다.

### 11.3 간편 로그인·OTP

| 요청 | 식별 필드 | 비고 |
|---|---|---|
| `api/usr/login`(간편 로그인) | `cId`, `cPass` ← 저장소 `fastLoginId`, `fastLoginPw`(암호화 저장, `mdata(..., true)`로 복호화) | PIN·패턴·지문 인증 성공 후 저장된 계정으로 재로그인 |
| `api/usr/getotpsn` | `USERID` | 응답 `loginMap.SN`을 `fastLogin`의 `otpSerial`로 암호화 저장 |
| `api/usr/loginotp` | `USERID`(저장된 `fastLoginId`), `NAME`, `PHONE`, `USERPW`(OTP 번호), `cPass`(저장된 `fastLoginPw` 또는 빈 문자열) | `JwtManager` 발급 대상. 대문자 키를 쓰는 별도 계약 |

### 11.4 푸시 등록

- 푸시 서버는 Manifest `settings.push`의 `https://upmc.safetyreport.go.kr/`(UPNS)이고, FCM sender ID는 `88695425636`이다.
- 사용자 식별자 CUID는 로그인 중이면 `cId`, 아니면 `CONSTANT.PUSH_GUEST_CUID = 'GUEST_ID'`다. 이름(`cname`)도 같은 값이다
  (`utils.js` → `registerServiceAndUser`).
- 수신 처리 시 `M.plugin('push').remote.read({cuid: CLIENT_UID, ...})`로 읽음 표시를 보낸다(`pushCommon.js`).
- 푸시 플러그인 내부의 FCM 토큰·기기 등록 필드는 이번 분석 범위에서 추적하지 않았다.

### 11.5 SSO 링크·영상 토큰

- 자가점검·민간단체 메뉴는 `https://www.safetyreport.go.kr/SSO/sso.jsp?username=<fastLoginId>&ssotype=3|4|5[&siteid=<nfvnzCd>]`를
  내부 iframe 또는 외부 브라우저로 연다. **회원 ID가 URL 쿼리**에 들어가며 비밀번호는 넣지 않는다(코드에 주석 처리된 흔적만 있음).
- 동영상 첨부는 응답의 토큰을 `<source URL>?token=<fileToken>` 쿼리로 붙여 재생한다(`reportCommon.js`, `M_REP_*`).
  쿠키나 회원 토큰과 다른 파일 단위 값이다.

### 11.6 쿠키 처리 보충

- 6.2절의 `JSESSIONID` 별도 저장(`k0()`)은 키와 값을 `jc.b`(`AES/ECB/PKCS5Padding`, MCrypt)로 암호화해 프로세스 메모리 맵에 넣는다.
  `MainActivity`는 `onSaveInstanceState()`/`onRestoreInstanceState()`에서 이 값을 Bundle로 보존·복원한다.
- NetExt addon의 `HttpURLConnection` 경로(`ac/f.java` `d()`)는 WebView `CookieManager`의 쿠키와 저장된 `JSESSIONID` 값을 비교해
  `Cookie` 헤더를 고른다. 응답 `Set-Cookie`는 `CookieManager`에 넣고, 세션 이름으로 시작하면 별도 저장도 갱신한다.
- JS의 `WNUsingHttpCookie(false)`(`wnUsingHttpCookie` → `xb.b.A0`)는 HTTP 저장소 → WebView 동기화(6.1절 `d()`)만 끈다. 기본값은 true다.
- 브리지 `wn2NetCookieClear()`는 WebView 쿠키 전체와 저장된 `JSESSIONID` 값을 함께 지운다.
- 이번 소스 전체 검색에서 `WMONID` 문자열은 공식 앱에서 찾지 못했다. 서버가 발급하면 일반 CookieStore로 다뤄질 수는 있다.

## 12. 확인되지 않은 사항

| 질문 | 현재 근거로 가능한 답 |
|---|---|
| 실제 기기에서 일반 API UA가 무엇인가? | 기본 경로 코드상 `TECH_REAL`; 패킷 캡처 미실시 |
| 로그인에서 실제로 발급되는 모든 쿠키 이름은? | 미확인. 공식 코드에 JSESSIONID 취급, 우리 코드에 두 이름 허용이 있다는 사실과 구분 |
| 앱용 회원 조회에 쿠키가 반드시 필요한가? | 토큰만/쿠키만/둘 다 비교 실험 미실시 |
| JSESSIONID가 로그인 시 회전하는가? | 미확인 |
| WMONID는 인증인가, 관측용인가? | 서버 구현·설정 미확인 |
| 서버가 UA·appid·버전 표식으로 접근이나 속도를 달리 제한하는가? | 미확인. 이 필드의 존재만으로 인과관계를 주장할 수 없음 |
| 기기 ID가 실제 단말에서 고유한가? | 미확인. 소스에는 UNKNOWN 대체값 존재 |
| 공식 앱 서명·무결성 증명이 요청에 포함되는가? | 일반 조회 경로에서는 확인 못 함. 네이티브 업로드에는 Play Integrity preflight 구현이 있으나 로컬 웹 자산 설정은 비활성(11.1절) |
| 업로드 `Authorization` 헤더 값은 무엇인가? | 미확정. 해당 코루틴 디컴파일 실패. 저장된 업로드 토큰으로 추정할 뿐 접두사·값 미검증 |
| 무결성 검사를 끈 업로드를 서버가 무엇으로 인증하는가? | 미확인. OkHttp 경로에 쿠키 jar가 없고 JSON `head`도 `system_name`뿐이라는 코드상 사실만 확인 |
| 푸시 플러그인이 보내는 FCM 토큰·기기 필드는? | 미추적 |
| 실기기의 현재 웹 자산이 로컬 APK 자산과 동일한가? | 미확인. Manifest에 리소스 업데이트 경로가 있으므로 런타임 버전 대조 필요 |
| 서버가 `appid`를 어떤 값으로 받는가? | 설정값 참조 경로만 확인; 실제 값 미추출 |

## 13. 코드 대조 정정

| 기존 설명 또는 오해하기 쉬운 표현 | 코드 기준 정정 |
|---|---|
| 공식 앱의 쿠키 이름은 전혀 확인되지 않음 | 실제 발급 목록은 미확인이지만 소스에서 기본 JSESSIONID와 전용 getter·저장·전송을 확인할 수 있음 |
| 공식 앱의 모든 요청 UA는 하나 | 일반 JSON API·WebView·NetExt·영상 경로가 다름 |
| `system_version`은 Android 표시 버전 | 확인한 초기화는 SDK_INT 문자열 |
| `appid`는 곧 kr.go.safepeople | 프레임워크 application_id를 읽으므로 실제 값 대조 없이는 동일성 확정 불가 |
| 쿠키를 모두 저장하고 그대로 전송 | 우리 앱은 JSESSIONID·WMONID만 허용하고 속성은 저장하지 않음 |
| 앱용 세션도 반드시 ready 판정을 사용 | 앱용 재사용은 토큰·만료를 직접 확인하며 ready와 다름 |
| capability 버전 표식은 인증 자격 | 표식과 capabilityToken은 별도 필드이며 첨부 조건도 다름 |
| 공식 앱의 회원 토큰은 하나 | 일반 JSON API의 `M.data.global('accessToken')`과 업로드 preflight의 `secure_token_prefs` access/refresh 토큰이 별도로 존재 |
| 공식 앱 요청의 `deviceId`는 하나 | 일반 `head.device_id`(IMEI 시도/UNKNOWN 등)와 업로드 해시의 `deviceId`(ANDROID_ID 원값/UNKNOWN_DEVICE)는 출처가 다름 |
| 자동 로그인은 세션 쿠키를 재사용 | 코드상 저장된 `cId`와 복호화한 비밀번호로 `api/sys/commCd`를 다시 호출 |
| 공식 앱이 `WMONID`를 직접 다룸 | 로컬 소스 전체에서 해당 문자열을 찾지 못함 |
| (2026-10-30 대조) 우리 앱용 API UA는 `MySafetyReport/official-read`, 쿠키는 JSESSIONID·WMONID 두 개(1·8절 표) | 2026-10-24 사용자 결정 뒤 코드는 UA `TECH_REAL`(`safepeople_client_identity.dart`)이고 앱용 세션은 받은 쿠키를 이름 제한 없이 만료 시각과 함께 보관·전송한다(`OfficialSession.allCookies`). 1·8절 표는 결정 전 기록이다 |
| (2026-10-30, 3.2.9 대조) 앱용 업무 오류(200 + `resCd`≠0)는 모두 호환성 문제 | 3.2.9 `common_api.js`(D37/D38)는 `errorCode` `IDOR_APP_UPDATE_REQUIRED`·`IDOR_LOGIN_REQUIRED` 를 무토큰·만료 토큰 거절로 보고 재로그인한다. 우리도 이 둘을 401 처럼 재로그인 뒤 1회 재시도하고, 다시 오면 포털로 우회하지 않고 멈춘다 |

## 14. 소스 재현 기준

핵심 로컬 파일의 SHA-256은 다음과 같다. APK 원본·서명·배포 출처를 검증한 해시는 아니며,
분석한 파일 내용이 이후 달라졌는지 비교하기 위한 기준이다.

| 파일 | SHA-256 |
|---|---|
| `kr.go.safepeople-328/sources/kr/go/safepeople/implementation/HttpDefaultNetworkManager.java` | `10333e9e455ae6180dad3648183d65dfd5958f64c6f1c1cdd017de9c244fda5d` |
| `kr.go.safepeople-328/resources/assets/res/www/js/common/common_api.js` | `2a387043eec00ba0482adbb90726b816d0ec69bb3e7d8fdd2cc9e558c7894714` |
| `kr.go.safepeople-328/sources/kr/go/safepeople/kotlin/network/h.java` | `c9a242ec64ea0d5a5961d46554bd81ddf733f62aa50feba9846b85013a96d7f5` |
| `kr.go.safepeople-328/sources/kr/go/safepeople/kotlin/network/g.java` | `a9077f246ca2778ee9f5dabf6412d30777017c2537bc7f28054caa6abcae1699` |
| `kr.go.safepeople-328/sources/eb/c.java` | `712e4d1c2b95e0b8186f0df2eba74dec2e0ba77f4df195bee84b17daeddc0049` |
| `kr.go.safepeople-328/sources/eb/j.java` | `99109e4e002182adfb5d50cd77755371ad6fd78d558a905c5edf2891bb4bb533` |
| `kr.go.safepeople-328/sources/db/h.java` | `4aa0b7b07217b33a731d78c0a6c0f032fca4f11949dc93dc260dae0000d42d1d` |
| `kr.go.safepeople-328/resources/assets/res/www/js/common/utils.js` | `ecf1238ec5631229ee36371e62f74b95bc86f9563bdce06b5f9455dab8674ee2` |
| `kr.go.safepeople-328/resources/assets/res/www/js/common/reportCommon.js` | `b384cc57e9aba1cfa91082ceb59e52e86223d63eddab47b500227989380575f6` |

공식 앱 디컴파일 폴더는 현재 미추적 로컬 자료다. 해당 폴더가 없는 checkout에서는 문서의 소스 링크를 열 수 없다.
코드 분석 결과를 네트워크 실측이나 서버 권한 계약의 확정으로 대체하지 않는다.


## 2026-11-12 코드 대조 정정 — 회원 전화번호 정책 (D159·D163)

앱용 세션은 로그인 응답 `loginList`의 단일 회원 `cId`가 현재 자격과 정확히 일치할 때만 `cPhone2`를 읽는다. 암호화 앱용 세션의 `member_phone` 없음은 미수집, 빈 문자열은 최근 로그인에서 결측 확인, 그 밖은 확인한 번호다. 허용 문법은 선택적 선두 `+`와 ASCII 숫자 7~15자리이며 값 변환 없이 보존한다. null/키 없음/빈 문자열만 결측이며 다른 타입·잘못된 문법·회원 모양 손상·계정 불일치는 사용자에게 알리고 무전송으로 멈춘다. `cPhone`·설정 번호·이전 계정 번호로 대신하지 않는다.

| 요청 목적 | 전화번호 |
|---|---|
| 동기화·다시 불러오기 회원 상세 | 그 시도의 세션 `cPhone2`; 미수집 옛 세션만 정식 로그인 한 번 |
| 차량 전용·조건부 보완 전용 | 빈 문자열 |
| 영상 토큰 새 조회 | 빈 문자열 (동일 mySingoDetail이어도 별도 목적) |
| 로그인·기관검색·첨부 | 번호 추가 없음 |
| 포털 별점 | 기존 설정 번호 정책 유지, 이번 변경 없음 |

401 재인증은 새 세션으로 body를 다시 만들며 쿠키 갱신은 번호 상태를 보존한다. 번호는 앱용 암호화 세션 외 DB/raw/백업/커뮤니티/로그에 추가하지 않는다. 로그아웃·계정 변경은 기존 세대 fence와 세션 삭제를 따른다. Android의 승인된 차이는 회원 상세 번호 한 가지이며 UA/head/UNKNOWN/간격/쿠키/토큰/전송·재시도는 유지한다. iOS 제품 연결은 여전히 지원 대기이며 이 절은 연결 개방 기록이 아니다.

## iPhone 공식 프로필과 시험 전송 경계 (2026-11-12)

출처는 `.team/reports/ios-official-capture-20261112/README.md`와 가린 캡처 `flows.jsonl`이다. 공식 앱 UI 버전 `head.app_version=2.5.4`와 Morpheus 전송 UA 버전 `MobileClient/2.1.5.5`는 서로 독립이며 우리 앱 버전으로 계산하지 않는다. Android의 3.2.9/TECH_REAL/UNKNOWN은 유지한다. iOS `head`는 MobileClient/iOS/iPhone, 빈 screen_id·phone_no·callback_function·callback_request_data_flag, 기존 appid/service_id/action을 쓴다. system_version은 UIDevice, CFNetwork는 시스템 Bundle, Darwin은 uname에서 읽으며 읽기 실패를 추정 숫자로 대체하지 않는다. 공식 iPad `device_md`는 미확인으로 네이티브 프로필과 전송 모두 지원 대기다.

UUID는 별도 Keychain service `com.fentanest.mysafetyreport.official-device` / account `device-id-v1` / generic password이며 `AfterFirstUnlockThisDeviceOnly`, synchronizable=false이다. 정확한 item-not-found에서만 새 대문자 UUID를 저장하고 duplicate-item은 승자 재읽기, 읽기 오류·형식 손상·잠금은 오류로 멈춘다. 로그아웃·계정 교체·일반 자격 deleteAll 범위와 분리하며 안전신문고 요청 이외에는 전달하지 않는다. 실기기 재부팅/재설치/다른 기기 백업 복원 수명은 별도 검증 대상이다.

포털 UA는 main engine의 비영속 WKWebView에서 외부 URL 로드 없이 navigator.userAgent로 얻는다. 동시 준비를 합치고 실패 Future를 영구 캐시하지 않는다. 시스템 Safari 버전을 조립하거나 Android UA/이전 UA로 대신하지 않는다. 현재는 백그라운드 예약이나 headless engine 연결을 지원하지 않는다.

배포 기본값은 계속 닫혀 있다. Dart는 `SR_OFFICIAL_IOS_TEST=true`인 시험 빌드·release=false·준비 성공의 결합을 요구하고, 네이티브는 DEBUG가 아닌 제품에서 전송/준비 명령을 거절한다. Debug Swift 조건은 Debug xcconfig에만 있다. 시험 플래그는 제품의 연결 개방 결정이 아니다. m 및 www의 공용 진입(복원 첨부·사진 시각·별점·전국 현황)도 같은 미준비 가드를 쓴다. 외부 지도 이미지는 별도이며 안전신문고 자격을 붙이지 않는다. 준비 후에도 공식 호스트의 HTTP·다른 포트·userinfo·끝점 별칭은 무전송으로 거절해 일반 이미지 IO 경로로 빠지지 않게 한다. 사진은 헤더 준비 뒤 화면 생존과 계정/프로필 세대를 다시 확인한다.

URLSession은 ephemeral, 자동 쿠키·자격 저장소·캐시·리다이렉트를 끈다. 인증서 검증과 ATS는 시스템 기본 그대로이며 HTTPS만 허용한다. Cookie는 선택한 세션에서만 명시한다. JSON과 파일의 Content-Type/Accept는 분리하고 사진·파일 GET에 Range를 추가하지 않는다.

Dart 타이머가 시간 제한을 소유한다. native timeout은86400초로 Dart의10초~5분(영상 전체) 타이머보다 충분히 크게 두며, OS timedOut과 Dart timeout은 같은 typed 오류로 분류한다. 취소/엔진 불가/백그라운드 중단/TLS/미분류 오류는 네트워크 재전송으로 낮추지 않는다. 요청별 task registry의 didCompleteWithError 이후에만 cancel-and-wait ACK를 돌려준다. 본문 단일 구독 취소·클라이언트 종료·계정 교체는 이 ACK를 기다리고 늦은 계정 응답 저장은 기존 generation/scope fence가 거절한다.

URLSession이 해제한 본문을 전달한다. compressed 응답은 wire Content-Length를 decoded contentLength로 쓰지 않으며 null을 전달한다. 비압축은 알려진 길이를 유지하고 단절/불일치를 거절한다. JSON은 해제 후8MiB, 인증은1MiB, 네이티브 대기 버퍼는256KiB 상한이다. 첨부 캐시는 원래 누적 파일 크기 상한이 없는 스트리밍 경로로, 큐 상한과 파일 길이·해시 검사를 유지한다. suspend 뒤 추가 callback도 큐 상한에 포함하고 초과하면 취소 후 완료를 기다린다.

공식 업데이트 때에는 UA·head 버전 각각, 시스템 CFNetwork 취득, 헤더 이름/값, loginList 계정/번호 모양, WMONID 출처·다중 Set-Cookie, JWT/Capability 표식, 상세·차량·보완·영상 재조회 목적별 본문을 재확인한다. 새 프로필 필드를 DB/raw/v3에 추가하지 않는다. 과거 파일403의 단일 원인은 아직 미확정이며 이번 로컬 시험으로 원인이 해소됐다고 판정하지 않는다.

### iOS 영상 미리보기 수명

공식 캡처는 앱 URLSession UA로 약47MB 파일 전체를 한 번 GET하며 Range가 없다. 로컬 AVURLAsset 시험에서는 다른 호스트로 redirect될 때 Cookie 전달을 관측했다. 총괄 승인에 따라 iOS는 같은 네이티브 어댑터로 파일을 먼저 받고 `VideoPlayerController.file`로 재생한다. Android의 네트워크 플레이어 분기는 유지한다. 사진 미리보기·촬영 시각·첨부 캐시도 iOS 공식 호스트에서는 같은 어댑터를 쓰며 네트워크 AVPlayer로 전달하지 않는다.

다운로드는 진행 표시·취소와 cancel-and-wait를 제공한다. 기존 토큰 재조회 흐름과 빈 전화번호 정책을 재사용한다. 상한100MiB는 공식 서버 제한이 아니라 앱 미리보기 정책으로, 캡처 파일의 두 배 이상이며 기존 첨부 캐시 예산300MiB보다 작다. 길이 없는 응답도 누적 크기를 검사한다. 헤더·본문 idle20초/전체5분을 Dart가 관리한다.

파일은 PrivateFiles가 보호하는 앱 임시 영역의 무작위 `ios_video_` 폴더에 두고 백업에서 제외한다. 주소·토큰을 이름이나 메타데이터로 쓰지 않는다. 재생 종료·화면 이탈·계정/프로필 변경에 삭제하고, 다음 시작의 CacheHygiene은 활성 lease가 없는 잔여 폴더를 지운다. 공간 부족·큰 파일·재생 불가 형식은 쉬운 안내를 제공한다. 공식 앱에서 소리만 나왔던 실제 파일의 코덱 확인은 실기기 NOT_RUN이다.

### iPhone 본문 길이 상한: 경로별 현황 (2026-11-13 검수 반영)

네이티브 어댑터는 클라이언트마다 `limit`(해제 뒤 바이트)을 받는다. 어느 경로에 상한이 있고 어디에 없는지는 다음과 같다.

| 경로 | 상한 | 받은 자료를 어디에 두나 |
|---|---|---|
| 앱용 JSON(`safepeople_api_service.dart` 앱용 클라이언트), 전국 현황(`sunwi_service.dart`) | 8MiB(기본값) | 메모리, 상한 안 |
| 포털 로그인·갱신(`official_portal_auth_transport.dart`) | 1MiB | 메모리, 상한 안 |
| 사진 촬영 시각(`photo_capture_time.dart`) | 앞부분만 읽고 끊음 | 상한 안 |
| 영상 미리보기(`ios_video_download.dart`) | 100MiB, 5분·20초 | 앱 전용 임시 파일 |
| 첨부 캐시(`attachment_cache.dart`) | **없음**(기존 캐시 총량 정책만) | 파일로 이어 씀 — 메모리에 쌓지 않음 |
| 포털 GET 전반·공식 사진 재조회(`standalone_api_service.dart`의 `_client`) | **없음** | **메모리에 전부** 쌓음(`http.Response`) |
| 앱용 첨부 한 번에 받기(`safepeople_api_service.dart`의 `fetchAttachment`) | **없음** | **메모리에 전부** 쌓음 |
| 상세 화면 사진(`report_detail_sheet.dart`) | **없음** | **메모리에 전부** 쌓음(`MemoryImage`) |

상한이 없는 경로는 Android가 이전부터 `http.Client`로 같은 방식(상한 없음, 메모리에 전부)이었으므로 이번 변경이 새로 만든 계약은 아니다. 다만 메모리에 전부 쌓는 세 경로는 매우 큰 응답에서 앱이 메모리를 많이 쓸 수 있는 결함으로 본다. 상한을 어디에 둘지(사진 상한 등)는 제품 결정이라 이 변경에 넣지 않았고 총괄에게 올렸다.

### 취소 세대 (2026-11-13)

`OfficialIosTransport.cancelAll()`은 세대 번호를 올린다. `OfficialIosClient.send`는 시작할 때의 세대를 기억하고, 비동기 준비(본문 읽기·이벤트 채널 준비)를 마친 뒤 등록 직전에 세대가 바뀌었으면 `cancelled`로 거절한다. 취소 호출 때 아직 등록되지 않은 요청이 취소 뒤에 네이티브로 나가던 경합이 재현되어(시험: 취소 직후 시작 중인 `send`가 `start`까지 감) 고쳤다. 취소 뒤에 새로 시작한 요청은 새 작업이라 정상으로 나간다.

### 아이폰이 요청을 보내는 호스트 (2026-11-13 결정)

공식 아이폰 앱 캡처(2026-11-12, `flows.jsonl`)에서 공식 앱이 접속한 정부 호스트는 `m.safetyreport.go.kr`(58건)·`www.safetyreport.go.kr`(53건)·`stream-ext.safetyreport.go.kr`(10건)뿐이고 기본 호스트 `safetyreport.go.kr`는 0건이다. 그래서 아이폰에서는 기본 호스트 주소로 **어떤 경로로도 요청하지 않는다**: `requireSupportedUri`가 전송 전에 `unsupported_host`로 거절하고(네이티브 전송도, 일반 이미지 입출력도 시작하지 않음), 화면에는 "이 파일은 아이폰에서 아직 불러올 수 없어요."를 보인다. 주소를 www로 바꿔 보내지 않는다. 준비 전·release에서는 지금처럼 그 앞의 미준비 가드가 먼저 막는다.

Android는 바꾸지 않았다. 기본 호스트 첫 요청은 헤더 없이 나가고, 401/403이면 포털 세션의 Authorization·Cookie를 붙여 한 번 다시 요청한다. 아이폰에서 이 재시도를 구현하지 않은 이유는 공식 아이폰 앱이 보낸다고 확인된 요청이 아니기 때문이다.

실계정 E2E 전에 확인할 것: **실제 자료에 기본 호스트 주소가 있는가(건수만 센다), 있다면 공식 아이폰 앱이 그 자료를 어떻게 여는가.** 있다고 확인되면 그때 아이폰 지원 방식을 다시 정한다.

### 승인된 Android 차이에 딸린 로그인 한 번 (2026-11-13)

번호를 수집하기 전에 저장된 Android 옛 세션에는 `member_checked`가 없다. 목록에서 여는 상세(`mySingoDetail`)는 번호가 필요한 요청이라 `_session`이 이 세션을 재사용하지 못하고(`safepeople_api_service.dart:392`, `!requireMemberPhone || old.memberPhoneChecked`) 로그인을 한 번 더 한다. 이 로그인은 응답을 확인했다는 표시(`memberPhoneChecked`, 번호가 없어도 true)를 저장하므로 **사용자당 업데이트 직후 첫 목록 상세에서 한 번뿐**이고, 번호를 확인하지 못하는 계정(로그인 응답에 회원 목록이 없는 원래 모양 등)에서도 상세를 열 때마다 반복되지 않는다. 차량·보완·영상 토큰 재조회·첨부는 번호가 필요하지 않아 이 로그인을 일으키지 않는다. 시험: `safepeople_api_service_test.dart`의 "legacy Android session: one extra login…", "original login response shape…". 위 "Android의 승인된 차이"에 이 로그인 한 번이 포함된다.

### 아이폰 공식 연결 실패의 전달 계약 (2026-11-13, 3회 규칙 설계)

아이폰의 공식 연결 실패는 두 종류다: 전송 오류(`OfficialIosTransportException`, 종류 코드 있음)와 지원 대기(`OfficialIosIdentityPending`). 같은 유형의 누락(전송 경계 → 외부 열기 → 사진 인증 재조회)이 세 번 지적된 원인은, 소비처마다 사람이 기억으로 점검했고 서비스의 넓은 catch가 T만 알아 P를 놓쳤으며 마지막 표시 경계가 제각각이었던 것이다.

- **판정과 표시는 한 곳:** `lib/services/official_ios_failure.dart`의 `isOfficialIosFailure`(아이폰 조건 안에서만 참)와 `officialFailureMessage`(정해진 `userMessage`, URL·토큰·원문 없음). 중간 서비스는 T/P를 그대로 올리고, 반복 작업의 소유 경계가 아래 분류에 따라 중단 또는 항목 실패로 기록한다. 화면·결과·상태·로그는 안전한 안내를 쓴다. 새 코드는 명시 분류 전까지 실행 중단이다.
- **사진:** 처음 준비와 401/403 뒤 인증 재조회가 `_setFailure` 한 함수를 지난다. 원래의 401/403으로 덮거나 자동 재시도하지 않는다. 원본 열기도 같은 정해진 안내(지난 "unsupported_host만" 제한은 총괄 결정으로 이 계약으로 통일).
- **로그인:** 포털 로그인의 바깥 catch가 안쪽에서 다시 던진 전송 오류를 일반 인증 예외로 바꾸던 것을 고쳤다. keepalive(앱 시작·55분 주기)는 받는 곳이 없는 Future 대신 `_keepAliveTick`이 아이폰 실패를 마지막 로그인 결과(계정 상태)에 안내로 남긴다. 그 밖의 오류는 이전처럼 올린다.
- **실행 중단(run-level):** cancelled/interrupted/engine_unavailable/timeout/network/tls/locked/identity_storage/profile_unavailable/ipad_pending/not_enabled/protocol_error/unclassified/invalid_request/body_limit와 지원 대기 P, 미지의 새 code. 다음 항목 진행·완료 표시·신고별 실패 횟수 증가 없이 종류·안내·현재 재개 위치를 보존한다. 확실하지 않으면 멈춘다.
- **항목 실패(item-level):** unsupported_host/buffer_limit만 해당한다. buffer_limit은 요청별 미소비 버퍼 상한이다. 총괄의 초기 item 후보 중 invalid_request는 native의 중복 task ID도 포함하고, body_limit은 헤더 없는 본문도 포함하므로(프로토콜/실행 상태 여부 불확실) 이 둘은 run-level로 보수적으로 올린다. 영상도 native body_limit을 크기가 확정된 영상 오류로 바꾸지 않고 원래 종류를 올린다. 실제 Dart 길이/누적 바이트 검사에서 확인한 크기 초과는 기존 영상 크기 안내를 유지한다. 그 파일·부가 값·신고의 실패 종류와 안내를 남기고 다음 항목은 진행한다. 보강에서는 부가 값 없이 저장하는 기존 순서를 따른다. 전체 목록 건수처럼 진행에 필요한 정보 자체를 얻지 못하면 계속할 근거가 없으므로 중단한다.
- **저장 순서:** 보강 → 공유 capture → 개인 DB 저장 → personal-save 확인을 유지한다. 실행 중단 보강 실패에서는 현재 미저장 상세 응답은 저장하지 않고 현재 신고에서 멈춘다(부분 원본·unavailable 표시·공유 event 없음). 이미 저장한 신고·부가 값은 그대로다. 다음 실행이 현재 상세를 1회 다시 받는 비용은 받아들인다. 중간 보관이나 원본 우선 저장은 하지 않는다. Android 순서·best-effort는 그대로다.
- **대기 목록 확인:** 원래 오류 객체·결과 안내(`SingleSyncOutcome.notice`)와 작업 로그를 보존한다. run-level은 큐를 그대로 두고 중단, item-level은 해당 신고를 큐에 남기고 다음 신고를 확인한다.
- **원본 1회 전송(backfill):** 신고별 시도 횟수·보류에 넣지 않고 서버가 아는 기존 사유 코드(`network`)로 멈추며 정해진 안내는 이 기기의 진행 상태에만 남긴다(서버 보고 형식 불변). 별점·촬영 시각의 run-level은 unavailable 표시 없이 현재 신고에서 멈춘다. item-level은 로컬 부가 marker에 failure:<kind>와 작업 안내를 남기고 원본 전송을 계속한다. 진행 카드의 notice는 로컬용이며 서버 보고 whitelist에는 넣지 않는다.
- **재고 검사(`test/tool/official_failure_inventory_test.dart`):** 수집과 의미 판정을 분리한다. lib 전체 AST의 공식 호출/처리 helper 및 2단계 선언 도달, 변수의 send/get/post/prepare/inventory/enqueue/receipt/closeAndWait/cancelAndWait 보수적 상위집합에서 명시 타입 catch·finally도 수집한다. formatter/rethrow가 있어도 본문을 제외하지 않는다. 보존 함수 본문도 별도 고정하며, 모든 판정은 클래스와 중첩 함수 문맥·종류·순번·전체 try/정리/handler 본문 hash가 있는 JSON 검토 목록에 남긴다. 같은 본문의 별개 catch를 합치지 않는다. 검증 시험은 실제 test/testWidgets AST 선언과 파일·전체 이름을 대조하며 주석/호출문 부분 문자열은 인정하지 않는다.
- **인스턴스·콜백 대조:** `tool/ios_ident/official_instance_inventory.dart`는 analyzer resolved AST로 공식 client/portal/video 및 일반 http.Client/BaseClient 수신 메서드를 수집한다. 미관찰 Future 후보는 await/return/저장/중첩/버림으로 나누어 원본 owner까지 대조한다. 구문/타입 재고는 임의 dynamic·외부 패키지 내부 효과를 증명하는 전체 호출 그래프가 아니므로 새 경계는 별도 의미 검토가 필요하다.
- **정리 owner:** 이미 실패한 iOS 작업의 정리 완료는 기다리되 cleanup 실패가 primary를 덮지 않는다. cleanup 오류는 FlutterError의 별도 owner로 보고한다. 성공 뒤 정리 실패는 성공으로 낮추지 않는다. 영상 무효화의 안내 실패와 실제 취소는 독립적으로 처리한다. 포털 동기 close도 cached 종료 Future를 즉시 관찰하고 최종 closeAndWait 호출자에게 원래 오류를 남긴다.
- **반복 보강:** 목록 동기화와 대기 목록 확인의 촬영 시각 보충은 같은 경계를 쓴다. 마무리 보강의 run 실패도 현재 미완료 행/종류/안내를 남기고 실행 완료로 표시하지 않는다. 별점 준비 조회의 item 실패는 그 단계의 종류/안내를 남기고 실제 신고 조회는 계속한다. 지역 현황의 item 실패는 해당 지역의 종류/안내를 결과에 남기고 같은 지역을 자동 재시도하지 않는다. run 실패는 이미 시작한 병렬 batch의 종료까지 소유하며 새 batch/재시도는 시작하지 않는다.
- **한계:** Android의 같은 best-effort·로그인 정책과 전체 API의 결과 타입 전환은 범위 밖이다. 실계정 도달 빈도·기기별 Foundation 동작은 합성 시험으로 확인한 것으로 쓰지 않는다.

실계정 E2E 전 확인: 미지 code/protocol_error 같은 불확실한 실패는 같은 신고에서 매번 멈출 수 있다. 사용자는 그때마다 같은 안전한 안내를 보게 되며, 원인을 확인하기 전 다음 항목 진행으로 자동 완화하지 않는다.

- iOS 영상 대기열은 다운로드 owner의 실제 종료/취소 ACK까지 기다린다. 대기열 자체의 30초 해제로 다음 요청을 앞당기지 않는다. 헤더/본문 및 5분 전송 제한은 다운로드 owner가 계속 책임진다. Android의 기존 30초 대기열 동작은 유지한다.

### D177 — iPhone 저장 세션의 단일 재로그인 (2026-11-13)

저장된 앱용 세션이 깨졌거나 현재 계정·세대와 다르거나 저장된 회원 전화번호 형식이 손상되었으면 iPhone도 그 세션을 재사용하지 않고 저장된 자격으로 기존 로그인 경로를 한 번 탄다. 손상된 세션의 쿠키·번호는 새 로그인에 넘기지 않는다. Android의 기존 동작(손상 번호만 미수집 처리)은 유지한다.

이는 저장값의 분류 변경이며 새 로그인 응답 확인은 그대로다. 회원 상세에서 새 응답의 계정·전화번호 모양을 확인하지 못하면 정해진 안내로 멈추며 재로그인을 반복하지 않는다. 새 세션 저장을 await하므로 저장 실패는 호출자에게 그대로 드러나고 조회로 넘어가지 않는다. 암호 읽기 실패를 자격 없음으로 바꾸지 않으며 T/P 전파와 출시본 연결 차단도 그대로다. 401로 인한 기존 재인증 정책은 별개로 유지한다.

시험: `test/native/ios_campaign/phone_policy.dart`의 Android/iOS 쌍으로 깨진 JSON·다른 계정·다른 세대·손상 번호 이후 두 번 상세 조회에서 로그인 1회와 새 번호/세션 저장을 확인한다. 새 응답 계정 불일치와 세션 쓰기 실패도 로그인 1회·상세 무전송으로 확인한다.
