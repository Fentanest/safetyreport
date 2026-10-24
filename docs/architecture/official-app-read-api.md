# 공식 앱용 읽기 API 전환 조건

현재 제품은 포털 API를 사용한다. 이 문서는 로컬 `kr.go.safepeople-328` 소스에서 확인한 공식 앱용 API의 계약과
무손실 전환 조건이다. 앱용 API는 아직 제품 수집 경로에 연결하지 않았다. 속도·실계정 비교 결과는 `CHANGELOG.md`에 기록한다.

## 서버와 인증

- `resources/assets/res/Manifest.xml`의 `TECH_REAL`: `https://m.safetyreport.go.kr/`.
- `sources/kr/go/safepeople/implementation/HttpDefaultNetworkManager.java`: JSON POST `{head: {...}, body: {...}}`.
  응답도 `{head, body}`이고 HTTP 성공 외에 `head.result_code == "200"` 및 `body.resCd == "0"`을 확인해야 한다.
- `js/ui/M_MEM_02_S0001.js`의 `api/usr/login`: `body.cId`, `body.cPass`, `langType`으로 회원 로그인한다.
  응답 `body.accessToken`을 메모리에 받아 이후 요청에 사용한다. 포털 OAuth 토큰과 혼용하지 않는다.
- `js/common/common_api.js`의 `JwtManager.injectObservationToken`: 회원 조회 body에 `accessToken`과
  `jwtClientVersion`을 부착한다. 현 리소스 표식은 `jwt-attach-d8a-v3`다. capability 표식은 `nis-auth-capability-t2-v1`이다.
  비회원 전화번호 조회는 별도 인증 capability 계약이며, 회원 로그인 실패의 대체 경로로 사용하지 않는다.
- 진단에서 로그인 뒤 OTP 시리얼 발급·푸시 등록·SMS·회원정보 변경·신고 수정/접수/취하는 호출하지 않았다.

## 소스에서 확인한 읽기 경로

| 경로 | 입력·결과 | 소스 |
|---|---|---|
| `api/singo/mySingoList` | `rNum` 1부터, `rCnt`(앱 기본 15), 기간·검색·상태·회원 ID. `bbsList`, `singoCnt`, `resCnt`, `rowEnd` 반환 | `js/ui/M_MY_01_S0001.js` |
| `api/singo/mySingoDetail` | 회원 축은 `cNo`, `sttemntNo`, 빈 `cPhoneNumber`와 회원 토큰. `singoList`, `answerList`, `splmntList`, `retrialList`, `fileExist` 반환 | `js/ui/M_MY_01_S0002.js` |
| `api/singo/selectVhclSafeReport` | 같은 회원의 `cNo`, 빈 `cPhoneNumber`와 회원 토큰. `vhclData`에 좌표·차량번호·발생일시 등 | 같은 파일의 `selectVhclSafeReportForSubmit` |
| `api/singo/selectMySafeReportSplmnt` | 보완 화면용 별도 조회. 제품 전환을 위한 필드 대조는 미완료 | `js/ui/M_REP_01_S0004.js` |
| `api/singo/getExtensionHistory` | 연장 이력 조회. 제품 전환을 위한 필드 대조는 미완료 | `js/ui/M_MY_01_S0002.js` |

`mySingoDetail`은 단건 입력이다. 확인한 조회 화면과 공통 호출부에서 상세 일괄 조회나 변경 버전/ETag 계약은 찾지 못했다.
다른 API 이름을 추측해 대량 요청하거나 응답의 필드 존재만으로 데이터가 동등하다고 간주하지 않는다.

## 포털 응답과의 차이

| 항목 | 앱용 API | 전환 조건 |
|---|---|---|
| 본문 | `cAContents` 계열은 표시용 HTML/엔터티를 포함한다. `orgnlCAContents`는 포털의 `ORGNL_C_A_CONTENTS`에 대응한다 | 원문과 표시값을 구분한다. HTML/공백 제거 비교는 유사성 진단일 뿐 원문 동등성 증거가 아니다 |
| 날짜 | 상세 `cDate`는 관측 표본에서 `yyyyMMddHHmm`, 포털 `C_DATE`는 `yyyy-MM-dd HH:mm` | 날짜·시각을 모두 보존하는 명시적 변환 및 경계값 시험 |
| 위치·차량 | 단건 상세에는 포털의 `C_A_W/E`, `VHRNO`가 없다. `selectVhclSafeReport.vhclData`에서 일부를 받을 수 있다 | 최신 보완 좌표·차량과 원래 값을 구분하고 추가 요청 비용까지 측정 |
| 답변 | `answerList`의 기관명·담당자·결과 문구 등은 표본의 표시 내용이 대응한다. 포털의 `C_MANAGE_ORG` 기관코드는 이 응답에서 확인되지 않았다 | 기관명으로 코드를 추측하지 않는다. 신규/변경 답변의 원문 기관코드 확보 필요 |
| 보완 | 앱은 `splmntList`, 포털은 상세의 `SPLMNT_*` 필드를 함께 사용한다 | 미응답·요청자·요청/완료일·의견·보완된 차량/위치/사진을 전체 비교 |
| 첨부 | 앱은 경로 배열·토큰·출처 등 별도 구조를 쓴다 | 사진·영상·문서·지도·답변 첨부의 URL 의미와 순서를 보존 |
| 파일 시각 | `c_files_create_time`은 공식 앱에서 일반 갤러리 파일의 **저장일시**로 표시한다 | EXIF `DateTimeOriginal` 촬영 시각을 대체하지 않는다. 추정 과태료 입력에 바로 넣지 않는다 |

## 제품 전환 시 지켜야 할 경계

1. 현재 `raw_detail.dart`는 포털 `result` 아래 대문자 신고자 키 5개만 제거한다. 앱용 `head/body`, `singoList.cId/cPhone2`,
   첨부 토큰 등을 그대로 연결하면 정제 범위가 맞지 않는다. 양쪽 서버·모바일에서 앱용 원본의 명시적 정제 및 출처 계약부터 정의한다.
2. 앱용 응답을 포털 원본인 것처럼 재작성하지 않는다. 실제 받은 원본과 정규화된 파서 입력을 구분하고 재파싱·백업·공유 계약을 함께 검증한다.
3. 미확보 필드는 빈 문자열/null로 덮지 않는다. 추가 조회로 확정하거나 해당 건을 포털 경로로 보낸다. 추가 조회·fallback 비율을 포함해 전체 처리량을 측정한다.
4. 초기 수집·증분·알림 단건·재구축에서 같은 필드 의미와 완료 기준을 사용한다. 속도 측정은 신규/완료/취하/보완 중·완료 및 모든 신고 분류를 포함한다.
5. 앱용 API도 자체 429·인증 실패에 정상적으로 대기/중단한다. UA·IP·계정 회전이나 다른 경로를 순환하는 제한 회피로 구현하지 않는다.

예상 이득의 핵심은 앱용 API의 짧은 단건 조회 시간이다. 전체 동기화의 배속은 원본 필드 보완과 저장·사진·공유까지 포함해 따로 검증해야 한다.
