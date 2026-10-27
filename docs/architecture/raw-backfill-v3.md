# v3 준비 단계의 로컬 capture 경계

`capture`는 원문 준비 전에 읽은 `UploadScope`를 필수로 받는다. 프로젝트 namespace, 로컬 데이터셋, context의 계정·공식 데이터셋·동의·연결·writer epoch, source generation과 ingest status를 발급 트랜잭션에서 다시 비교한다. 바뀐 scope로 새 이벤트를 자동 귀속하거나 raw 이벤트를 v1으로 하향 전송하지 않는다. `UploadScopeChanged`는 재시도할 의도를 호출자가 보존해야 하는 중단이다.

저장 원문은 digest와 크기를 검사한다. 읽기 결과는 `ready`, `missing`, `corrupt`, `unsupported`, `unavailable`로 구분하며 compact ACK는 원문 본문이 아니다. backfill 후보를 오래된 개인 DB 처리상태 문자열로 제거하지 않고 준비 단계에서 원문을 현재 파서로 읽는다. 원문이 준비됐으면 DTO 적격성은 원문 운송을 막지 않는다. 최종 공개 적격 판정은 서버의 역할이다.

항목의 기존 `state`는 작업 커서 호환용이다. `raw_state`, `wait_state`, `server_state`, `exclusion_state`는 서로 다른 축이다. 로컬 차단·원문 부족은 hold로 남으며 기술 오류는 제외로 변환하지 않는다. `failure`에는 단계·코드·출처·재시도 여부만 보존하고 예외 전문은 넣지 않는다. `failure_counts`는 로컬 진행 marker의 집계이며 구 progress wire에 임의 필드를 추가하지 않는다. diagnostics 계약이 연결되면 이 집계를 별도 전송한다.

실행 정체성은 계정·공식 데이터셋·로컬 데이터셋·캠페인이다. 같은 계정의 grant/writer 변경은 내용 coverage를 재활용할 수 있지만 다른 계정/데이터셋의 완료를 물려받을 수 없다. 현재 v2 receipt의 `stored`는 수신 상태만 표시한다. v3 캠페인의 manifest·서버 대조 확인서 및 구 이벤트 복구는 공유 계약 확정 이후 별도로 연결해야 하며, 이 준비 단계만으로 v3 완료를 주장할 수 없다.
