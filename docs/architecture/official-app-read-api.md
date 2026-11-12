# 공식 앱용 읽기 API 전환 조건

목록은 포털 API를 유지하고 상세는 공식 앱용 API를 우선 사용한다(미출시, 2026-10-25 기준 작업 트리).
모바일 `safepeople_api_service.dart`가 읽기를 수행하고 `safepeople_adapter.dart`가 기존 파서 입력으로 정규화한다.
요청 식별정보(UA·head·헤더·쿠키·토큰·버전 표식)는 공식 앱과 같다 — `safepeople_client_identity.dart`,
[official-app-request-identity-and-session.md](official-app-request-identity-and-session.md). 앱용 요청 간격은 0.5초다(2026-10-25 사용자 결정, 1초에서 되돌림).
PC 레포는 배포하지 않으므로 반영하지 않는다(모바일 일원화, [계획](../plans/2026-10-24-mobile-unification-plan.md)).
커뮤니티 지도 파서는 `source_api`로 앱용 원본을 구분한다(파서 레포 `parse_report.py`).
포털 상세로 보강하는 경우는 기관코드를 못 정함(아래 기관코드 순서 1~4 모두 실패), 신호 불일치·형식 미확인뿐이다.
진행 중 보완(C_NOW 0·답변 없음·미완료)은 2026-10-25 사용자 결정으로 포털로 가지 않는다: 앱용 응답에 없는 보완 기한 종료 여부(`SPLMNT_FNSH_YN`)는
null 로 두고, 파서는 이를 기한과 관계없이 '보완요청'으로 본다(커뮤니티 지도는 완료 신고만 받으므로 지도에는 영향 없음).
앱용 **호출 실패**(네트워크·서버 오류·로그인 불가)는 포털로 돌리지 않는다(2026-10-25 사용자 결정): 1·3·10초 뒤 재시도하고, 그래도 안 되면
일시 오류(`OfficialNetworkException` 등)로 동기화를 멈춘다. 429·401·403·소유권 거부도 포털로 우회하지 않는다.
이 문서는 로컬 `kr.go.safepeople-328` 소스와 현재 구현의 계약·제한을 설명한다. 속도·실계정 비교 결과는 `CHANGELOG.md`에 기록한다.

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
| `api/sys/insttSub1`, `api/sys/insttSub2` | 각각 `{pcd1}`, `{pcd1, pcd2}`로 중분류·소분류 조회 | `js/common/popupManager.js`의 기관 선택 팝업; 작업서에 확인된 계약 |
| `api/sys/insttSub3` | `{rNum, rCnt:10, pcd1, pcd2, pcd3, srchK}` → `subList`, `rowEnd` | 같은 팝업; 빈 분류 + 말단명 검색 후 전체 이름 대조 결과는 아래 표 참조 |

계층 기관 검색은 조사 대상이며 제품 수집 경로에 연결하지 않았다. `commCd`는 자격 발급 호출이므로 반복하지 않는다.
회원 로그인 응답에는 `insttList`가 없었다. `commCd`는 호출하지 않았다. 빈 `pcd1/2/3`으로 `insttSub3` 검색이 가능하다.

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

기관코드를 정하는 순서(2026-10-24 사용자 결정 반영):
1. 앱 응답의 코드(`cManageOrg`) — 출처 `native`.
2. 같은 신고의 기존 원문 답변이 일치하면 그 코드. 상세 JSON이 없는 구 DB는 종결된 단일 답변의 기관·담당자·답변일·처리내용·처리상태가 일치할 때 — 출처 `stored_answer`.
3. 기관 이름 검색: `api/sys/insttSub3`를 말단 기관명으로 끝까지(쪽당 10건, 최대 60쪽) 읽어 `fullNm`이 답변의 기관 전체명과 **정확히 하나** 일치하면 그 `cd` — 출처 `instt_search`.
   결과는 기관 전체명별로 앱 내부 저장소(`AppPrefsKeys.nativeAgencyCodeCache`)에 180일 보관하고, 못 찾음은 7일 뒤 다시 검색한다. 신고 DB 표는 바꾸지 않는다.
4. 그래도 없거나(후보 0·2개 이상·끝까지 못 읽음) 기관명이 없으면 `native_agency_code_unverified`로 그 신고만 포털 보강한다. 이 판정은 차량·보완 추가 조회 전에 한다.
   이름 검색이 실패하는 주된 이유는 기관 개편이다(2026-10-25 실측 11곳): 신고에는 답변 당시 기관명·코드가 남고 공식 목록은 현재 이름만 준다
   (예: 김포경찰서 교통과 → 현재 목록은 경비교통과, 전라남도경찰청 → 전남경찰청). 비슷한 이름으로 맞추면 다른 부서 코드가 붙으므로 맞추지 않는다.
   첫 동기화에서 포털로 보강한 신고는 다음 동기화부터 2번(`stored_answer`)으로 앱용 조회가 된다.
   **포털 답변에서 배운 코드(2026-10-25 사용자 결정)**: 이름 검색으로 못 찾아 포털로 받은 신고의 답변에서 `C_MANAGE_ORG_NAME`→`C_MANAGE_ORG` 를
   `AppPrefsKeys.nativeAgencyLearnedCodes` 에 남긴다. 같은 옛 기관명의 **다른** 신고는 이 코드로 앱용 조회를 한다(출처 `portal_answer`) —
   옛 기관 신고가 500건이어도 포털은 처음 한 번만 간다. 같은 이름에 다른 코드가 한 번이라도 보이면 그 이름은 `conflict` 로 표시하고 다시 포털로 보강한다.
   (예전의 "다른 신고에서 기관명→코드를 가져오지 않는다(나)" 결정을 이 조건으로 바꿨다.)
출처는 앱용 원본의 `compatibility.agency_code_sources`(답변 순서)에 남는다. 검색 결과의 첫 행이나 상위기관 코드(`bestInsttCode`/`sehighInsttCode`)로 대체하지 않는다.
같은 사용자 DB의 다른 신고에서 기관명→코드를 가져오는 방안(나)은 처음에 채택하지 않았으나, 2026-10-25 포털 답변에서 배운 코드에 한해 쓰기로 바꿨다(위 4번 아래).
기존 `agency_registry`가 이름으로 계산하는 현행 통계 코드(`code_derived`)와 신고 답변 원문 `C_MANAGE_ORG`를 혼동하지 않는다.

기관 선택 API는 전체 이름 검색과 말단 이름 검색의 결과가 다르다. 전체 이름으로 검색한 20개 중 원문 코드가 나온 것은
1개(서울특별시)였지만, 말단명 검색의 모든 페이지를 읽은 뒤 `fullNm`을 정확 대조하면 20개 모두 유일한 전체 이름과 원문 코드가 일치했다.
이는 `/tmp/sr-read-20261024/probe-safe.jsonl`에 보존된 실측의 재사용이며, 이번에 20개 전부를 다시 조회한 결과가 아니다.
최초 3개 기관은 본인 목록에서 다시 선정해 두 API를 재조회했다. 요청 body에는 아래 업무 필드 외에
`langType: K`, `capabilityClientVersion: nis-auth-capability-t2-v1`, `jwtClientVersion: jwt-attach-d8a-v3`가 들어간다(인증값 제외).

- `singoAgencySearchList`: `{keyword: 기관 전체명, singoExpsrAt: Y}`.
- `insttSub3`: `{rNum: 1, rCnt: 10, pcd1: "", pcd2: "", pcd3: "", srchK: 기관 전체명}`.
- 경기도 부천시 복지국 장애인복지과 / 포털 `3860790`: 전자 `resCd=0,resCnt=0,rowEnd 없음`, 후자 `resCd=1,resCnt/rowEnd 없음`, 추출 후보 모두 0.
- 서울특별시 강서구 안전교통국 주차관리과 / 포털 `3150214`: 전자 `resCd=0,resCnt=0,rowEnd 없음`, 후자 `resCd=1,resCnt/rowEnd 없음`, 추출 후보 모두 0.
- 서울특별시 / 포털 `6110000`: 전자 `resCd=0,resCnt=29,rowEnd 없음`, `INSTT_CODE=6110000,LOWEST_INSTT_NM=서울특별시` 포함.
  후자 `resCd=0,resCnt=10,rowEnd=0`, `cd=6110000,fullNm=서울특별시` 포함(첫 후보는 다른 코드 `1810001`, 경찰청 서울특별시경찰청).

후보 0은 허용 키만 추출한 진단 결과다. 빈 목록 키가 원응답에 실제 있었는지까지 보존한 원문 JSON으로 제시하지 않는다.
`resCnt`는 전체 동일명 후보 수와 같지 않다. 아래 후보 수는 말단명 검색의 모든 페이지를 합친 수다.

| 기관 전체명 | 포털 코드 = 검색 cd | 말단명 후보 수 | 페이지 수 |
|---|---|---:|---:|
| 경기도 부천시 복지국 장애인복지과 | 3860790 | 76 | 8 |
| 서울특별시 강서구 안전교통국 주차관리과 | 3150214 | 24 | 3 |
| 서울특별시 | 6110000 | 162 | 17 |
| 경기도 부천시 교통국 대중교통과 | 3860808 | 32 | 4 |
| 경찰청 서울특별시경찰청 서울영등포경찰서 | 1810033 | 1 | 1 |
| 경찰청 서울특별시경찰청 서울강서경찰서 경비교통과 | 1814605 | 44 | 5 |
| 경기도 부천시 교통국 주차지도과 | 3860810 | 1 | 1 |
| 경찰청 경기도남부경찰청 부천원미경찰서 | 1811016 | 1 | 1 |
| 경기도 부천소방서 재난대응과 | 6412491 | 141 | 15 |
| 경기도 부천시 교통국 차량등록과 | 3860811 | 15 | 2 |
| 서울특별시 강서구 미래경제국 기후환경과 | 3150254 | 36 | 4 |
| 경기도 부천시 원미구 도시미관과 | 3871009 | 9 | 1 |
| 서울특별시 영등포구 생활환경국 환경과 | 3180221 | 223 | 23 |
| 인천광역시 남동구 환경교통국 자동차관리과 | 3530221 | 13 | 2 |
| 서울특별시 강서구 안전교통국 교통행정과 | 3150213 | 91 | 10 |
| 서울특별시 구로구 안전교통국 자동차관리과 | 3160283 | 13 | 2 |
| 경찰청 경기도남부경찰청 부천소사경찰서 | 1811015 | 1 | 1 |
| 경찰청 경기도남부경찰청 부천오정경찰서 | 1811017 | 1 | 1 |
| 경찰청 인천광역시경찰청 인천계양경찰서 | 1811633 | 1 | 1 |
| 경찰청 부산광역시경찰청 부산수영경찰서 | 1814851 | 1 | 1 |

표의 20개 모두 정확한 `fullNm` 후보 1개, `cd` 원문 일치, 상위기관 코드만 반환된 경우 0개였다.
서로 다른 지역의 같은 말단 이름 후보는 최대 223개이므로 첫 행이나 `nm`만 보고 선택할 수 없다.
`bestInsttCode`/`sehighInsttCode`는 별도의 상위기관 코드이며 답변 기관의 `cd`와 바꿔 쓸 수 없다.
국토부 계열 답변은 본인 목록과 대조 가능한 제공 DB에서 확보하지 못했다. 별도 공개 검색은
`srchK=국토교통부` → `resCd=0,resCnt=1,rowEnd=1,cd=1613000,fullNm=국토교통부`였지만 포털 답변 대조 표본에는 포함하지 않는다.
따라서 요구한 경찰·지자체·국토부 혼합 표본은 미완료다.

이송/연계 페이지는 본인 신고 1건으로 각각 1회 조회했다. `transferRecord.jsp` 2,182자,
`CncTrnfHstrListPopup.jsp` 2,343자 응답에서 알려진 포털 기관코드·기관코드 키·table을 찾지 못했다.
인증된 실제 이력이 표시됐다는 보장은 없으며 코드가 모든 이력에서 없다는 결론도 아니다. 파싱 구현은 하지 않았다.

기관코드 정책 선택지(2026-10-25 기록 — (가)+(다)를 채택해 구현).

| 선택지 | 근거 | 제한 / 포털 보강률 |
|---|---|---|
| (가) 검색 전체명이 유일하게 일치할 때 사용 | 보존 표본 20/20 정확 일치, 오류 0 | 국토부·개편·과거 코드 미검증, 검색 추가 비용 있음. 실제 증분 비율 미측정 |
| (나) 같은 사용자 DB의 다른 신고에서 유일한 기관명→코드 재사용 | 본인 제공 DB 사본 3,125행 중 이름·코드 보유 2,910행, 132기관명, 충돌 0. 같은 신고를 제외해도 근거가 남는 행 2,862개 | 과거 사본의 오프라인 대조이며 새 답변 실측 비율이 아님. 원문성·개편 검증 및 사용자 결정 필요 |
| (다) 현재 포털 보강 유지 | 새 답변에 원문 코드가 없고 같은 신고의 동일 답변 근거도 없으면 포털 | 해당 조건의 답변은 100% 보강. 혼합 50건 이상 작업의 비율·시간은 429 중단으로 NOT_RUN |

공식 조회는 보완 필드 대조 도중 HTTP 429로 중단했다. 후속 API 전환·재시도 없이 종료했으며, 보완 집계와 속도 측정은 완료하지 못했다.

## 보완의 필드별 조회 경로

### 2026-11-12 사용자 결정: 제출 여부는 공식 앱의 요약 기준

앱용 원본의 보완 제출 여부는 **요약 `singoList.splmntCmptnYn` 기준(공식 앱과 같음, 2026-11-12 사용자 결정)** 이다. 요약 값이 있으면 그 값이 기준이며, 요약을 얻을 수 없는 옛 raw/호출은 전용 상세의 명시 Y/N을 읽는다. 둘 다 없으면 기존 앱용 보완 중 규칙을 쓴다. 한 추출 함수가 요약 Y/N/null을 읽어 파서·마지막 회차 요약에 이름 있는 입력으로 전달한다. 맵 사본을 만들어 값을 채우거나 저장·전송 raw/result를 덮어쓰지 않는다. 요약 없는 옛 앱용 raw에서 상세가 Y면 제출 완료, N이면 보완 중이며 둘 다 없으면 요청이 진행 중이고 답변이 없을 때 보완 중으로 본다.

수집과 판정은 역할이 다르다. 이 작업은 틀린 판정 원천을 고치며 기존 fresh 수집 계약을 바꾸지 않는다.

|층|값이 없는 경우와 처리|이유|
|---|---|---|
|수집(fresh API)|상세가 명시 N/Y인데 요약 완료값이 없어 기존 완전성 검증에 걸리면 native_snapshot_changed로 포털에서 보강|그 자리에서는 더 나은 원천을 다시 얻을 수 있다. 실제 보완 표본104건에 요약 누락0건. 기존 missing supplement completion flag requires portal 사례/fixture/기대값 유지|
|판정(옛 raw 재파싱·직접 호출)|요약 값 우선 → 없으면 상세 명시 Y/N → 둘 다 없으면 기존 앱용 보완 중|판정 함수는 네트워크 재조회의 자리가 아니므로 이미 보관된 명시값을 보존해 읽는다. 맵을 고치거나 사본을 채우지 않음|
|일관성 검사|두 값이 모두 있고 서로 다르면 거절|어느 값도 덮어쓰지 않고 기존 native_snapshot_changed를 유지|
|포털·PC 판정|기존 FNSH_YN=N AND CMPTN_YN=N 규칙|앱용 요약 입력의 부재를 포털 규칙 변경으로 섞지 않음|

위 수집 표는 기존 거절 조건을 설명한 것이며, 양쪽이 null인 기존 허용 형식까지 새로 강제 포털 전환하는 변경은 하지 않는다.

기존 차수 대조와 명시 값 충돌 거절은 유지한다. 상세가 N/Y를 명시했는데 요약과 다르면 native_snapshot_changed다. 앱용에 기한 종료 여부가 없어서 기한과 관계없이 본다는2026-10-25 결정은 유지한다. 아래 null 보존 기록은 **저장 원본**의 기록이며 판정 시 전용 null을 기준으로 삼는다는 뜻은 아니다.

로컬 백업의 실제 앱용 보완 원본104건을 읽기만으로 집계했다: 상세N/요약N42건, 상세Y/요약Y12건, 상세null/요약Y50건. 전용 상세가 값을 주는 실제 사례도 있다. 세 차수는104건 모두 존재·일치했고 전용 FNSH_YN은104건 모두 없었다. 회차 완료시각은62건이12자리 문자열·42건null, 회차 fnshDt는104건 모두null이었다. 합성fixture와 실제 응답 건수는 섞지 않는다.

포털의 두 ‘칸’은 화면이 아니라 JSON 플래그 두 개다. CMPTN_YN은 사용자 제출 완료로 기존 PC 파서가 명시한다. FNSH_YN은2026-10-24 작업서에 ‘기한 종료일 가능성’으로 기록된 뒤 기한 종료 여부로 해석해 왔지만, 이번 로컬 포털13건에는 보완 이력이 없어 그 정확한 서버 의미를 재실측하지 못했다. 기관의 보완 처리 완료를 뜻한다고 확정할 근거도 없다. 앱용 제출 판정은 이 미확인 필드 의미에 의존하지 않는다.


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
| 완료·미응답 | 요약 `singoList.splmntCmptnYn`(제출 여부), 신고의 `cNow/cNowStat`, 이력의 보완 가능 기간 | `SPLMNT_FNSH_YN`은 확인한 두 앱용 응답에 없다. N 완료 플래그만으로 미응답이라고 판단하면 취하 신고를 잘못 표시한다<br>답변까지 난 신고는 전용 조회의 `SPLMNT_CMPTN_YN`이 JSON null 로 오기도 한다(2026-10-25 실측 10건, 포털 원문도 같은 null, 신고의 `splmntCmptnYn`은 Y). 전용 null은 raw에 그대로 보존하되 제출 여부 판정에는 요약을 직접 읽는다(2026-11-12 사용자 결정). 읽기 우선순위로 얻은 값이 N/미상인 진행·답변 없음은 기한과 관계없이 보완 중으로 보고 이 이유로 포털에 가지 않는다(2026-10-25 정책 유지) |

현재 구현은 사용자 지시에 따라 분 단위 보완 시각을 허용하고 기존 epoch-ms 입력 형식으로 변환한다.
초·밀리초 정밀도 부족만으로 포털 보강하지 않으며, 원래 포털 시각과 완전히 같은 정밀도라고 주장하지 않는다.
`SPLMNT_FNSH_YN`은 raw에서 null로 유지한다. 최신 요약의 제출 여부 N/null이고 `C_NOW==0`이며 답변이 없으면
기한과 관계없이 보완 중으로 판정하며, 이 판정 자체 때문에 포털 보강하지 않는다(2026-10-25 결정). 상세의 `cNow`·보완 이력·완료 플래그로
확정할 수 있으면 차량/보완 추가 조회 전에 보강한다. `cNowStat` 표시 그룹으로 원값을 대체하지 않는다.
`0.0` 등 원값의 숫자 해석도 기존 파서와 맞춘다. 상세와 차량의 원상태, 상세와 전용 조회의 완료 플래그,
최신 보완 차수가 다르면 `native_snapshot_changed`로 포털 보강한다. 답변 기관코드·첨부 등 다른 호환성 조건은 별개다.

합성 계약은 C_NOW 10~19 + 답변 + 미완료, 이송/취하 + 미완료, 진행 + 답변 + 미완료의
포털 입력과 앱 정규화 입력을 각각 `parseJsonToReport`로 파싱하고 격리 SQLite의 `reports`·`report_raw` 모든 열을 비교한다.
수집 시각만 동일하게 맞추며, 포털 `SPLMNT_FNSH_YN=N/Y/null` 각각을 대조한다. 출처가 다른 원본 envelope의 바이트 동등성을 뜻하지 않는다.
진행 + 답변 없음 + 미완료는 포털 분기 계약으로 검증한다. 활성 보완 실측 없음(429로 조사 중단, 계정에 없다고 확정한 뜻 아님).
기한 만료·실제 다회차 및 필드별 값 형태 최종 집계는 미완료다. 이전 4건에서 이력 시작/마감일이 null이었다는 관측만 재사용 가능하다.
`보완_완료일시`의 기존 `SPLMNT_FNSH_DT` 해석은 유지하며, `SPLMNT_CMPTN_DT`로 바꾸지 않는다.

## 상세 동영상의 일시적인 파일 토큰

공식 상세 화면 `M_MY_01_S0002.js`는 원본 `urlRfilesArr`/`tokens`, 답변의
`cManageFileArr`/`cManageFileTokens`, `cResultFileArr`/`cResultFileTokens`,
`cResultFile2Arr`/`cResultFile2Tokens`, 보완의 `splmntUrlRfilesArr`/`splmntTokens`를 짝지어
동영상에 파일 단위 쿼리 토큰을 붙인다. 회원 인증 토큰과는 다른 값이다.

상세 시트의 영상이 실제로 불러오기를 시작할 때 `SafepeopleVideoSession`이 기존 앱용 `_read` 관문으로
`mySingoDetail`만 읽는다. 차량·기관·보완 전용 조회나 원본 저장을 실행하지 않는다. 정제 전 응답에서 위 첨부 묶음만
추출하고 응답 원문은 보관하지 않는다. 한 시트의 동시·순차 영상과 외부 앱 다운로드가 같은 조회 결과를 공유한다.
캐시는 시트를 닫거나 신고 ID가 바뀌면 폐기하며, 자격의 계정·epoch·generation 경계도 매번 확인한다.

- `nativeAttachmentIndices`는 저장용 정규화와 같은 이름→주소 1:1 규칙(마지막 경로 조각 우선, 유일한 포함 일치만 허용)을 쓴다.
  토큰은 이름 배열 순서가 아니라 **주소 배열 인덱스**로 고른다. 빈 토큰 슬롯은 제거하지 않는다.
- 요청할 저장 주소 전체가 정확히 일치할 때만 URL 인코딩한 토큰을 붙인다. 잘못된 짝·없는 토큰·여러 묶음의 중복 주소는
  토큰 없이 기존 주소를 사용한다. 다른 호스트·포털·Client 주소 및 사진에는 이 조회를 적용하지 않는다.
- 플레이어와 '다른 앱으로 열기' 모두 같은 resolver와 기존 앱용 쿠키·UA 헤더를 쓴다.
  원래 Report·위젯 키·표시 파일명에는 토큰 주소를 대입하지 않는다. 네트워크 예외 원문도 화면에 내보내지 않는다.
- 상세 조회 실패는 시트에서 공유하고 자동 반복하지 않는다. 재시도는 토큰을 새로 받는다. 429는 관문의 Retry-After를
  유지하고 즉시 실패 표시하며, 이후 명시적 재시도도 그 대기 시간을 따른다. 기존 401 처리·유한 네트워크 재시도는 유지한다.
- `sanitizeNative`의 token/tokens 제거 규칙은 그대로다. 파일 토큰을 원본 JSON·파일 사본·신고 DB·백업/교환·커뮤니티 업로드·로그에
  저장하지 않는다. 로컬 다운로드 캐시에는 콘텐츠와 해시 기반 메타데이터만 남기며 주소 원문은 기록하지 않는다.
- 기존 스크롤 idle 대기·한 번에 한 영상 초기화·자리표시 탭 즉시 로딩·keep-alive는 유지한다.

## 제품 전환 시 지켜야 할 경계

1. 현재 모바일 정제기는 앱용 신고자 키·인증/첨부 토큰을 재귀 제거한다. `source_api: safepeople-app-v1`,
   정제한 앱 응답 `native`, 정규화한 파서 입력 `result`를 구분한다. 원본 업로드의 1MiB·문자 형식 제약을 넘으면
   자르지 않고 포털 보강한다. 새 필드를 연결할 때도 개인정보 정제 계약을 확인한다.
2. 앱용 응답을 포털 원본인 것처럼 재작성하지 않는다. 출처·정규화 구분을 유지하고 재파싱·백업·공유 계약을 함께 검증한다.
3. 미확보 필드는 빈 문자열/null로 덮지 않는다. 추가 조회로 확정하거나 해당 건을 포털 경로로 보낸다. 추가 조회·fallback 비율을 포함해 전체 처리량을 측정한다.
4. 초기 수집·증분·알림 단건·재구축에서 같은 필드 의미와 완료 기준을 사용한다. 속도 측정은 신규/완료/취하/보완 중·완료 및 모든 신고 분류를 포함한다.
5. 앱용 API도 자체 429·인증 실패에 정상적으로 대기/중단한다. 실측 작업은 작업서에 따라 첫 429에서 즉시 종료한다.
   2026-10-24 사용자 결정: 앱용 API 요청은 **공식 앱과 같은 요청 식별정보**(UA `TECH_REAL`, JSON `head`의 앱 이름·버전·appid·OS·기기 정보, 쿠키·토큰·버전 표식의 전송 방식)를 쓴다
   ([official-app-request-identity-and-session.md](official-app-request-identity-and-session.md), 계획 [2026-10-24-mobile-unification-plan.md](../plans/2026-10-24-mobile-unification-plan.md) 4-4절).
   요청마다 UA·식별값을 바꾸는 회전, IP·계정 회전, 다른 경로 순환으로 제한을 피하지 않는다. 429에는 기다리거나 멈춘다.

예상 이득의 핵심은 앱용 API의 짧은 단건 조회 시간이다. 전체 동기화의 배속은 원본 필드 보완과 저장·사진·공유까지 포함해 따로 검증해야 한다.


## 기기 밖으로 나가는 경로와 호환성 경계

| 경로 | 모바일 코드 / 전달 내용 | 받는 쪽이 앱용 형식을 모를 때 |
|---|---|---|
| 원본 1회 전송 | `raw_backfill_runtime.dart:prepare` → `captureAndSaveDetail` → 원본 이벤트 → uploader | `source_api/native/result`를 포함한 원본이 community-ingest-v2로 나갈 수 있다. 거절·재처리 실패 또는 포털 원문으로 오인할 위험 |
| 동기화·재구축·재공유의 커뮤니티 업로드 | `raw_capture_source.dart`, `raw_ingest.dart:rawSnapshot`, `community_uploader.dart:_event/_envelope` | v2 수신 가능/동의만 확인하며 `safepeople-app-v1` 지원 협상은 없다. 정규화 result는 있지만 수신 파서·정제·검증의 호환성은 미검증 |
| DB 백업 / PC로 옮길 파일 | 설정 `_backupDb` → `LocalDbService.exportBackup`, `DbExportLocation.publish` | 모바일 SQLite 전체와 `report_detail_raw` BLOB을 운반한다. 별도 PC 형식으로 재작성하는 모바일 export는 찾지 못했다. PC의 변환기가 표를 버리거나 원본 재파싱을 오해하면 무결성 손상 |
| Standalone→Client 전환 백업 | 설정의 Client 모드 전환 시 로컬 백업 | 자동 PC 전송은 없지만 백업을 PC에 가져가는 순간 동일한 호환성 경계 적용 |
| 원본 JSON 공유·복사 / 공개 문서 디렉터리 | `RawDetailViewScreen` 복사·`sharePrettyRawJson`, `writeRawDetailFile` | 전체 envelope 전달. JSON 뷰어는 표시 가능하지만 기존 포털 전용 처리기는 native 필드·출처를 오해할 수 있음 |
| Client 직접 앱용 읽기 | `nativeCredentials`/`checkNativeScope`에 이미 `appMode=server` 거부 조건이 있음. 원본 1회 전송 runtime도 Standalone 조건 | 현재 코드에서 Client로 앱용 회원 조회가 시작되지는 않는다. 기존 차단을 확인한 것이며 이번에 Client 제외 처리를 추가하지 않았다. 서버에서 내려오는 기존 원본의 표시·공유는 별개 |

PC의 기존 미커밋 정제기에는 앱용 출처 분기가 있으나, 이번 PC 시험·공유 벡터 실행 대조·DB 왕복은 모두 NOT_RUN이다.
외부 수신 시스템과 구버전 호환성을 안전하다고 확정할 수 없고, 현 상태를 독립 배포 가능한 상태로 보지 않는다.
이번에는 외부 경로를 막거나 포맷을 바꾸는 코드를 추가하지 않았다.

## 코드 대조 정정

- 2026-10-25 영상 토큰 작업: 제품 전환 경계 5의 회전 허용 문구는 `PROJECT_RULES.md` 및 실제 관문과 반대여서 금지로 정정했다.
  상세 동영상은 저장된 정제 원본에서 토큰을 읽을 수 없으므로 재생 시점의 일시 조회를 사용한다.

- 2026-10-25: 지도는 포털 저장 사본 대신 앱이 주는 다음·카카오 원래 주소를 쓴다(`http://map2.daum.net` 포함). 첨부 확장자로 거절하지 않는다(`.mkv` 등).

| 이전 문서 표현 | 현재 작업 트리 기준 |
|---|---|
| 앱용 API는 제품 수집 경로에 미연결 | 미커밋 구현에서 상세는 앱용 우선, 목록은 포털 유지 |
| 포털 신고자 키 5개만 제거 | 앱용 출처에는 재귀 정제를 적용하고 원본·파서 입력을 구분 |
| 보완 시각 정밀도 부족이면 포털 보강 | 분 단위를 허용하며 초·밀리초 부족 자체는 보강 사유가 아님 |
| 검증된 기관명 매핑 재사용 가능 | 2026-10-25: 같은 신고의 동일 답변 근거 → 기관 이름 검색(전체명 유일 일치) 순. 다른 신고의 기관명 매핑은 채택하지 않음 |
| 미완료 보완은 취하/이송만 앱용 처리 | 보완 자체의 보강 조건은 진행(C_NOW=0) + 답변 없음 + 최신 미완료로 축소. 신호 불일치는 별도 보강 |
