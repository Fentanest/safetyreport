# 챌린지 비교기 v3 (O9)

앱은 실제 상세 응답에서 꺼낸 원값 internal_id(C_NO/cNo), report_number(STTEMNT_NO/sttemntNo), 보조 first_reported_at, extractor_version, source를 보낸다. values_from_response=true는 출처 주장이지 서버가 확인한 사실이 아니다. 요청 ID/목록으로 덮어쓰거나 보충한 값을 전송하지 않는다. 앱은 정규화하지 않는다. 필드 결측은 null이며 판정 불가다.

서버만 JSON 정상 해독 이후 NFKC, CRLF/LF, 실제 및 escaped newline, 공백을 정리하고 필드 문법을 검사한다. ID는 숫자 및 ASCII 영숫자/밑줄/하이픈만, 신고번호는 SPP-숫자-숫자 구성을 보존한다. 선행 0·하이픈 위치·번호 자릿수는 지우지 않는다. 부분 필드 일치만으로 passed를 확정하지 않는다. 모르는 형식·보완 관계는 inconclusive다. 보조 날짜 단독 불일치는 identity_mismatch가 아니다.

본문·제목·답변·차량·주소·좌표·발생시각·기관·담당자·처분·금액·첨부·별점은 비교하지 않는다. baseline tuple과 비교기 버전은 발급 당시 고정한다. 로그인 만료/404·410/이관·취하/개인 네트워크 오류는 typed outcome으로 보내며 문자열 전체 검색으로 mismatch를 만들지 않는다. 판정은 모든 대상 결과 합성 후 한 번만 반영한다. 실제 golden corpus 승인은 사용자 대기이고 합성 시험과 구분한다.
