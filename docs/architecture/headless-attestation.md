# 화면 없는 앱 증명과 로컬 카나리아

`packages/community_attestation`는 `FlutterPlugin`만 구현한다. Activity·생체 인증 없이 application context로 Keystore P-256 키를 생성하고 SHA256withECDSA로 임의 바이트를 서명한다. 키는 export하지 않고 공개 SPKI/JWK만 반환한다. `spki_sha256`은 로컬 식별 보조값이며 서버의 JWK thumbprint와 혼동하지 않는다. v3 요청 정규화·서명 직렬화는 이 스파이크에 연결하지 않았다.

플러그인은 Flutter generated registrant로 Activity·WorkManager·NotificationWork 엔진에 등록된다. 네이티브 singleton과 OS 파일 lock으로 키 생성·서명·provider 준비·순번 할당을 직렬화하고 순번은 noBackup 저장소 AtomicFile에 보존한다. Flutter isolate별 메모리 lock에 의존하지 않는다. 키 오류 시 자동 삭제·재생성으로 복구했다고 처리하지 않는다.

Play Integrity 표준 API는 application context로 provider를 준비한 뒤 opaque digest를 requestHash로 전달한다. 서버 nonce의 base64url43은 변환하지 않는다. 로컬 임의 바이트 시험용 hex64도 허용한다. 준비·요청 각각 60초 제한, 실패는 코드만 반환하며 fail-open이나 숨은 반복 요청은 없다. 제공자 경계는 Dart `AttestationProvider`다. 참고: [표준 요청](https://developer.android.com/google/play/integrity/standard), [설정·SDK](https://developer.android.com/google/play/integrity/setup).

## 고정 진입점

업데이트 후 오래된 숫자 callback handle이 남는 문제를 피하기 위해 네이티브 `AttestationSpikeWorker`가 현재 빌드의 `attestationBackgroundMain`을 이름으로 실행한다. 함수에는 `vm:entry-point`를 붙인다. Worker는 Flutter bootstrap 전에 150초 수명을 제한하고 native 시작 실패를 `bootstrap_failed`, 기한 초과를 `background_session_unavailable`로 남긴다. 일반 작업도 `CommunityBackgroundWorker` → `communityBackgroundMain`으로 실행한다. 기존 task 이름은 호환 dispatcher의 입력으로 보존한다. 패키지 업데이트 수신기가 독립 상태 점검을 등록하고 즉시 bootstrap을 예약한다. 이전 plugin Worker는 최초 등록 때 UPDATE/REPLACE로 이전하며 이후 같은 주기 정의는 KEEP으로 유지한다. K20 카나리아와 별개로 이 일반 작업의 업데이트 직후 실기기 시험은 아직 필요하다.

## K20 로컬 부정 경로

카나리아 target은 `lib/attestation_spike_main.dart`, 별도 debug package는 `com.fentanest.mysafetyreport.v3spike`다. 운영 앱의 계정·DB를 가져오지 않는다. 프로젝트 번호는 공개 설정 `tool/config/attestation-spike.json`에서 받는다. 시험 앱은 자동으로 Google 요청을 시작하지 않으며 화면의 시험 시작 버튼이 WorkManager에 예약한다.

`tool/configure_attestation_spike.py --serial <device> --public-config <path> --jwt-file <0600 file>`는 로컬 harness 설정과 시험 JWT를 앱 private 파일에만 넣고 `adb reverse tcp:54329 tcp:54329`를 설정한다. 앱은 loopback HTTP만 허용하는 테스트 어댑터를 사용한다. 정식 network security config는 평문을 금지하고 시스템 CA만 신뢰한다. debug 리소스만 localhost/127.0.0.1 예외를 갖는다.

설정이 있으면 purpose=consent nonce → 표준 토큰 → 로컬 세션 endpoint 순서다. 세션 endpoint가 Google 토큰을 한 번만 decode한다. 같은 토큰을 파일로 내보내거나 수동 decode하지 않는다. 서버의 appRecognition·deviceIntegrity 판정을 따로 확인하며 debug/다른 패키지의 앱 미인식과 언락 기기의 기기 무결성 미충족을 같다고 쓰지 않는다. consent 증명 거절을 원문 업로드 요청의 거절로 보고하지 않는다.

설정 없는 독립 토큰 시험만 `tool/export_attestation_spike_token.py`로 private 파일을 권한 600인 호스트 파일로 옮긴다. 이 도구는 토큰 바이트를 출력하지 않고 기기 토큰 사본을 제거한다. server가 한 번 decode한 뒤 호스트 파일도 삭제한다.

카나리아의 진단은 실제 단계 결과를 health/work_log로 만들고 native AtomicFile outbox에 고정 ID·본문을 저장한다. ACK는 같은 report_id/batch_id와 순번·수신/유실 수가 맞을 때만 전진한다. health ACK와 work_log ACK를 별도로 보존하며 다른 owner 항목은 보내지 않는다. 이는 기기 시험용 최대 16개 실행 outbox이고, 제품의 모든 category·14일/20MB 단일 로그 writer 구현과 구분한다. 일반 앱 기능이 진단 전송에 의존하지 않도록 분리된 경로를 유지해야 한다.

## 예약과 상태 점검

`NativeWorkScheduler`가 등록 결과와 실제 WorkInfo를 확인한다. 주기 정의(작업·간격·초기지연·배터리 조건)가 바뀌면 UPDATE, 같으면 KEEP이다. 취소된 예약은 재등록으로 복구한다. 업로드·자정·복구·로그인 점검·동의 철회 재시도는 같은 고정 Worker를 쓴다. `community-status-check-v3`는 별도 15분 주기로 유지하며 업로드 게이트가 취소하는 목록에 포함하지 않는다. 상태 점검은 공식 신고 수집/전송을 직접 호출하지 않고 업로드 가능한 경우 별도 Worker를 깨운다.

작업 결과는 실행됨·미룸·대상 아님·준비 필요·모르는 task·bootstrap 실패로 기록한다. 시작/종료/중단의 최소 native 기록은 community.db와 독립된 `community_native_work` preferences에 보존한다. WorkManager 정상 종료나 상태 점검 성공은 신고 수신/캠페인 완료의 증거가 아니다.

설정의 증명 불가 표시는 현재 커뮤니티 계정에 귀속된 `AttestationIssueStore`만 읽는다. HTTP error.reason_code의 공개 다섯 코드만 쓰며 상세 등급·2차 사유를 추정하거나 표시하지 않는다. 카나리아 결과는 이 저장 경로를 검증하지만 일반 v3 세션/업로드의 전체 연결은 별도 작업이다.

## 재증명·동일 요청 재조회

서버 계약 `7ab173f`의 `retry_mode`를 재시도 가능 여부와 별도로 해석한다. `reattest`이면 이전 nonce/token/request/attempt를 폐기하고, backoff 뒤 nonce부터 다시 요청한다. `same_request`이면 검증 중인 요청의 결과를 찾기 위해 request ID·attempt ID·Google token을 포함한 같은 JSON 바이트를 재전송한다. 응답 자체를 잃었을 때도 먼저 같은 요청으로 결과를 찾는다. 새 증명을 준비해도 신고 event/content identity를 새로 발급하는 이유가 되지 않는다.

`AttestationHandshake`는 계정/로그인 세대/nonce scope/기기 키/Cloud 번호로 pending 범위를 나눈다. transport 호출 전에 pending을 보존하며 계정이 바뀐 응답은 채택하지 않는다. 실제 제품 연결에서는 pending 저장소가 토큰을 암호화하고 로그아웃/범위 상실 때 제거해야 한다. 현재는 이 경계와 재개 시험을 구현했으며 제품용 암호화 저장소·일반 uploader 연결은 아직 별도 작업이다. HTTP 응답 유실 예외는 pending을 유지하여 다음 호출에서 같은 요청을 복원한다.

debug 카나리아는 별도 `LocalSpikeHarness.attest` 경로에서 실제 HTTP 재시도를 수행한다. 명시된 `reattest`만 새 증명을 시작하고, `same_request`와 응답 유실만 같은 세션 요청을 재전송한다. 각 분기는 최초 실행에 추가 재시도 최대 두 번, 대기 최대 30초로 제한한다. 더 긴 backoff나 소진은 실패/재시도 가능 상태로 반환하며 다음 명시적 카나리아 실행을 기다린다. 카나리아의 중단 시 토큰 영속 재개는 구현하지 않았다. 진단 attempt/run은 마지막 실제 증명 시도 ID에 맞춘다. 설정/일시 오류는 ‘앱 증명 대기’로 표시하고 기기 영구 거절과 구분한다.

`IssuedUploadSession`은 발급된 upload_scope와 session/key ID를 읽기 전용으로 고정한다. 이후 상태 조회의 새 writer/consent epoch로 이 서명 범위를 덮어쓰지 않는다. 제품의 envelope 서명 호출부 연결은 별도이며 이 모델만으로 일반 v3 업로드 완료를 뜻하지 않는다. 패키지 내부 Dart import를 위해 sync 스크립트가 `runtime/canonical.dart`를 `lib/community/v3/canonical.dart`에도 바이트 복사하고 `--check`와 공용 벡터 시험에서 일치를 검증한다. 기존 v2 `canonicalJson()`은 변경하지 않는다.
