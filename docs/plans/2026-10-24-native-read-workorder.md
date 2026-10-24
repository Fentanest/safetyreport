# 작업서 — 앱용 읽기 API 전환 재개 (보완 판정·기관코드)

> 2026-10-25: 이후 결정은 [2026-10-24-mobile-unification-plan.md](2026-10-24-mobile-unification-plan.md)에 모았다. 구현은 그 계획을 따르며, 이 작업서와 다르면 계획이 우선한다.


작성 2026-10-24, Opus(총괄). 대상: Codex. 이전 중단 기록은 `CHANGELOG.md` 맨 위
"사용자 요청으로 작업 중단: 앱용 API 전환 작업 인계" 절이다. 먼저 그 절과
`docs/architecture/official-app-read-api.md`를 읽는다.

## 0. 작업 범위와 상태

- **2026-10-24 사용자 결정: PC 앱 레포(`~/projects/safetyreport`, 문서상 "서버")는 이번 작업에서 뺀다. 모바일 레포만 한다.**
  PC 레포의 기존 미커밋 변경(`safepeople_client.py`, `crawldetail_api.py` 등)은 읽기만 가능하고 수정·되돌리기·시험 실행을 하지 않는다. 처리는 사용자가 따로 정한다.
  Client 모드를 앱용 경로에서 제외하는 처리도 사용자가 별도 지시로 준다 — 이번에 구현하지 않는다.
- 이 작업서의 "양쪽 레포", "서버 파서/대응부", "Python" 표현은 모두 모바일 쪽만 해당한다.
- 모바일 `fix/official-rate-limit` 작업 트리에 미커밋 구현이 있다. 그대로 이어서 고친다(새로 만들지 않는다).
- 중단된 직전 실행이 `/tmp/sr-read-20261024/`에 기관 17개 조회 결과를 남겼고 `docs/architecture/official-app-read-api.md`를 일부 고쳤다. 내용을 검토해 재사용한다.
- 이 작업서의 목표: (1) 사용자 마지막 질문에 답할 실측 증거, (2) 보완 판정의 과잉 포털 보강 축소,
  (3) 기관코드 확보 경로 조사, (4) 고정 트리 최종 검증. **기관코드를 새로 추론해 채우는 구현은 사용자 결정 전 금지**(3절).

## 1. Opus 검토 결과 — 근거와 함께

### 1-1. 보완 판정: 공식 앱의 규칙이 소스에 있다
- `M_MY_01_S0002.js`의 `biz.cNowStatus`(약 753~797행): `cNowStat=='1'`(진행중)이고
  `singoList.splmntCmptnYn=='N'`이면 **보완요청**, 아니면 `disconDmndStts` `'0'`=취하요청, `'1'`=취하불가, 그 밖은 진행중.
  `cNowStat` `'0'`=답변완료, `'2'`=취하. 보완하기 버튼(약 865~880행)도 진행중 + `splmntCmptnYn=='N'`일 때만 보인다.
- 앱 클라이언트에는 보완 기한·마감 판정 코드가 없다(`M_REP_01_S0004.js`, locale 확인). 기한 만료 판정은 서버가 `singoList.splmntCmptnYn`에 반영하는지로만 알 수 있다 — **미검증**.
- 우리 파서의 보완 미응답 판정(`lib/services/standalone_parser.dart` 약 303행, 서버 동일):
  `SPLMNT_DMND_NO>0 && SPLMNT_FNSH_YN=='N' && SPLMNT_CMPTN_YN=='N' && answers 비어 있음 && C_NOW==0`.
  즉 `SPLMNT_FNSH_YN`은 **C_NOW==0이고 답변이 없을 때만** 결과에 영향을 준다. 요약(`_summarizeLastSupplementFromJson`)도
  `closedState`(처리상태 ≠ 보완요청)면 열린 회차로 보지 않는다.
- 현재 어댑터(`lib/services/safepeople_adapter.dart` 469행, 서버 대응부 동일)는
  `SPLMNT_CMPTN_YN != 'Y' && C_NOW ∉ {20,30}`이면 포털로 보낸다. 답변이 있거나 C_NOW가 10~19인 미완료 보완까지 포털로 보내므로 **필요 이상으로 넓다**.
  사용자가 지적한 "보완요청이어도 취하면 그냥 취하"는 이미 맞게 처리되지만, 같은 논리로 답변완료·이송 등 종결 건도 앱용으로 처리 가능하다.
- 결론: 포털 보강이 실제로 필요한 경우는 **C_NOW==0, 답변 없음, 최신 회차 미완료(N)** 하나뿐이다(기한 만료 여부 = `SPLMNT_FNSH_YN` 미확보).

### 1-2. 보완 완료 시각 열의 기존 의미 의심 (이번 작업에서 고치지 않는다)
- 파서는 `보완_완료일시`를 `SPLMNT_FNSH_DT`에서 만든다(`standalone_parser.dart` 약 655행). `SPLMNT_CMPTN_DT`가 아니다.
- 통합 사본(`~/.cache/safetyreport/test-corpora/native-app-20261024/corpus.db`)의 두 모바일 DB에서
  `보완횟수>0`인 82행 모두 `보완_완료일시`가 비어 있고 `보완_미응답`은 전부 N이다(최대 회차 2).
  `SPLMNT_FNSH_DT`/`SPLMNT_FNSH_YN`은 "완료"가 아니라 "기한 종료"일 가능성이 있다. 기존 동작이므로 **수정하지 말고**,
  포털 실응답에서 `SPLMNT_FNSH_DT`·`SPLMNT_FNSH_YN`·`SPLMNT_CMPTN_DT`의 값 형태(null/값, 회차별)를 집계해 보고만 한다.
- 어댑터는 이력의 `splmntFnshDt`를 `SPLMNT_FNSH_DT`로 옮긴다. 포털 값과 같은지(둘 다 null인지)를 실사례로 확인한다.

### 1-3. 기관코드: 조사하지 않은 계층 기관 검색 API가 있다
- 지금까지 시도한 것은 `api/singo/singoAgencySearchList`(신고 화면 기관 선택)뿐이다.
- `js/common/popupManager.js` 약 2716~2860행의 기관 선택 팝업(`CONSTANT.POPUP_ORGANIZATION`, 사용처 `M_REP_01_S0002.js`,
  `M_REP_05_S0005.js`, `M_REP_06_S0005.js`, `M_MEM_01_S0005.js`)은 다른 API를 쓴다:
  - `api/sys/insttSub1` `{pcd1}` → `subList[{nm, cd}]`(중분류), `api/sys/insttSub2` `{pcd1, pcd2}` → 소분류,
  - `api/sys/insttSub3` `{rNum, rCnt:10, pcd1, pcd2, pcd3, srchK}` → `subList[{cd, fullNm, sehighInsttCode, bestInsttCode, …}]`, `rowEnd`.
  - 대분류 목록은 `api/sys/commCd` 응답의 `insttList[{nm, cd}]`다. **`commCd`는 cId/cPass를 보내는 자격 발급(ISSUING) 호출**이다
    (`common_api.js` 약 6085행). 로그인과 별도로 반복 호출하지 말고, 이미 받은 로그인 계열 응답에 `insttList`가 있는지 먼저 확인한다.
    `pcd1`을 빈 값(전체)으로 둔 `insttSub3` 검색이 되는지도 확인한다.
- `cd`/`bestInsttCode`/`sehighInsttCode`가 포털 `C_MANAGE_ORG`(7자리 행정표준기관코드, `lib/services/agency_registry.dart`)와 같은 체계인지가 핵심이다.
- 이송·연계 이력 `transferRecord.jsp`·`CncTrnfHstrListPopup.jsp`(`M_CNCTRN_HIST.js`)는 HTML 페이지다. 기관코드가 들어 있는지 1~2건만 확인한다(파싱 구현은 하지 않는다).

### 1-4. 속도 측정의 대표성
- "10건 9.55초, 포털 0건"은 기존 원문 코드가 있는 신고로 잰 값이다. 증분 동기화에서 실제로 바뀌는 것은 **새 답변**이고,
  새 답변은 현재 정책상 전부 포털 보강이다. 따라서 실제 증분 이득은 측정되지 않았다. 새 답변 비율을 포함한 측정이 필요하다.
- 기관코드가 없어 포털로 가는 건은 앱용 상세 1회 + 포털 상세 1회를 쓴다(조기 판정은 이미 되어 있음, `safepeople_api_service.dart` `_fetchScoped`).

## 2. 할 일 (순서대로)

1. **사용자 마지막 질문 답변 자료.** 처음 조사한 3개 처리기관(일치 1, 불일치 2)을 같은 선정 조건으로 본인 계정 목록에서 다시 고른다.
   각 기관에 대해 `singoAgencySearchList`와 `insttSub3`의 실제 요청 body(인증값 제거)와 응답 발췌(`resCd`, `resCnt`, `rowEnd`, 후보의 `cd`/`INSTT_CODE`·이름)를
   보여 주고, 포털 원문 `C_MANAGE_ORG`·`C_MANAGE_ORG_NAME`과 나란히 놓는다. 기관명은 공공기관명이므로 보여도 되지만 신고 ID·본문·담당자 이름은 넣지 않는다.
   미보존 응답을 지어내지 않는다.
2. **기관코드 조사.** `insttSub3`(필요 시 `insttSub1/2`)로 처리기관 표본 **최소 20개 서로 다른 기관**(경찰·지자체 부서·국토부 계열 섞어서)을 조회해
   `C_MANAGE_ORG` 정확 일치율, 동명 후보 수, 상위기관 코드만 나오는 경우를 표로 정리한다. 요청 간격 0.5초 이상, 429면 정지.
   결과를 바탕으로 3절의 선택지별 근거를 보고한다. **이 단계에서는 제품 코드에 연결하지 않는다.**
3. **보완 판정 축소 구현(모바일).** 1-1 결론대로 포털 보강 조건을 "C_NOW==0 && 답변 없음 && 최신 회차 미완료"로 좁힌다.
   - 판정은 `vhclData.C_NOW`/`singoList.cNow` 원값과 `splmntData.SPLMNT_CMPTN_YN`, `singoList.splmntCmptnYn`을 함께 본다. 둘이 다르면 포털.
   - 앱 판정 신호로 보낼 수 있는 경우 `selectVhclSafeReport`/`selectMySafeReportSplmnt` 호출 전에 포털로 돌린다(요청 낭비 방지).
   - `SPLMNT_FNSH_YN`은 계속 null로 두되, **파싱 결과 동등성**을 증명한다: 포털 원본과 앱용 정규화 결과를 각각 모바일 `parseJsonToReport`에 넣었을 때
     DB에 쓰는 모든 열이 같아야 한다. 이 시험을 계약 벡터(`contracts/safepeople-read-vectors.json`)에 "C_NOW 10~19·답변 있음·미완료 보완", "이송 + 미완료", "취하 + 미완료", "진행 + 미완료(포털)" 사례로 추가한다.
   - 활성 보완 실사례를 본인 계정에서 찾으면 `singoList.splmntCmptnYn`/`cNowStat`/이력 필드를 포털 `SPLMNT_FNSH_YN`과 대조해 보고한다. 찾지 못하면 "활성 보완 실측 없음"으로 적는다. 다른 사용자 DB의 ID로 조회하지 않는다.
4. **1-2 확인**: 포털 실응답의 `SPLMNT_FNSH_*`·`SPLMNT_CMPTN_DT` 형태 집계와 앱 이력 대응만 보고한다. 파서는 고치지 않는다.
5. **대표성 있는 속도 측정**: 본인 계정에서 최근 답변 건(코드 미보유로 가정한 증분 상황 재현 — `previous` 근거 없이)과 미답변·완료·취하·보완 건을 섞어
   50건 이상 측정. 앱용 완료/포털 보강 비율과 사유 코드별 건수, 전체 소요를 보고한다. DB 쓰기는 격리 경로에서만.
6. **기기 밖으로 나가는 경로 조사(보고만).** 앱용 원본(`source_api: safepeople-app-v1`)이 모바일 밖으로 나가는 경로를 전부 찾아 표로 보고한다:
   원본 1회 전송·커뮤니티 업로드, PC용 DB 내보내기·백업, Client 모드에서 앱용 경로가 실행될 수 있는지 등. 각 경로에서 받는 쪽이 이 형식을 모르면 무엇이 깨지는지 적는다.
   PC 레포를 고치지 않으므로 이 경로들이 현재 안전하지 않으면 그 사실을 명확히 쓴다. 이번에 막는 코드를 넣지는 않는다(사용자가 Client 모드 처리와 함께 정한다).
7. **최종 고정 트리 검증**(소스·벡터 편집이 끝난 뒤 한 번에): `contracts/` 벡터를 읽는 모바일 시험, `flutter analyze --no-pub lib test`, Flutter 전체 회귀.
   PC 레포의 시험·Python 벡터 대조·DB 왕복 하네스(`scripts/dev/db_roundtrip_check.py`)는 이번 범위가 아니므로 NOT_RUN으로 적는다. 성능 한도를 늘리지 않는다. 기존 실패는 기준 커밋과 비교해 구분한다.
8. `docs/architecture/official-app-read-api.md`를 현재 구현·제한(보완 축소 조건, 기관코드 정책, insttSub 조사 결과, PC 미반영 상태)으로 갱신하고, 모바일 `CHANGELOG.md`에 실제로 한 일만 기록한다.
9. 커밋은 **하지 않는다.** 스테이징 후보 파일 목록만 보고한다(Opus가 검토 후 커밋).

## 3-0. 2026-10-24 사용자 결정 (착수 지시 전까지 구현하지 않는다)

- 처리기관코드: `insttSub3` 이름 검색으로 채운다. 정확한 전체명 후보가 유일하지 않거나 못 찾으면 그 건만 포털에서 가져온다.
  (실측: 말단명 검색은 기관당 최대 23쪽 — 기관명별 검색 결과 캐시와 요청량 설계가 필요하다.)
- 첨부 확장자로 앱용 처리를 거절하지 않는다(`.mkv` 등). DB에는 링크만 저장한다.
- map 레포로 올라가는 원본은 앱용 형식 그대로 보내고, 파서 레포(`Fentanest/safetyreport-community-parser`, 로컬 `~/projects/safetyreport-community-parser`)가
  `source_api`로 형식을 구분하게 한다(선택지 a).
- 포털(웹) API 처리 경로는 없애지 않는다. map 레포(community-parser)가 이미 받은 포털 원본과 사용자 DB의 포털 원본이 있으므로
  포털 원본 파싱·재파싱·백업·공유는 계속 지원하고, 앱용 원본과 함께 공존시킨다.

## 3. 사용자 결정이 필요한 것 — 구현 금지, 근거만 보고

새 답변의 `C_MANAGE_ORG`를 앱용 응답에서 얻지 못할 때:
- (가) `insttSub3` 등에서 **정확한 전체 이름이 유일하게 일치**하고 표본 대조에서 오류가 없을 때만 그 코드를 쓴다.
- (나) 같은 사용자 DB에서 포털로 받은 과거 답변의 (기관명 → 코드)가 유일하고 충돌이 없으면 재사용한다.
- (다) 현행 유지: 그 건만 포털 상세로 보강한다.
각 선택지의 표본 일치율·오류 사례·예상 포털 비율을 보고한다. 어느 쪽이든 원문 열 `처리기관코드`에 추론값을 넣는 것은 데이터 무결성 규칙(PROJECT_RULES "DB 교환·변환 무결성")과 충돌할 수 있으므로 사용자가 정한다.

## 4. 금지

- 쓰기/제출 API 일체(`update*`, `cancel*`, `singoWrite*`, `fileUpload*`, `updateFilesCopy`, SMS·OTP·푸시 등록, 회원정보 변경), 별점 API, 다른 사용자 신고 ID 조회.
- `commCd` 반복 호출, UA·IP·계정 회전 등 제한 회피, 429 시 다른 API로 우회.
- 인증정보·토큰·신고 ID·본문·담당자 이름·전화번호를 로그/파일/레포에 남기기. `.env` 출력.
- `VERSION`·서명·Gradle·Manifest·pubspec 변경, commit/push/tag/배포, 골든 갱신, 성능 한도 완화.
- PC 레포(`~/projects/safetyreport`) 파일 생성·수정·삭제·되돌리기, 그 레포의 시험·스크립트 실행(`data/` 오염 사고 재발 방지 포함).
- 미추적 `issue/`, `kr.go.safepeople-328/`, `integration_test/fixtures/`, `supabase/`, `resultstest/`, `testresults/` 수정·스테이징.

## 5. 보고 형식

1. 할 일별 상태: DONE / PARTIAL / NOT_RUN / BLOCKED와 이유.
2. 할 일 1의 요청·응답 발췌 표(사용자에게 그대로 보여 줄 수 있는 형태).
3. 기관코드 조사 표와 3절 선택지별 근거.
4. 변경 파일 목록(레포별)과 각 변경 요지, 추가한 벡터 이름.
5. 실행한 명령·종료코드·통과/실패 수, 로그 경로. 실행하지 않은 검증은 NOT_RUN.
