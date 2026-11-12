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

staging 동의 화면은 표시한 policy/hash로 consent 전용 nonce·실제 Google 토큰을 얻고 proof_id를 protocol3 동의 요청에 넣는다. 연결 등록은 기존 일반 앱 경로를 사용한다. staging 일반 uploader는 기존 로그인/동의/writer/삭제/업데이트 gate와 업로드 lease를 통과한 뒤 먼저 서버 can_issue_upload_session을 확인한다. 별도 upload nonce/token 발급 뒤 같은 JWT/auth-session과 발급 connection_id로 status를 재조회하여 can_upload_batch를 확인한다. 초기 upload_session_required를 세션 발급 차단 조건으로 쓰지 않는다. 발급된 upload_scope를 고정하고 Android DER 서명을 P1363로 바꿔 gzip 요청을 보낸다. 정상 production 빌드의 v3 전환은 이번 내부 트랙 단계에서 활성화하지 않는다.

최소 시험 입력은 격리된 합성 DB의 저장 원문 10건이다. 이 단계는 모든 원문을 순회하는 캠페인 구현이 아니다. 이벤트 내용 키는 계정/공식 데이터셋/로컬 DB 아래 source ID+raw hash+supplement hash이며 현재 head와 내용·binding이 같을 때만 이벤트를 재사용한다. A→B→A는 새 revision이며 세션/요청 교체만으로는 새 관측이 되지 않는다. 단일 작성 lease 아래 revision/event ID를 저장하고, head에 복구 가능한 이벤트를 먼저 보존한다. grant/connection/writer가 바뀌면 새 event ID와 source head의 다음 revision을 발급한다. 이전 ACK는 보존하며 불확정 이전 scope 봉투는 superseded로 보관하고 새 scope로 재서명하지 않는다. 같은 binding의 응답 유실은 서명 bytes 그대로 먼저 재전송한다. background recovery는 durable batch/head/ACK/receipt와 retry clock을 읽고, receipt가 대기 중이면 15분 후 다시 조회한다. 암호화 pending은 로그인 세대에 결합하며 로그아웃 때 삭제한다.

봉투는 ACK까지 SQLite에 보존해 응답 유실 시 같은 ID·sequence·서명·본문을 재전송한다. 확인된 세션 만료 때만 새 세션/봉투를 준비한다. 원문 1MiB·JSON3MiB·gzip2MiB 한도를 넘으면 그 행을 blocked로 격리하고 다음 행을 진행한다. 이 최소 경로는 한 봉투에 한 이벤트를 사용한다. ACK의 request ID/digest/event/content를 확인한 뒤 영속 저장하고, receipt는 같은 event/receipt/content 결합을 다시 확인한다. 수신·파싱 대기·공개·비공개를 분리하고 알 수 없는 receipt enum은 대기로 남긴다. 파싱 대기는 15분 뒤 재조회한다. 캠페인 완료·챌린지 처리·운영 v3 일괄 전환은 별도 단계다.

### v3 재개·격리와 queue 반환 계약 (M1c)

`V3Upload._decide`는 marker → bounded decode/shape/storage version → 물리 키 K와 본문 event ID → scope/binding → ACK 결합/판정 순서로 pending을 분류한다. 다른 scope는 열거하지 않는다. 손상 JSON도 키가 보이는 sentinel로 열거해 inactive로 보존한다. 3MiB 초과 저장 행은 본문을 decode하지 않고 in-place로 보존한다. `retryable=false`만으로 격리하지 않으며 HTTP status/code/retry mode가 모순되면 원본을 보존해 대기한다.

실제 `SqlV3State.atomic`은 같은 SQLite transaction에 executor를 전달한다. 고정 scope·lease를 tx executor로 대조하고 판정했던 batch/ACK snapshot을 다시 비교한다. finalize는 ACK, raw 없는 event/origin tracking, 첫 receipt due, settlement/repair handoff를 저장한 뒤 active batch를 제거한다. 새 응답이 늦게 도착하면 현재 marker·교체된 entry를 덮지 않고 history로 보존한다. HTTP는 transaction 밖에서 수행한다. 저장 실패는 `V3StorageWait`이고 격리/성공으로 세지 않는다. 비영속 시험 adapter는 별도의 `AtomicV3State` 구현으로 transaction을 제공할 수 있다.

확정적인 세션 갱신은 `renewal:`에 원 event/origin을 보존한다. head·fresh input 없이 발견하여 같은 event와 원 purpose/generation/run/manifest를 새 session/request/sequence 봉투로 이어 간다. receipt 작업은 immutable tracking과 due만으로 발견할 수 있다. 최신 head가 없어도 원래 purpose/generation/namespace를 사용하며 head를 되감지 않는다. ID/content 결합을 확인한 attested published만 due를 제거한다. attested not_public은 fresh 즉시 조회를 생략하고 저장된 24시간 due를 유지/복구한다. terminal 문자열만 있고 attested가 false이면 관찰을 계속한다.

`V3UploadResult`의 count map과 별도로 `settlements`/`unsettled`를 반환한다. settlement는 queue scope, item ID, expected identity, event ID, durable result reference를 포함한다. runtime은 `acknowledgeSettlements`로 해당 행과 producer의 저장 결과를 같은 DB transaction에서 대조한다. 0행 결과는 already_settled/observation_changed/missing/superseded 등으로 구분한다. `quarantinedDurable`은 로컬 인계이며 server ACK/manifest 완료가 아니다. producer의 `handoff:`가 queue prune 이후에도 남고, M1d의 명시적 `repairQuarantined` → `reawakenRepair` 호출이 같은 identity를 재깨운다. 옛 event marker는 계속 inactive다.

`qguard:` 키는 물리 scope 안에서 source ID, raw/supplement hash, connection/grant/writer binding으로 정규화하며 UUID/revision/lane을 넣지 않는다. UUID/revision 할당 전 조회한다. 격리 이후 생성된 같은 scope/source/binding의 B와 결합된 ACK/attested receipt를 확인하거나, 선택 journal 행의 content가 일치하고 더 높은 검증 target revision/새 campaign generation인 경우에만 신규 intent를 허용한다. journal revision은 wire revision과 다르다. marker/guard metadata 합계는 UTF8 16KiB 이내이며 raw는 q payload/in-place 증거에만 보존한다. q 충돌은 no-replace, 자동 삭제는 없다. 격리 총량·경보·GC/reconcile은 M1d, 앱 lifecycle 호출 배선은 M1f다.

#### M1c R2 코드 대조 정정

`qbatch:`/exact marker는 과거 증거이며 no-replace다. `qguard:G`는 같은 관측 공간의 **현재 미해결 intent**를 가리키므로, 새 exact event의 격리에서 event ID·시각·revision/journal/generation 기준을 같은 transaction으로 갱신한다. 옛 marker의 재열거나 repair가 더 새 guard를 되돌리거나 지우지 않는다. A1 격리를 해제했던 B는 이후 A2 격리의 해제 근거로 다시 쓰지 못한다.

content hash 일치는 queue input을 찾는 조건이며 전송 완료의 증거가 아니다. fresh 입력이 실제 event를 선택한 뒤 `intent_item:<queue-scope hash>:<item ID>`에 expected identity와 event/revision을 영속화한다. finalize·quarantine·재시작 settlement 재발견과 queue consumer는 이 연결을 확인한다. 새 queue UUID나 A→B→A의 hash 동등만으로 옛 event의 ACK를 현재 관측에 붙이지 않는다. 이전 버전의 연결 없는 settlement는 자동 승인하지 않으며, unknown ACK·transient source state는 unsettled다.

handoff의 ACK/content/observation/binding/receipt는 allow-list 필드만 투영한다. full ACK와 late/q 응답은 별도 증거 행이고 compact tracking과 구분한다. tracking·receipt·observation·item 연결/settlement/handoff는 UTF-8 16KiB 검사를 통과해야 저장한다. tracking 한도 검사는 ACK/due/batch 삭제 이전의 동일 transaction 안에서 수행한다. 기존 full-ACK tracking도 cached finalize에서 필요한 필드만 다시 저장한다. dataset 필수 문자열과 현재 dataset의 정확한 일치를 먼저 검사하고, account/binding/origin의 잘못된 타입도 HTTP 허가로 해석하지 않는다. binding 판단 자료 부재는 보수적으로 대기한다.

#### M1c fix2 상태기계 정정

I1/I2/I8: 단일 guard owner만으로 순서를 비교하지 않는다. `qintent:<G hash>:<event ID>`는 각 미해결 intent의 compact 기준이며 `qguard:G`는 발견용 요약이다. wire revision, journal revision, generation, 격리 시각은 별개 축이고 새 관측 허가는 각 barrier 모두를 통과해야 한다. 요약의 대표 ID는 호환/표시용이며 허가 근거가 아니다. legacy marker/guard는 repair를 제외해 보수적으로 합친다.

I3: `repair:`는 단순한 요청 flag가 아니라 해당 exact event barrier의 영속 해제 기록이다. repair는 자기 barrier만 제거하고 나머지 집합으로 요약을 다시 쓴다. 이후 marker replay/비전송 정상화는 해제된 barrier를 재생성하지 않는다. exact marker와 q payload의 역사·inactive 상태는 유지한다.

I4/I6/I7: fresh 입력에 queue 관측이 있으면, 외부 journal 증거를 먼저 읽고 로컬 scope/lease transaction 안에서 기존 intent 연결의 허가를 판정한다. 거절 시 head/observation/wire floor는 쓰지 않는다. 허가된 checkpoint와 link 저장 중단은 구분한다: link savepoint 실패는 link 전체를 되돌리고 허가된 checkpoint를 같은 event 재시작에 남기며 HTTP는 보내지 않는다. I5: cached finalize/quarantine commit 뒤 settlement를 fresh 제외 집합에 먼저 반영하되, 완료 item만 제외하며 같은 content의 미정착 item을 함께 생략하지 않는다. 예전 drain에서 finalize됐지만 현재 item의 결과가 없는 경우에도, immutable intent 연결과 알려진 tracking 결과가 있으면 head를 새로 만들지 않고 완료를 복구한다.

#### I10: queue observation 없는 campaign target

production `runCampaignLane`은 queue item을 만들지 않으며, V3Upload에 전달하는 고정 snapshot/manifest/revision을 별도 intent 주소로 쓴다. `campaign_target:` slot은 물리 v3 scope(owner/dataset/local), account/dataset, binding(connection/grant/writer), generation, manifest version, run ID, source ID/key, manifest revision으로 정하고 raw/supplement hash를 불변 content로 결합한다. 같은 slot의 content/event를 조용히 바꾸지 않는다. head 존재/부재와 content hash만으로 새/같은 관측을 판단하지 않는다.

첫 event와 target 연결은 전송 전에 같은 SQLite transaction으로 저장한다. compact metadata는 기존 UTF-8 16KiB 검사를 받으며 `campaign_event:`와 `campaign_request:`는 별도 원본 payload다. canonical payload와 request ID/digest 참조·signed 단계는 active batch와 원자 저장한다. 재실행은 같은 참조를 재사용하고 같은 자료를 새 행으로 복사하지 않는다. 확정적인 기존 R7 session renewal은 같은 event/origin을 유지하며 새 session/request/sequence를 허용한다.

legacy pending/ACK/tracking의 전체 origin과 고정 target이 일치하는 단일 event만 이관한다. 같은 target의 여러 event, 다른 content, 필요한 불변 원본 유실은 unresolved다. prepared(아직 canonical/HTTP 없음)와 signed 상태를 구분하며 signed 원본을 추측해 재서명하지 않는다. known tracking은 head 없는 첫 receipt/완료 복구에도 사용한다. full ACK의 challenge를 compact tracking으로 위조 복원하지 않는다. I1~I9 queue alias/repair와 기존 62개 수열은 별도로 유지한다.

I10e: `prepare`의 blocked event 집합은 pending batch뿐 아니라 renewal과 fresh 선택에도 같은 실행 전체의 금지 집합이다. renewal의 `_decide=resend`는 session 갱신 가능 여부이며 target 유일성의 증거가 아니다. 모든 producer가 모이는 전송 loop에서 session 공급·request/sequence 할당·서명보다 먼저 blocked를 검사한다. receipt polling도 blocked event를 request 구성 전에 제외한다. blocked event의 원 batch/renewal/canonical 및 receipt due/tracking 증거는 보존하고 healthy target만 실행한다.

I10f: 판정 모집단은 현재 입력 묶음이 아니라 같은 물리 state scope의 전송 후보 전체다. `V3CampaignTargets.prepare`는 active batch·renewal·tracking·불변 canonical 참조·target 연결을 수집하고 full origin/source/revision/content 및 고유 event를 검증한다. 계정·binding·run·manifest는 저장 origin으로 고정하며 현재 input 부재로 새 의도를 추정하지 않는다. full request/target에 상관된 legacy nullable 필드는 확인할 수 있지만 알려진 다른 scope/계정/binding을 바꾸지는 않는다.

전송 정책은 허용 목록이다. 일반 uploader도 저장 campaign 후보에 같은 audit을 사용한다. 판정하지 않은 stored event는 기본 거절하며, 새 normal 입력의 선택과 새 campaign target의 원자 선택만 각자의 신규 실행 후보를 명시적으로 허용한다. audit 재준비 시 이전 허가는 비운다. ingest producer 3곳과 공통 session/request/sequence/sign 경계 및 receipt request 구성은 같은 정책을 소비한다. 모호한 원본과 due/tracking 증거는 보존한다. 정상 단일 canonical은 원 bytes를 복구하고, 확정 renewal만 원 event/origin의 새 envelope를 허용한다.

고정 전이 수열은 속도 시험이 아니다. D59의 seeded guard 48수열은 M6 조사에서 부하 중 48초로 관측되어 해당 test 한 건에 3분 Timeout을 명시한다. seed·48회 반복·모든 전이 단언과 별도 lifecycle 수열은 그대로다. 17초는 CI 추정치이며 CI 실측으로 해석하지 않는다.

100건 slice 기능 시험의 실제 SQL/동기화 비용과 실행 설정은 [campaign slice 시험](../testing/campaign-slice-tests.md)에 기록한다.

## CI 실행안 (D14 및 내부 트랙 추가 승인, 실행 대기)

기존 `build-apk.yml`의 기본 `alpha`는 기존 서버·무-flavor를 유지한다. 새 수동 입력 `profile=staging-internal`만 staging entry/flavor와 고정 HTTPS를 사용해 Play `internal` 트랙으로 보낸다. `play-track.yml`은 이미 올라간 빌드 이동용이라 이번 신규 빌드에 사용하지 않는다. staging 빌드를 production으로 승격하지 않는다.

번호는 기존 next-version-code job이 Play 모든 bundles/apks 최대+1을 계산한다. production.yml과 같은 concurrency group이므로 정식 2.7.0은 다음 실행에서 더 큰 번호를 받는다. 버전 파일을 미리 올리거나 187 같은 참고값에서 손으로 번호를 정하지 않는다. CI 빌드 러너의 기존 업로드 키 설정을 재사용하며 키 내용/암호를 읽거나 출력하지 않는다. 현재 VM에는 기본 경로의 키/설정 파일이 없고, 이것은 CI 러너 235의 파일 존재 여부를 뜻하지 않는다.

실행 전 필요한 공개 repository variables는 `STAGING_SUPABASE_PUBLISHABLE_KEY`(staging anon/publishable 값만), `PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=882468728845`다. 자격증명·사용자 JWT는 넣지 않는다. CI에서 정식 AOT의 staging 코드 부재와 staging 시험을 먼저 검사하고 signed AAB의 전용 marker와 debug 서명 아님을 검사한다. AAB는 기존 artifact 소비 경로 `build/app/outputs/bundle/release/mysafetyreport.aab`로 복사되며 원 산출물은 `build/app/outputs/bundle/stagingRelease/app-staging-release.aab`다. R8 자료는 stagingRelease mapping에서 가져온다.

사용자가 승인한 범위는 `feat/2.7.0` push, 필요한 공개 변수 설정, `gh workflow run build-apk.yml --ref feat/2.7.0 -f profile=staging-internal` 실행과 이 run의 internal 업로드를 묶는다. PR/merge/production 배포는 포함하지 않는다. 다른 브랜치 workflow 실행은 GitHub의 [수동 실행 --ref 안내](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow?tool=cli)를 따른다. 실제 AAB/versionCode/upload certificate SHA256은 승인된 CI가 만든 artifact와 build-meta/signing-cert에서 확정한다. 아직 발급되지 않은 값을 실제 산출물로 표시하지 않는다. 추가 사용자 승인으로 internal 직접 출시가 허용됐으며 production/main은 여전히 제외한다. server 허용 목록에는 upload certificate가 아니라 Play App Signing 공개 certificate digest를 별도로 전달해야 한다.

같은 package·높은 versionCode의 내부 트랙 설치는 운영 앱 위의 업데이트다. 운영 복귀는 더 높은 production 2.7.0을 기다리거나 앱 삭제 후 재설치가 필요하며, 삭제하면 로컬 데이터가 손실된다. S20은 내부 트랙 설치 뒤 실제 PLAY_RECOGNIZED + MEETS_DEVICE_INTEGRITY → 동의/연결/세션 → signed raw → ACK/receipt를 확인한다. debug의 기기 통과 기록을 이 전체 성공 증거로 대체하지 않는다.

## 합성 fixture의 로컬 분류 기준선

staging entry에서만 고정 10개 ID와 원문 bytes/hash를 검사한 뒤 현재 parser로 다시 생성한다. 191의 이미 완성된 fixture도 같은 검사를 통과해야 한다. 외부 ID/변조 원문/불완전 complete marker/실행 중 rebuild checkpoint는 중단한다. `staging_fixture_current` 기준선은 현재 분류가 반영된 합성 입력이라는 뜻이며 공식 수집 run·서버 consent·Integrity 성공을 뜻하지 않는다. production의 fresh-install/legacy 기준선 코드와 원격 gate는 바뀌지 않는다.

정식 release script는 APK/AAB 모두의 AOT에 staging 로그인/seed/주소가 없음을 검사한 뒤 산출물을 보존한다. Node/Python schema 교차 검사는 staging CI의 opt-in 입력으로 설치·실행하며 production shared verify에는 새로운 설치 의존성을 넣지 않는다.

정상 staging internal 업로드와 재시도는 같은 artifact 검증 도구를 쓴다. build/verify 성공·source SHA·AAB SHA·release 서명을 확인한 뒤 internal만 갱신한다. R8 mapping은 [공식 deobfuscation 업로드 API](https://developers.google.com/android-publisher/api-ref/rest/v3/edits.deobfuscationfiles/upload)로 같은 edit에 보낸다. commit 전후 alpha/production 전체 응답을 비교하고 API lifecycle을 보존한다. Console 검토 전송은 하지 않는다.

Upload session 응답의 최상위 `policy_version`/`policy_sha256`은 null일 수 있다. 서명 정책은 반드시 검증된 `upload_scope.policy_version`에서 가져온다. 최상위 정책이 nonnull이면 scope와 일치해야 하며, null은 scope 검사를 생략한다는 뜻이 아니다. Consent proof의 정책/version hash는 계속 필수 nonnull이다. `test/fixtures/v3/upload-session-null-policy.json`은 실제 응답 형상을 보존하되 식별자와 시각은 합성 값으로 바꾼 회귀 자료다.

## 상태 조회와 진단 전송 간격

`StatusReadCache`는 같은 서버·공개 키·인증 토큰·연결의 정상 status 결과를 한 isolate 안에서 30초 공유하고 진행 중인 조회에 합류한다. 일반 계정 클라이언트와 V3 권한 검사·캠페인 activation이 같은 인스턴스를 쓴다. 무연결 시작 조회와 연결된 조회를 구분하므로 정상적인 한 연결은 최대 4회/분(각 2회)을 사용하며, 계정 API의 30회/분 한도에 다른 동작의 여유를 둔다. 엔진 간 status 결과를 디스크에 저장하지 않는다. 백그라운드 status는 기존 15분 주기를 유지하고, 진단 전송은 status를 요청하지 않는다.

동의·철회·연결 등록/전환/해제·자료 삭제·실제 세션 발급의 시작과 종료, 로그인 세대 전이, 게이트 무효화, 401/403, 서버가 알려 준 소유권 제어 변경은 캐시를 버린다. 토큰·연결이 바뀌어도 재사용하지 않는다. 세션 캐시 hit에도 동의·발급·묶음 권한 검사를 유지하고, V3는 캐시에서 받은 status도 현재 소유권 gate에 반영한 뒤 판정한다. 캐시 TTL은 서버에서 아직 알려 주지 않은 변경의 최대 관찰 지연이며 서버의 실제 업로드 권한 검증·로컬 최종 전송 fence는 그대로다. 오류를 성공 결과로 보관하지 않으며, 합류한 오류는 각 호출자의 오류 타입으로 전달한다. status 429/503은 기존 영속 대기를 존중하고, 429의 안내는 “잠시 뒤 공유 상태를 다시 확인해요.”다.

연결 요청 실패의 구체적인 안내는 status 재확인 안내보다 우선한다. `CloudDelayBanner`는 `writerConnectionDelayed`이면 gate의 코드별 안내를 보존하고, 서버 대기 중에는 “잠시 후 다시 시도할 수 있어요.”를 붙이며 재시도를 비활성화한다.

| 실패 경로 | 배너 안내 | 대기·복구 |
|---|---|---|
| 네트워크 단절·5xx | status 실패는 “서버에 연결하지 못했어요.”와 다음 확인·미전송 건수 안내. 연결 실패는 timeout/서버 일시 오류 코드별 안내(“서버 응답이 늦어요.”/“지금은 서버에 연결하기 어려워요.”) | 일반 단절/500은 gate의 30초 재확인, 연결 실패의 수동 재시도 유지. 실제 503은 공통 서버 대기 |
| status 429 | “잠시 뒤 공유 상태를 다시 확인해요.” | 영속 대기, 대기 중 추가 요청·마감 연장 없음 |
| 연결 등록·재연결 429 (`rate_limited`) | “요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.” + 대기 안내 | 기존 로컬 열람 유지, 재시도 비활성화, 마감 뒤 연결 재시도 |
| 업로드 429 | CloudAvailability 변경으로 gate 재확인 후 `cloud_unavailable`이면 status 429와 같은 공유 상태 재확인 안내. 연결 실패가 이미 있으면 그 구체적 안내 우선 | 실제 429의 공통 영속 대기, 원 전송·대기열 증거 보존 |

캠페인 예산은 D100 결정대로 업무 `maxRequests=4`와 own-snapshot control `maxControl=8`을 분리하며 전체 wire 상한은 합계 12회, 전체 deadline은 하나다(`SliceSendBudget`). 계정 status는 업무 예산에 포함된다. 캐시 hit는 실제 요청을 보내지 않으므로 예산을 차감하지 않는다. 재동의 첫 slice는 status 1회 + ingest/receipt/manifest 3회와 control 1회 뒤 중단한다. takeover에서 정상 status가 따뜻하면 ingest/receipt/manifest/commit 4회로 완료할 수 있다. 통합 시험은 기본 예산의 실제 요청 수를 확인하는 경우와 takeover 예산을 3회로 명시해 고정 commit 재개를 확인하는 경우를 함께 실행한다. 서버 분당 제한·공통 429 대기·실제 전송 직전 예산 검사는 바꾸지 않는다.

진단의 정기 주기는 기존 `WorkLog.initialize`의 15분이다. 작업 완료·로그인 상태 변화의 단발 wake는 15분 뒤로 예약하고, 실패 뒤 재예약도 마지막 실행부터 15분 하한을 지킨다. 네이티브 예약은 KEEP으로 합치며 기존에 저장된 짧은 예약이 실행되더라도 최근 엔진 실행 뒤 15분 이내면 Flutter 엔진을 열지 않는다. 이때 남은 시간 뒤의 단발 예약을 다음 허용 시각별 고유 이름으로 합친다. 새 예약을 영속 등록한 뒤 구버전 `community-diagnostics-retry-v1` 연결 예약을 한 번 취소한다. Dart 재시도는 `community-diagnostics-retry-v2`에 마지막 전송 시도부터 남은 시간을 넘기고, 네이티브도 마지막 엔진 실행부터 남은 시간보다 앞서지 않게 한다. 구버전의 `update`는 Android에서 `APPEND_OR_REPLACE`였으므로 조기 SUCCESS만으로는 1분 간격의 기존 후속 작업을 없애지 못했다. 이 이관은 진단 예약에만 적용하며 전송 큐는 변경하지 않는다. 송신자는 기존 계정별 네이티브 전송 lease 아래에서 마지막 전송 시도를 prefs에 저장해 엔진이 바뀌어도 15분 간격을 지킨다. 간격 때문에 보류할 때는 큐 조회·ACK·행 삭제를 하지 않는다. 실제 전송의 기존 최대 2묶음·묶음당 32행/16KiB·ACK·보관 정책은 유지한다. 진단 실행 scope에서 생긴 작업 기록도 저장하되 wake는 억제해 다음 정기 전송에 포함한다. 사용자 화면의 로그 조회·내보내기에는 빠른 자동 전송을 켜는 별도 설정이 없다.

### 코드 대조 정정

`SR_U2`는 stdout 관찰이며 native 작업 로그 큐에 쓰지 않는다. 진단 task는 이미 `WorkLog.track`에서 제외됐고 `DiagnosticsDelivery`에도 계정 status 호출은 없다. 따라서 같은 시간대의 backgroundCheck와 진단 Worker 실행을 일대일 인과로 해석하지 않는다. 짧은 재예약 경로는 일반 `WorkLogRun.finish → wake(15초)`와 `deferred → 1분 재시도`였다. Gateway의 Dart UA 집계만으로 여러 요청이 한 기기에서 발생했는지 확정할 수 없다.
