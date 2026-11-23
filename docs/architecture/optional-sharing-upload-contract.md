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
D206: 선별 상세 조회는 미채택이다. 동의 job은 기존 전체 동기화 그대로 모든 상세를 받으며 중단 시 기존 checkpoint로 이어간다. 이미 올린 자료의 추가 전송은 공통 receipt 검증으로 막는다. 전체 동기화의 상세 선택과 전송의 중복 방지는 별개다. 수동 전체조회/rebuild는 그대로다.

## 영속 job 구현과 진행의 확인 불가

`ShareFullSyncJobs`는 기존 meta/leases에 안정적인 job/attempt와 수집 checkpoint를 둔다.
쓰기 executor는 원 공통 writer에서 주입하며 fallback transaction/native entry를 만들지 않는다.
모든 checkpoint/heartbeat/finish는 token·generation·유효 lease를 같은 tx에서 검사한다.
`PersistentShareUploadService`는 이 저장소와 실제 SyncEngine collector 및 기존 wake/schedule
함수를 required로 받는다. 기본 성공 collector·별도 timer·별도 서비스 holder는 없다.
실제 앱 factory 및 collector 원 writer/참가권 연결은 통합 배선 항목이다.

진행은 job checkpoint와 같은 grant 최신 journal 및 **동일 원 completion validator**에서 읽는다.
원 checkpoint 증거가 없거나 손상되면 `unconfirmedReports`에 남기고 complete를 막는다.
N을 꾸미거나 이미 확인한 K를 지워 숫자를 맞추지 않는다. 이 값은 FLOW가 저장소 확인 상태를
표시하기 위한 것으로 사용자에게 새 카운터를 추가할 요구는 아니다. D206이므로 정부 상세를
수신 근거로 건너뛰는 신고는 없으며 N은 실제 개인 저장+checkpoint가 확인된 신고만 센다.

D212: collector 내부의 continuation은 local 원 scope·자기 token만 검사한다. fresh 공유 서버
확인을 그 자리에서 기다리지 않는다. 시작/종료의 fresh 판정은 개인 admission 밖이고,
수집 중 lease 갱신/checkpoint는 원 collector의 짧은 local transaction에 참여한다.
`heartbeatIn(tx, attempt)`는 local job 진행 갱신일 뿐 큐나 HTTP 권한을 주지 않는다.

## 공유 상태 세 값 (D225)

`SharingStatusService.check()`의 `server`는 세 값이다. `allowed` = 서버가 허용을
확인함. `denied` = 서버가 비활성(동의 없음·철회·정지)을 확인함. `unknown` =
묻지 않았거나(미선택) 확인할 수 없음(오류·세션 없음·시간 초과).

`denied`와 `unknown`은 다르게 다룬다. 모름을 비활성으로 추정하지 않는다:
공유 표식·연결의 정리·삭제, 철회로 보기, 사용자에게 "끊겼다"는 안내는 `denied`
에서만 한다. `unknown`에서는 서버에 묻지 않고 다음 확인에 맡긴다.
`SharingStatus.isSharingActive`(bool)는 전송 허가 전용 거절 문이다 —
모름이면 닫힌다("지금 서버로 보내도 되는가"에 대한 답).
백그라운드 진입(`installSharingScopeForBackground`)도 같은 구분을 쓴다:
미연동은 묻지 않고, 서버 장애는 `failed`로 다음 기회에 맡긴다.

## 코드 대조 정정 — 남은 grant와 확인된 공유 거부

최종 동의 origin은 역사 근거라 `AccessEvidence.reject` 뒤에도 행이 남을 수 있다. 그 행만으로 로컬 공유 관측을 만들면 알려진 철회 뒤의 journal이 생긴다. `UploadScope.validate`는 기존 공유 admission과 같은 `access_explicit_denial_v1` 존재를 원 tx에서 읽어 해당 draft만 `LocalDraftRevoked`로 보류한다. 개인 admission/개인 raw 저장은 계속한다. 새로운 거부 목록·서버 판정·HTTP는 만들지 않는다.

이 규칙은 비활성 context의 빈 binding을 계정 충돌로 오인하지 않는 수리와 함께 적용된다. 일시 연결 실패의 inactive 행은 원 grant로 local pending 관측을 허용하지만, 확인된 공유 거부 행이 남아 있으면 journal/queue/witness0이다. fetch 전과 응답 중의 거부를 모두 재검사하며 DB 읽기 실패를 단순 거부/미선택으로 숨기지 않는다.
