# 파일 저장 C5

기준은 C4 검수 통과 `06181dc6`이며 통합 기준은 `35eda9ef`다. 데이터베이스 스키마, 서버 계약, sequence·journal payload, VERSION, 서명 설정을 바꾸지 않는다. C1~C4의 업무 잠금과 상태 결정은 호출자에 남아 있다.

## 경계와 106개 항목

B 최종 `96bc3792`의 C 임시 항목 106개는 C2 Dart 43개, C3 native state/append 42개, C4 native lock/격리 16개, C5 비파일 분류 5개로 소진한다. 최종 `temporary_writers.json`은 빈 배열이다. CLI와 product 경계 시험은 새로운 임시 예외가 하나라도 있으면 실패한다. `lib/`, 저장소 소유 패키지의 Dart와 Android main 및 staging Kotlin/Java를 검사하며 모듈 밖 실제 파일 변이 0건을 요구한다. 범용 public directory legacy helper는 제거했고 고정 Documents 디렉터리 생성 계약만 모듈 내부 `ensureExportsDirectory()`로 유지한다. 읽기 경로는 생성하지 않으며 파일 저장은 버전별 권한/목적지 정책을 가진 `publish()`를 쓴다.

CampaignLedger의 남은 5건은 SQL 행 삭제다. `init`의 이전 프로세스 participant/permit/barrier/receipt/evaluation 정리 1건, `collectTerminalHistory` 3건, `execute` 1건이다. 수신자는 생성자 `internal val db: SQLiteDatabase`이고 Android SQLiteDatabase import를 확인한다. 기존 검사기가 `init` 앞 top-level `canonical`을 마지막 함수로 인식하여 생성자 필드를 지역 변수로 오인한 1건을 바로잡았다. Kotlin 파일과 SQL은 바꾸지 않는다. 같은 경로에서도 `db: File` 매개변수, File 지역 변수, Files.delete/deleteIfExists는 여전히 실패하는 반례를 고정했다. typed SQLite 행 삭제와 메모리 ByteArrayOutputStream은 비파일 호출이며 inventory에 `file_mutation:false`로 근거를 남긴다.

제외 범위는 저장 모듈 자체 구현, SQLite 엔진 내부의 page/WAL 쓰기와 외부 플러그인 내부 구현, test/tool 합성 fixture 생성이다. 앱 소유 플러그인의 main 소스는 제외하지 않는다. staging Context adapter의 bootstrap 폴더/플러그인용 openFileOutput/deleteFile도 `ContextFileStorage`로 이동했다. Android Context가 요구하는 반환 스트림·append/overwrite·delete 동작은 그대로이며 앱 저장 API로 쓰지 않는다. DB 엔진 open/delete와 SharedPreferences는 원래 framework 계약이다. native staging fixture는 도구에서 빌드 worktree에만 주입하고 shipping source set에는 들어가지 않는다. 파일·폴더 전체 임시 예외는 없다. 검사기는 Dart resolved AST와 fail-closed native 패턴 검사이며 모든 언어의 임의 reflection/FFI를 증명하는 보안 sandbox는 아니다. 새 저장 backend를 도입할 때 검사 패턴과 변이 시험도 함께 추가해야 한다.

## 호환과 실패 증거

`FileStorageC5CompatibilityTest`는 API24/28/29/33/35 모델에서 기존 Android AtomicFile writer의 sequence/UUID/JSON UTF-8 바이트를 새 reader로 읽고 새 writer 결과를 기존 AtomicFile reader로 읽는다. JSONL은 기존 raw append → 새 checked append → 기존 줄별 JSON reader 순서로 확인한다. C3의 실제 NativeInstallation/AttestationRuntime/NativeWorkLogStore 호출부 시험과 v1/v2/pending_append fixture도 유지한다. DB는 SQLite 원래 reader로 snapshot/rollback/restore의 행·rowid와 내용을 확인하며 별도 교환 포맷을 만들지 않는다. 반례는 새 경계 시험이 기존 C4 검사기의 `init` SQL 오분류를 실제 실패로 확인한 로그다. 임시 허용 제거와 legacy API 제거는 기준 소스에 대한 별도 전후 검사로 확인한다.

`AuthSessionWriterLatch.run`은 획득한 같은 lease ID를 `finally`에서 `authLockSessionRelease`에 넘긴다. `OwnershipPublicationFence.run`도 `finally`에서 같은 ID를 release하며 native engine detach 정리를 유지한다. false acquire는 보호된 body에 들어가지 않는다. inode 불일치로 유효하지 않은 기존 hold는 소유자의 release/프로세스 종료 전까지 fail-closed다. 정상 release를 빠뜨리는 새 경로를 허용하지 않는다.

## 실기기 probe

`tool/file_storage_probe/prepare.py`는 이름이 `build-filestore-*`인 별도 git worktree에만 probe Dart 진입과 native Activity를 주입한다. 표준 production/staging 빌드와 별개 APK다. 두 진입은 실제 packageName이 `com.fentanest.mysafetyreport.v3stagingprobe`인지 확인한 뒤에만 파일을 만진다. 네트워크 요청은 막고 합성 SQLite/JSON/sequence만 사용한다. 실행 도구는 S20 주소와 이 패키지만 대상으로 하며 운영 앱에 install/clear/force-stop/run-as를 실행하지 않는다. 공유 adb 서버를 종료하지 않는다.

Dart probe는 Documents JSON, 일관 DB snapshot, 계정 변경 영구 File 사본·공개 취소 후 보존을 만든다. DB exchange journal을 영속하고 rename 직전에 멈춘 뒤 외부 force-stop/재실행으로 기존 DB hash와 사본을 확인한다. rename 실패의 rollback, 정상 restore의 hash·SQLite 행, 다음 계정 시도의 이전 표식 사본 정리·완료 사본 삭제를 확인한다. Native probe는 실제 Android lstat/fstat/FD lock/AtomicFile 교차 읽기, base42가 있는 sequence43의 `.new` 절반 쓰기에서 background am kill, 다시 획득한 lock 아래 base42 보존·다음 성공43·잔여 정리를 확인한다. test syscall backend는 null인 실제 Android backend다.

실행 결과·APK SHA·명령·PID 종료와 재실행 증거는 팀 보고의 C5 evidence에 기록한다. S20 Android13/API33 증거를 API24/28/29/36 실기기나 전원 손실 증거로 확대하지 않는다. Robolectric API 모델·host process death·실제 Android process death도 구분한다.

실행 결과: S20/API33에서 Documents JSON 저장과 같은 content URI의 FileProvider 재읽기, DB exchange rename 전 force-stop → journal 복구/실패 rollback/정상 restore, 계정 변경 File 사본의 종료 후 보존과 다음 시도/완료 정리, 실제 FD 잠금·기존 AtomicFile 교차 읽기, sequence `.new` 쓰기 중 background `am kill` → base42 보존·성공43·설치 ID 보존을 확인했다. Android가 종료된 시험 Activity의 옛 cut Intent를 복원한 한 번의 실행도 기록했으며, 새 recovery Intent로 진입할 때 probe task만 비워 재실행했다. 전원 손실 시험은 아니다.

별도 관찰: probe APK를 갱신 설치한 직후 `CommunityPackageUpdatedReceiver`를 만들면서 Android framework가 staging의 wrapped base context를 ContextImpl로 cast하다 실패했다. 앱을 다시 열면 위 파일 시험은 진행된다. `StagingApplication.attachBaseContext`의 해당 본문은 `35eda9ef`·`06181dc6`·C5가 동일하다. 이 갱신 수신 경로의 원인 수정·회귀 검증은 이번 파일 IO 완료와 별개로 남아 있으며, staging 갱신 설치 전체가 통과했다고 판단하지 않는다.
