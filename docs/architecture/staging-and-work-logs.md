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


## 내부 트랙 최소 v3 경로

staging 동의 화면은 표시한 policy/hash로 consent 전용 nonce·실제 Google 토큰을 얻고 proof_id를 protocol3 동의 요청에 넣는다. 연결 등록은 기존 일반 앱 경로를 사용한다. staging 일반 uploader는 기존 로그인/동의/writer/삭제/업데이트 gate와 업로드 lease를 통과한 뒤 서버 can_upload_batch를 다시 확인한다. 별도 upload nonce/token으로 발급된 upload_scope를 고정하고 Android DER 서명을 P1363로 바꿔 gzip 요청을 보낸다. 정상 production 빌드의 v3 전환은 이번 내부 트랙 단계에서 활성화하지 않는다.

최소 시험 입력은 격리된 합성 DB의 저장 원문 10건이다. 이 단계는 모든 원문을 순회하는 캠페인 구현이 아니다. 이벤트 내용 키는 계정/공식 데이터셋/로컬 DB 아래 source ID+raw hash+supplement hash이며 세션/요청/연결 교체 때문에 새 내용으로 만들지 않는다. 단일 작성 lease 아래 revision/event ID를 저장하고, head에 복구 가능한 이벤트를 먼저 보존한다. grant/connection/writer가 바뀌면 봉투·ACK 범위를 재준비하고 원문 이벤트 identity는 유지한다. 암호화 pending은 로그인 세대에 결합하며 로그아웃 때 삭제한다.

봉투는 ACK까지 SQLite에 보존해 응답 유실 시 같은 ID·sequence·서명·본문을 재전송한다. 확인된 세션 만료 때만 새 세션/봉투를 준비한다. 원문 1MiB·JSON3MiB·gzip2MiB 한도를 넘으면 그 행을 blocked로 격리하고 다음 행을 진행한다. 이 최소 경로는 한 봉투에 한 이벤트를 사용한다. ACK의 request ID/digest/event/content를 확인한 뒤 영속 저장하고, receipt는 같은 event/receipt/content 결합을 다시 확인한다. 수신·파싱 대기·공개·비공개를 분리하고 알 수 없는 receipt enum은 대기로 남긴다. 파싱 대기는 15분 뒤 재조회한다. 캠페인 완료·챌린지 처리·운영 v3 일괄 전환은 별도 단계다.

## CI 실행안 (D14 및 내부 트랙 추가 승인, 실행 대기)

기존 `build-apk.yml`의 기본 `alpha`는 기존 서버·무-flavor를 유지한다. 새 수동 입력 `profile=staging-internal`만 staging entry/flavor와 고정 HTTPS를 사용해 Play `internal` 트랙으로 보낸다. `play-track.yml`은 이미 올라간 빌드 이동용이라 이번 신규 빌드에 사용하지 않는다. staging 빌드를 production으로 승격하지 않는다.

번호는 기존 next-version-code job이 Play 모든 bundles/apks 최대+1을 계산한다. production.yml과 같은 concurrency group이므로 정식 2.7.0은 다음 실행에서 더 큰 번호를 받는다. 버전 파일을 미리 올리거나 187 같은 참고값에서 손으로 번호를 정하지 않는다. CI 빌드 러너의 기존 업로드 키 설정을 재사용하며 키 내용/암호를 읽거나 출력하지 않는다. 현재 VM에는 기본 경로의 키/설정 파일이 없고, 이것은 CI 러너 235의 파일 존재 여부를 뜻하지 않는다.

실행 전 필요한 공개 repository variables는 `STAGING_SUPABASE_PUBLISHABLE_KEY`(staging anon/publishable 값만), `PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=882468728845`다. 자격증명·사용자 JWT는 넣지 않는다. CI에서 정식 AOT의 staging 코드 부재와 staging 시험을 먼저 검사하고 signed AAB의 전용 marker와 debug 서명 아님을 검사한다. AAB는 기존 artifact 소비 경로 `build/app/outputs/bundle/release/mysafetyreport.aab`로 복사되며 원 산출물은 `build/app/outputs/bundle/stagingRelease/app-staging-release.aab`다. R8 자료는 stagingRelease mapping에서 가져온다.

사용자가 승인한 범위는 `feat/2.7.0` push, 필요한 공개 변수 설정, `gh workflow run build-apk.yml --ref feat/2.7.0 -f profile=staging-internal` 실행과 이 run의 internal 업로드를 묶는다. PR/merge/production 배포는 포함하지 않는다. 다른 브랜치 workflow 실행은 GitHub의 [수동 실행 --ref 안내](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow?tool=cli)를 따른다. 실제 AAB/versionCode/upload certificate SHA256은 승인된 CI가 만든 artifact와 build-meta/signing-cert에서 확정한다. 아직 발급되지 않은 값을 실제 산출물로 표시하지 않는다. 추가 사용자 승인으로 internal 직접 출시가 허용됐으며 production/main은 여전히 제외한다. server 허용 목록에는 upload certificate가 아니라 Play App Signing 공개 certificate digest를 별도로 전달해야 한다.

같은 package·높은 versionCode의 내부 트랙 설치는 운영 앱 위의 업데이트다. 운영 복귀는 더 높은 production 2.7.0을 기다리거나 앱 삭제 후 재설치가 필요하며, 삭제하면 로컬 데이터가 손실된다. S20은 내부 트랙 설치 뒤 실제 PLAY_RECOGNIZED + MEETS_DEVICE_INTEGRITY → 동의/연결/세션 → signed raw → ACK/receipt를 확인한다. debug의 기기 통과 기록을 이 전체 성공 증거로 대체하지 않는다.
