# 보관·만료 정의 (2026-10-27 사용자 확정)

| 기록 | 기준 시각 | 만료 | 고지용 문장 |
|---|---|---|---|
| 점수 원장·챌린지 판정 | 성공 초기화·무변동 초기화·관찰 종료·철회/삭제·복구 완료·삭제 집행 시각 ended_at | min(ended_at + 180일, 각 기록 생성 + 1년) | 점수 원장과 챌린지 판정은 구간 종료 후 180일 보관하며 개별 기록은 최대 1년을 넘기지 않습니다. |
| 기기 키 등록 | 폐기된 키는 revoked_at, 미폐기 키는 last_used_at(미사용 등록은 created_at) | 기준 시각 + 90일 | 기기 키 등록 정보는 폐기 또는 마지막 사용 후 90일 보관합니다. 기기의 개인키는 서버로 전송하지 않습니다. |
| 업로드 세션 기록 | 서버 발급 issued_at | issued_at + 30일 | 업로드 세션 기록은 발급 후 30일 보관합니다. 업로드 권한은 별도로 1시간 후 만료됩니다. |

일은 UTC 경과시간 24시간이다. 열린 점수 구간 상태의 종료 만료는 NULL이지만, 자식 원장/판정은 생성 후 최대 1년 만료를 갖는다. 세대 종료 시 같은 트랜잭션에서 판정/원장 expires_at을 확정한다. 판정 도착 시에도 세대 expires_at을 상속한다. 키 유효 사용은 서버에서만 last_used_at을 갱신한다. 폐기 뒤 요청은 사용으로 인정하지 않고 만료를 연장하지 않는다. 세션 expires_at(권한 만료)과 purge_after(기록 삭제)를 혼동하지 않는다.

정리 작업은 만료 기준과 상태를 잠근 뒤 재확인하고 작은 배치로 삭제한다. 같은 시각에 반복해도 추가 효과가 없고 새 사용/세대 변경과 경합해 조기 삭제하지 않는다. 서비스 역할 전용 호출이다. 점수 기록 정리는 신고 원문 삭제와 독립적이며 원문 30일 제재 삭제를 실행하지 않는다. 증명 receipt는 당시 키 지문/판정/내용을 자체 보존하므로 키·세션 기록 삭제가 receipt 또는 신고를 CASCADE 삭제하지 않는다. 실행 권한과 실제 스케줄 등록은 배포 체크리스트에서 별도 확인한다.

작업 로그의 최근 14개 UTC 날짜 정책(ops 소유)과 구별한다. 법적 익명성·복구 보장을 뜻하지 않는다.

D5: 마지막 점수 가산·정정·초기화부터 180일 동안 변동이 없으면 서버 job이 inactivity_reset을 기록하고 구간을 닫은 뒤 0점 새 구간을 연다. score>=10 또는 sanctioned_at이 있는 세대는 제외하며, 관찰에도 같은 규칙이다. 개별 증거 만료는 현재 제재 상태를 해제하지 않는다. 1년은 UTC 달력 1년(윤년 포함)이며 구간 종료+180일보다 이르면 1년 상한을 먼저 적용한다. 계정 삭제는 FK에 의한 더 이른 삭제가 가능하다.

로컬 job 정의: community_v3_score_retention_daily, UTC 00:20, internal_community_v3_score_maintenance(500). pg_cron이 없으면 설치 단계에서 BLOCKED이며 스케줄 실등록·heartbeat 확인 전 지속 실행을 주장하지 않는다. 관찰 종료·성공·철회는 같은 트랜잭션의 close_score_interval primitive를 호출한다. 구간 내 최신 score/제재 상태는 접근 제어에 필요한 최소 상태로 별도 보존하며, 만료한 판정 본문/원장을 되살리지 않는다.

## D8 추가 확정 (2026-10-27)

| 기록 | 만료 기준 |
|---|---|
| v3 request ACK 및 그 안의 challenge 사본 | 서버 수신 후 30일 |
| manifest·pages·targets | 캠페인 세대 ended_at +90일. 열린 캠페인은 종료 전 유지 |
| 서버 완료 확인서 | issued_at + UTC 달력 1년 |
| content receipt | 해당 raw 행이 있는 동안, raw 삭제와 같은 트랜잭션에 FK CASCADE 삭제 |
| foreign_hold 원문 본문·개인 보충 내용 | 수신 후 30일에 제거, 논리 키·해시·receipt는 유지 |

- 본인 소유 신고 원문(ownership_state='owned', 답변 완료·처리 중·취하 백업 포함): 공유 동의를 유지하는 동안 보관하며 D8 30일·90일·1년 운영 보조 기록 정리의 대상이 아니다. 동의 철회 또는 카카오 연결 끊기·탈퇴 시 revoke_purge_batch로 전부 삭제한다.

foreign_hold의 30일 처리는 raw 행 자체의 삭제가 아니다. 본문/신고번호/보충 내용만 지우고 원문 해시와 receipt 대조를 유지한다. 재전송은 서버 received_at을 갱신하며, 만료 작업이 새 전송을 조기 삭제하지 않도록 같은 raw 행을 잠근다. 정상 원문은 이 30일 정리의 대상이 아니다.

request 보관 30일이 지난 재시도는 저장 ACK 복구를 보장하지 않는다. 앱은 receipt 및 현재 서버 목록으로 다시 대조하고 새 request_id를 사용한다. 완료 확인서 만료 후 앱의 오래된 완료 표시를 새 캠페인의 완료로 재사용하지 않는다. 만료 작업은 internal_community_v3_campaign_retention(500), 스케줄은 승인된 배포에서 heartbeat와 함께 명시 등록한다.

## D11 구조화 증명 판정

Google decode 판정 allowlist(appRecognitionVerdict, deviceRecognitionVerdict 라벨, appLicensingVerdict, 패키지/요청 해시 일치, timestampMillis, versionCode/인증서 digest, 제공자·판정 시각·attempt ID)는 서버 수신 후 **90일** 보관한다. 성공 세션 기록30일과 별도 `community_v3_attestation_verdicts`에 보존한다. 실패 attempt 기록도90일이며 동일 정리 작업이 만료 행을 삭제한다. 원본 토큰은 저장 금지, 앱 응답은 공개 reason_code5개만. 콘솔은 구조화 allowlist와 내부 사유 코드만 읽는다. 기록되지 않았거나 이전 정책으로 제거된 판정 원문을 추정해 채우지 않는다.

작업 로그 전송 순번 기록(ops 소유 client_log_streams): 커뮤니티 UUID·설치 ID·순번·마지막 배치 요약값, 로그 내용 없음. 마지막 전송 후1년. work_log/배치 영수증의14 UTC 날짜와 구분한다.

일일 업로드 quota는 UUID·KST 날짜·신규 식별자 건수·raw byte 합계만, 일일 행 생성 후30일 보관한다. 신고 식별자/본문은 없다. internal_community_v3_quota_retention으로 만료된 일일 행만 정리하며 현재 날짜 한도를 초기화하지 않는다.

D8 추가 확정: 운영자 조작 감사(`community_v3_ops_actions` 및 기존 ops 감사)는 기록 생성 시각부터 UTC 달력 1년 보관 후 삭제한다. 결과/재시도 갱신으로 만료를 연장하지 않는다. 만료된 요청 키의 멱등 보장은 종료되며 오래된 generation/revision은 CAS로 재확인한다. 정리 job은 만료 행만 제한된 묶음으로 삭제하고 재실행 가능하다.
