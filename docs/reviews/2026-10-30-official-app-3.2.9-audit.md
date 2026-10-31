# 공식 앱 3.2.9(166) 대조 검토 — 2026-10-30

- 대상: `../safetyreport-refer/3.2.9-166`(jadx) 와 `fix/portal-cookie-token` 작업트리. 3.2.8 원본은 없어 우리 코드·문서와의 불일치만 차이로 본다.
- 작업자: Sonnet(읽기 전용 정적 대조). 이 세션이 herdr 페인 밖(`HERDR_ENV` 없음)이라 런북 §0 대체 경로로 Claude 서브에이전트를 썼다.
- 판정: Opus 가 공식 소스·우리 코드를 다시 열어 확인했다.

| Sonnet 항목 | 판정 | 근거·조치 |
|---|---|---|
| 중간: `IDOR_APP_UPDATE_REQUIRED`·`IDOR_LOGIN_REQUIRED`(200 + errorCode)를 업무 오류로 처리해 포털로 우회 | 수용·수정 | `common_api.js` 1221-1233(D37), 6653-6663(D38) 확인. `safepeople_api_service.dart` 가 이 둘을 `native_unauthorized` 로 보내 재로그인 1회 재시도, 반복 시 `OfficialSessionRejectedException`. 시험 2개 |
| 낮음: 신원 문서의 UA `MySafetyReport/official-read`·쿠키 2개 서술이 코드와 다름 | 수용·문서 정정 | `official-app-request-identity-and-session.md` 13절 |
| 낮음: 딥링크 D44(비로그인 시 로그인 화면 경유) 미기재 | 수용·문서 정정 | `official-app-links.md` 코드 대조 정정 |
| 의심: 목록 경유 상세는 `sttemntNo`·전화번호를 채워 보냄 | 보류 | 공식 딥링크 회원 경로가 우리와 같은 빈 값을 보낸다. 실서버 상세 조회 정상(사용자 확인) |
| 의심: 보완 첨부 `C_FILE_NAMES` 우선, `SPLMNT_C_FILES` 폴백 | 보류 | 우리 실측은 두 키 모두 내려옴(`official-app-read-api.md`). 없으면 그 신고만 포털 보강이라 깨지지 않음 |
| 의심: `insttSub3` 페이지 크기 15 | 보류 | 우리 10건 조회는 실측으로 동작. 바꾸면 기관 검색 캐시 동작이 달라져 이번 범위 밖 |
| 의심: 첨부 GET 의 UA·쿠키 차이 | 보류 | 3.2.9 신규 변화 아님 |
| 변화 없음: head 11필드, `jwt-attach-d8a-v3`, `nis-auth-capability-t2-v1`, 토큰 부착 경로, 상세·차량·보완 응답 필드, 첨부 URL, 딥링크 스킴 | 확인 | app_version 만 3.2.9 로 올림 |

별건(공식 앱 아님): 포털 `/oauth/token` 이 토큰을 HttpOnly 쿠키로만 주고 리프레시 토큰 방식으로 바뀐 것은 실서버로 확인해 같은 브랜치에서 고쳤다(`CHANGELOG.md` 2026-10-30).
