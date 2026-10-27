# Staging 저장소와 작업 로그

## Staging 경계

`lib/staging_main.dart`와 Android staging flavor가 함께 있어야 시험 로그인을 빌드한다. 별도 entry가 `StagingAuthService`를 등록하며 HTTPS `v3-staging.worklazy.net`에 password grant를 보내고 일반 계정 후보 확인·서버 user 검사를 그대로 사용한다. 자격증명은 사용자 입력으로만 받고 비밀번호는 저장하지 않는다. 정식 main은 이 entry/화면/합성 seed를 import하지 않는다.

같은 Android package로 업데이트되므로 flavor 이름만으로 저장소가 분리되지 않는다. staging 전용 Application/Context가 SQLite, preferences, files/cache/noBackup, 외부 앱 폴더를 별도 namespace로 보낸다. secure storage와 기기 서명 키에도 staging namespace를 사용한다. 기존 운영 경로의 DB·토큰을 읽거나 복원하지 않으며 공식 수집 API와 서버 DB 가져오기는 staging에서 거부한다. seed marker가 없는 비어 있지 않은 DB에는 합성 자료를 섞지 않는다. 보안 저장 복구도 staging 저장소만 초기화한다.

무-flavor 정식 build/배포 스크립트의 task와 산출물 경로는 유지한다. staging은 명시적 flavor/target만 허용한다. `tool/check_staging_artifacts.py`는 정식 import graph와 실제 AOT libapp.so에서 staging 전용 로그인/합성자료/서버 주소 부재를 검사한다. debug kernel만으로 release 제외 검증을 대신하지 않는다. 시험용 debug 서명 AOT는 Play 제출 산출물이 아니다.

## 단일 작업 로그 writer

`NativeWorkLogStore`가 여러 Flutter 엔진의 요청을 파일 lock과 fsync/AtomicFile로 직렬화한다. 시작 때 owner/login epoch/run을 고정하고 종료·중단을 기록한다. 종료되지 않은 이전 프로세스/엔진의 실행은 복원 시 interrupted로 기록한다. 현재 로그인으로 옛 실행을 다시 귀속하지 않는다. typed category/stage/result/counts만 허용하고 계약의 금지 문자열 규칙을 적용한다.

기기 날짜 14일·20MiB 한도, 삭제 대상 순번은 gap으로 남긴다. 송신 batch ID/본문은 ACK까지 고정하고 소유자당 단일 송신 lease를 쓴다. pending의 보관 한도에 도달하면 먼저 stream-status로 서버 ACK를 조회한다. ACK가 batch max 이상이면 수신 확정, 작으면 남은 범위를 retention gap으로, stream이 없으면 stream_conflict 기록과 새 epoch로 전환한다. 오프라인 만료 본문은 삭제하되 복구 조회 메타데이터를 남긴다.

`DiagnosticsDelivery`는 동의·업로드 gate와 독립적인 JWT-only 전송이다. health와 work_log의 송신 몫을 분리하고 gzip/16KiB 한도, 401 갱신·413 격리·429 대기, 정확한 ACK 결합을 적용한다. index 없는 invalid_gap은 batch 전체 오류로 남긴다. community.db 실패 때도 native 인증 lock을 통해 JWT 갱신을 시도할 수 있다. health 작업 수를 모르면 null로 보내며 0으로 추정하지 않는다.

파일 화면의 작업 로그는 현재 계정·선택 날짜/종류만 보여 주고 내보내기 직전에도 계정을 확인한다. 공유할 때 원본 파일 대신 필터된 사본을 사용한다. 실제 producer 연결은 sync/rating/upload/schedule/bootstrap이고, 캠페인/챌린지는 각 구현 시 연결한다. 로그 실패는 본래 작업 결과를 성공으로 바꾸지 않는다.
