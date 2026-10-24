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
| `api/singo/selectMySafeReportSplmnt` | `cNo`, 빈 `cPhoneNumber`와 회원 토큰. `splmntData`에 보완된 차량·위치·발생일시·의견·첨부 등을 반환 | `js/ui/M_REP_01_S0004.js` |
| `api/singo/getExtensionHistory` | 연장 이력 조회. 제품 전환을 위한 필드 대조는 미완료 | `js/ui/M_MY_01_S0002.js` |
| `api/singo/singoAgencySearchList` | `keyword`, `singoExpsrAt`로 기관 검색. `agencySearchList`의 `INSTT_CODE`, `LOWEST_INSTT_NM`, `TOP_INSTT_CODE/NM` 등 | `js/common/common_api.js`의 `getSearchKeywordGigwanListFromServer` |
| `api/singo/singoAgencyLowLevelList` | `top_instt_nm`, `singoExpsrAt`로 하위기관 검색 | 같은 파일의 `getSubLevelGigwanListFromServer` |

`mySingoDetail`은 단건 입력이다. 확인한 조회 화면과 공통 호출부에서 상세 일괄 조회나 변경 버전/ETag 계약은 찾지 못했다.
다른 API 이름을 추측해 대량 요청하거나 응답의 필드 존재만으로 데이터가 동등하다고 간주하지 않는다.

## 포털 응답과의 차이

| 항목 | 앱용 API | 전환 조건 |
|---|---|---|
| 본문 | `cAContents` 계열은 표시용 HTML/엔터티를 포함한다. `orgnlCAContents`는 포털의 `ORGNL_C_A_CONTENTS`에 대응한다 | 원문과 표시값을 구분한다. HTML/공백 제거 비교는 유사성 진단일 뿐 원문 동등성 증거가 아니다 |
| 날짜 | 상세 `cDate`는 관측 표본에서 `yyyyMMddHHmm`, 포털 `C_DATE`는 `yyyy-MM-dd HH:mm` | 날짜·시각을 모두 보존하는 명시적 변환 및 경계값 시험 |
| 위치·차량 | 단건 상세에는 포털의 `C_A_W/E`, `VHRNO`가 없다. `selectVhclSafeReport.vhclData`에서 일부를 받을 수 있다 | 최신 보완 좌표·차량과 원래 값을 구분하고 추가 요청 비용까지 측정 |
| 답변 | `answerList`에는 원문 기관코드가 확인되지 않았지만 별도 기관 검색은 `INSTT_CODE`를 반환한다 | 기관 검색 결과가 처리기관 전체를 포괄한다고 가정하지 않는다. 동일명·부서·폐지/개편 및 과거 답변의 코드가 불확실하면 포털로 보강 |
| 보완 | 기본 상세의 `splmntList`와 전용 조회의 `splmntData`를 조합한다 | 아래 필드별 출처와 시각 정밀도, 다회차·기한 만료 경계를 따른다 |
| 첨부 | 앱은 경로 배열·토큰·출처 등 별도 구조를 쓴다 | 사진·영상·문서·지도·답변 첨부의 URL 의미와 순서를 보존 |
| 파일 시각 | `c_files_create_time`은 공식 앱에서 일반 갤러리 파일의 **저장일시**로 표시한다 | EXIF `DateTimeOriginal` 촬영 시각을 대체하지 않는다. 추정 과태료 입력에 바로 넣지 않는다 |

## 기관코드 연결

공식 앱의 기관 선택 UI는 `singoAgencySearchList` 결과에서 `LOWEST_INSTT_NM`을 비교해 `INSTT_CODE`를 고른다
(`popupManager.js`의 `getGigwanCode` 및 선택 콜백). 이 코드는 **기관 선택 목록 조회**이며 특정 과거 답변의 기관코드를 직접 반환하는 계약은 아니다.
`singoExpsrAt`는 소스에 Y(안전신고)·N(안전제안) 두 값이 있고, 부모·자식 조회 경로도 존재한다.

구현 시 검색 결과의 첫 행을 쓰거나 비슷한 이름의 상위기관 코드로 대체하지 않는다. 정확히 식별되고 검증된 매핑은 재사용할 수 있지만,
검색되지 않는 기관·동명이 기관·기관 개편·원문 코드와 다른 경우에는 기존 원문 코드/포털 대조를 유지한다.
기존 `agency_registry`가 이름으로 계산하는 현행 통계 코드(`code_derived`)와 신고 답변 원문 `C_MANAGE_ORG`를 혼동하지 않는다.

## 보완의 필드별 조회 경로

회원 토큰으로 기본 상세를 읽은 뒤, 보완이 있는 건에만 전용 조회를 추가한다. 전용 조회는 `selectMySafeReportSplmnt`이며
`updateMySafeReportSplmnt` 등 수정/제출 경로를 호출하지 않는다.

| 보존 항목 | 앱용 출처 | 주의점 |
|---|---|---|
| 보완 차수 | `splmntList[].splmntDmndNo`, `splmntData.SPLMNT_DMND_NO` | 배열의 마지막 원소가 무조건 최신이라고 가정하지 않고 차수를 확인한다. 다회차는 별도 검증 필요 |
| 요청자·연락처 | `splmntList[].splmntRqstr`, `splmntRqstrTelno` | 전용 조회에 없는 값을 기본 상세에서 보충한다 |
| 요청 내용·신고자 의견 | 전용 조회의 `SPLMNT_DMND_CONTENTS`, `SPLMNT_ANS_CONTENTS` | 표시 HTML을 제거한 값으로 원문을 덮지 않는다 |
| 요청·실제 완료 시각 | 기본 상세의 `splmntDmndDt`, `splmntCmptnDt` | 관측 형식은 `yyyyMMddHHmm`(분 단위). 전용 조회의 `SPLMNT_CMPTN_DT`는 `yyyyMMdd`(일 단위). 포털의 epoch milliseconds를 그대로 복원할 수 있는 계약이 아니다 |
| 보완된 위치·차량·발생 시각 | 전용 조회의 `SPLMNT_VHRNO`, `SPLMNT_C_A_W/E`, `SPLMNT_RN_ADRES`, `SPLMNT_C_A_ADD*`, `SPLMNT_DEVEL_DATE/TIME` | 기존과 같이 보완 완료 조건을 확인한 뒤 원래 신고 값에 반영 |
| 보완 첨부 | `SPLMNT_C_FILES`, `SPLMNT_C_R_FILES` 및 정렬된 `C_FILE_NAMES`, `C_FILE_TY_LIST`, 토큰·크기·출처 배열 | 새 파일 경로의 날짜 기준은 서버 `C_FILE_DATE_BASE`를 사용한다. `FQ_SPLMNT_DMND_NO`와 최신 차수를 맞춘다 |
| 완료·미응답 | `SPLMNT_CMPTN_YN`, 신고의 `cNow/cNowStat`, 이력의 보완 가능 기간 | `SPLMNT_FNSH_YN`은 확인한 두 앱용 응답에 없다. N 완료 플래그만으로 미응답이라고 판단하면 취하 신고를 잘못 표시한다 |

분 단위 시각을 임의로 초 `00`으로 채워 기존 초 단위 값과 같다고 처리하지 않는다. 정밀 시각·기한 종료·보완 항목 코드 또는
다회차가 확정되지 않는 건은 포털 상세로 보강한다. 보완이 있는 소수 건만 보강하는 구조는 일반 건의 빠른 앱용 조회와 병행할 수 있다.
현재 표본에는 완료와 취하 사례가 있으며, 활성 보완·기한 만료·다회차 전체의 동등성은 아직 미검증이다.

## 제품 전환 시 지켜야 할 경계

1. 현재 `raw_detail.dart`는 포털 `result` 아래 대문자 신고자 키 5개만 제거한다. 앱용 `head/body`, `singoList.cId/cPhone2`,
   첨부 토큰 등을 그대로 연결하면 정제 범위가 맞지 않는다. 양쪽 서버·모바일에서 앱용 원본의 명시적 정제 및 출처 계약부터 정의한다.
2. 앱용 응답을 포털 원본인 것처럼 재작성하지 않는다. 실제 받은 원본과 정규화된 파서 입력을 구분하고 재파싱·백업·공유 계약을 함께 검증한다.
3. 미확보 필드는 빈 문자열/null로 덮지 않는다. 추가 조회로 확정하거나 해당 건을 포털 경로로 보낸다. 추가 조회·fallback 비율을 포함해 전체 처리량을 측정한다.
4. 초기 수집·증분·알림 단건·재구축에서 같은 필드 의미와 완료 기준을 사용한다. 속도 측정은 신규/완료/취하/보완 중·완료 및 모든 신고 분류를 포함한다.
5. 앱용 API도 자체 429·인증 실패에 정상적으로 대기/중단한다. UA·IP·계정 회전이나 다른 경로를 순환하는 제한 회피로 구현하지 않는다.

예상 이득의 핵심은 앱용 API의 짧은 단건 조회 시간이다. 전체 동기화의 배속은 원본 필드 보완과 저장·사진·공유까지 포함해 따로 검증해야 한다.
