# 선택 공유: 전체 동기화 시작·재개 접점

정본 인터페이스: `lib/community/upload/share_upload_service.dart`.
FLOW는 `ShareUploadService`를 주입받고 구현/DB/전송기의 내부 상태를 읽지 않는다.
현재 이 파일은 호출·값 계약만 제공한다. 영속 job·전송 구현은 별도이며,
구현이 연결되지 않았을 때 성공을 반환하는 기본 서비스는 없다.

## 호출

| 호출 | 의미 |
|---|---|
| `startOrResume(scope, reason: consentGranted)` | 최종 동의 후 해당 grant의 job이 없으면 하나 만들고 시작/재개한다. 같은 job은 중복 생성하지 않는다. |
| `startOrResume(scope, reason: existingConsentRecoveryConfirmed)` | 기존 동의 복구 안내의 확인 버튼 뒤, 원래 grant의 미완료 job을 생성/재개한다. 재동의를 요구하지 않는다. |
| `startOrResume(scope, reason: existingConsentAfterUpdate)` | D200: 기존 유효 동의의 이번 업데이트 이행을 같은 grant job 하나로 시작한다. 영속 job/수집 완료 표식이 있으면 반복하지 않는다. |
| `startOrResume(scope, reason: resume)` | 사용자가 이어하기를 선택했다. 이미 있는 job만 재개하며 없으면 null이다. |
| `startOrResume(scope, reason: recoverPending)` | foreground/기존 worker에서 중단된 job을 회복한다. 새 job은 만들지 않으며 사용자가 중단한 수집은 재개하지 않는다. |
| `readProgress(scope)` | 로컬 영속 진행만 읽는다. HTTP·큐 생산·예약·native 시작이 없다. job이 없으면 null, 읽기 실패는 예외다. |
| `pause(scope)` | 해당 job의 수집만 멈춘다. 다른 동기화 중단·동의 철회·자료 삭제·전송 의무 소멸이 아니다. |

`startOrResume`는 영속 요청이 남은 뒤 snapshot을 반환하며 전체 수집이 끝날 때까지
화면의 Future를 잡아 두지 않는다. 완료 job을 같은 grant에서 다시 부르면 기존 완료 값을 반환한다.

## 범위와 권한

`ShareUploadScope`는 project namespace·공유 계정 owner·공식 dataset·local DB·동의 grant다.
owner는 공유 서비스 계정 식별자이며 폰 DB의 카카오 회원번호를 대신하지 않는다.
connection/writer epoch/인증 session은 구현이 현재 공유 상태에서 확인한다.
같은 grant에서 connection/session이 갱신돼도 새 전체 동기화 job은 아니다.
새 grant·owner·dataset·local DB는 다른 job이며 옛 성공을 가져다 쓰지 않는다.

입력 scope는 예상 범위일 뿐 권한이 아니다. 구현은 FLOW의 `SharingStatusService`를 통해
서버를 물어도 되는지 먼저 확인하고, 실제 생산/전송/재개 전에 최신 동의·연결·scope를
검사해야 한다. 미선택이면 큐 생산·전송·공유 예약·native bootstrap이 없어야 한다.
연결 등록이 아직 끝나지 않았어도 job의 안정적인 identity와 진행을 표현할 수 있도록
공개 scope에는 connection/epoch를 요구하지 않는다. 실행은 허용된 현재 binding이 있어야 한다.

## 진행 값

- `checkedReports`(N): 해당 job에서 개인 저장까지 확인한 서로 다른 신고.
- `completedReports`(M): 그 job의 최신 공유 관측에 대해 같은 scope/content의 검증된
  확정 receipt(published 또는 not_public)를 받은 신고. 저장 ACK만으로 더하지 않는다.
  같은 grant의 최신 관측·revision에 대한 유효 원 receipt는 연결 변경 뒤에도 참조할 수 있다.
  원 ACK/binding을 새 연결의 성공으로 바꾸지 않으며, A→B→A에서 과거 A의 성공을 찾지 않는다.
- `pendingReports`(K): 그 확인이 남은 공유 대상 신고. 미전송·서버 확인 중·조치 필요를
  합칠 때 같은 source를 두 번 세지 않는다.

공유 대상이 아닌 신고도 N에는 들어갈 수 있으므로 M+K가 N과 같을 필요는 없다.
`collectionComplete`는 수집 완료이며 `phase == complete`와 구별한다.
K가 남거나 수집이 끝나지 않았으면 완료 phase를 만들 수 없다.
`updatedAt`은 마지막 영속 진행 시각이며 화면이 다시 읽었다고 갱신하지 않는다.
읽기/집계 오류를 0건이나 완료로 반환하지 않는다.


## D200 업데이트 이행과 데이터 소실

기존 유효 동의도 `existingConsentAfterUpdate`로 이번 원문 JSON 이행 job을 한 번 시작한다.
job identity의 connection/session 제외는 그대로이며 같은 scope/grant의 생성은 원자적 1개다.
수집 완료 표식과 receipt 완료는 구별하고, 전송 확인 중이라도 정부 전체조회를 다시 하지 않는다.
그 뒤 정상 수집의 새 관측은 이 once 표식과 무관하게 정상 전송한다.

재설치/앱 데이터 삭제는 로컬 job/표식을 잃을 수 있고, 개인 DB 복원/교체는 local dataset을
회전한다. 현재 증거만으로 다른 local scope의 once 표식을 현재로 복제하지 않는다.
현재 owner/동의 확인 뒤 새 local scope에서 보수적으로 1회 다시 확인하는 것이 기본안이다.
서버에서 폰 재설치까지 아우르는 전역 grant별 once를 보장하려면 서버 측 표식/확인이 필요하다.
이 동작은 기존 job scope의 보호 경계이며 raw/cache 성공으로 skip하는 migration을 넣지 않는다.
D205: 이 job만 전체 목록을 확인하고 현재 grant·현재 관측의 원 JSON 수신 근거가 없는 신고를 상세 조회한다. 신규·목록변경·미종결·보완·수집 retry는 증거/checkpoint보다 우선한다. 수동 전체조회/rebuild는 선별하지 않는다. 수신 이력은 서버 본문의 현재 보존을 보장하지 않는다.
