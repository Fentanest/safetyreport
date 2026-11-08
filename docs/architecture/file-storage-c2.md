# 파일 저장 C2 — Dart 호출부와 실제 DB 연결

기준은 통합 `35eda9ef` 위로 C1을 rebase한 `baba126d`다. 변경 이력 충돌은 통합 이력과 C1 이력을 모두 보존했다. 분석 0/전체 5,582 통과·52 skip을 확인한 뒤 C2를 시작했다. C3 sequence/installation/work-log writer와 C4 native business journal/owner lock은 이관하지 않는다.

## 하나의 쓰기 모듈과 DB domain

Dart 실제 파일 변이는 `packages/app_file_storage`의 DatabaseFiles/DatabaseFileKernel에 모았다. 일반 PrivateFiles/GC의 DB root 권한을 넓히지 않는다. Android는 NativeStorage의 개인 DB 두 이름과 그 artifact root를 검사하고, main/sidecar/journal/backup 쓰기에는 해당 C1 typed Exchange token을 요구한다. 읽기 입력은 사용자가 고른 OS-readable 파일도 허용하되 source를 삭제/변경하지 않는다. app files/cache/noBackup 루트 자체 삭제도 거절한다.

DatabaseFileKernel은 production facade와 강제 종료용 별도 Dart VM이 **같은 코드**를 쓴다. RandomAccessFile의 checked flush/close, SHA256/길이 검증, 동일 filesystem POSIX rename, parent directory fsync를 사용한다. 원본 삭제 후 rename이나 실패 시 copy 우회는 없다. Android libc와 Linux host를 대상으로 하며 다른 OS를 지원한다고 주장하지 않는다. 임시 실패는 기존 final을 유지하고 처리된 임시 사본은 지운다. rename 뒤 응답 전 종료의 결과는 업무 journal hash가 판정한다.

## 실제 SQLite 수명과 파일 교체

`openAppDatabase`는 module의 `DatabaseStorage.open`으로 연결한다. sqflite의 실제 executor/transaction/batch/version extension을 바꾸는 Database mock wrapper 대신, 고정 sqflite_common의 invoke transport에서 managed DB open/close·BEGIN/COMMIT/ROLLBACK·batch·cursor 수명을 추적한다. SQL transport의 완료/FD 정리는 root zone에서 진행하되 명시적 exchange scope만 전달한다. 화면의 정지된 fake clock에 close ACK가 묶이지 않게 하며 transaction 등 업무 callback은 원래 caller zone을 유지한다. SQL 진단 logger 등 executor decorator는 `DatabaseStorage.decorateFactory(backend, decorate)`로 coordinated transport **위**에 설치한다. 이 순서라야 SQL 완료 관찰·오류 주입·transaction/version 동작을 유지한다. 등록하지 않은 logger는 조용히 우회하지 않고 거절한다. factory 경로 조회/설정·예외 변환도 실제 backend에 위임한다. 별도 DB(community 등)는 기존 factory를 그대로 사용한다. SQLite 엔진의 row/schema/DB/WAL IO는 여전히 엔진 책임이다.

- Android는 C1 DatabaseCoordinator의 process-wide JVM registry/OS range0·1·2를 사용한다. main과 같은 family의 backup/probe도 lifetime에 참여한다. connection lease는 SQLite close ACK 뒤 해제한다. transaction guard는 SQL commit/rollback까지, paged cursor guard는 실제 cursor 끝/close까지 유지한다.
- Linux 검증 port는 같은 permanent lock 파일에 OFD byte-range lock을 쓴다. Dart isolate별 map이 달라도 커널이 다른 open description을 구분한다. Android의 기존 business lock을 이 방식으로 바꾸는 것은 아니다.
- 파일 작업은 기존 LocalDbService의 isolate file guard/closeRequested/background drain을 유지하고 C1 drain/exchange를 추가한다. 새 open은 range0에서 막고, 다른 살아 있는 Flutter engine에는 DB close 요청을 보낸다. 요청을 보낸 자기 engine은 제외한다. 실제 close는 Dart에서 기존 close 절차를 거친 뒤 ACK한다. callback은 background-work zone을 상속하지 않게 root zone에서 받는다.
- tryLock/제한된 재확인만 사용하고 native 단일 worker queue에서 close를 기다리지 않는다. 무응답/다른 process의 열린 handle은 Busy로 중단한다. engine detach만으로 fd lease를 추정 해제하지 않는다(아래 "engine 종료와 lease"). 정상 headless 종료는 개인 DB close를 먼저 확인한다. 실제 close가 불명확하면 열린 resource를 남기고 fail-closed 한다.
- Exchange 내부의 snapshot/checkpoint SQL handle은 borrowed lease로 추적한다. backend open 대기부터 scope에 등록하고, scope 종료 때 열기가 끝나 새로 등록된 handle까지 반복 확인해 actual close를 완료한다. open ACK 뒤 lease 정리 실패도 실제 handle을 먼저 기록해 보호를 잃지 않는다. main publish는 자기 handle도 남아 있으면 거절한다. 닫힘 실패 시 exchange를 풀어 다른 actor가 파일을 바꾸게 하지 않는다.
- 번호판 sqlite3 보조 연결은 parent readActivity가 Isolate.run과 worker finally.closeAll 완료까지 lifetime을 보호한다. production 조회는 이 async 경로다. 동기 select는 기존 참조/시험 API이며 새 production 호출은 추가하지 않는다.

## snapshot과 v1 exchange

기존 SQL 내용 생성은 database_snapshot 업무 코드에 둔다. sourceSnapshot이 있으면 그것을 사용하고 재open하지 않는다. 별도 read-only 연결일 때는 명시적 BEGIN DEFERRED를 사용한다. readOnly.transaction()이 실제 BEGIN을 생략하는 sqflite 동작에 의존하지 않는다.

모든 table/column 값과 타입·NULL/BLOB, 숨은 rowid, WITHOUT ROWID PK, index/view/trigger, sqlite_sequence/user_version을 보존한다. sqlite_stat1/stat4는 SQLite ANALYZE가 만든 engine table에 원래 행을 복사하며 알 수 없는 통계 형식은 거절한다. 출력은 checkpoint/DELETE mode·integrity·close·flush를 마친 독립 DB다. 숨겨진 rowid 별칭을 모두 가린 표나 출력 엔진이 원래 통계 표를 만들지 못하는 경우는 누락하지 않고 사본 만들기를 거절한다. 입력 WAL/SHM을 삭제하지 않는다. 기존 copyDatabaseConsistent는 새 private 준비 DB를 완성한 뒤 final로 옮겨 실패 시 이전 final을 먼저 지우지 않는다.

파일 교환 전에 캐시/보조 handle을 닫고 checkpoint 결과를 확인한다. 사용자 undo(`.before_import.*.bak`, 최근 3개)는 portable snapshot으로 따로 준비한다. 그 뒤 main을 다시 열지 않고 byte 동일 `.exchange-good-<uuid>.db`와 previous hash를 고정한다. undo를 내부 실패 복구의 사본으로 섞지 않는다.

exchange v1 키/타입·`prepared → publishing → published`·context 비활성화/dataset/history 효과 순서는 유지한다. JSON은 기존 `.exchange.json.tmp → .exchange.json` 이름으로 checked 저장한다. copy/rollback은 완성 준비 파일→checked rename이며 sidecar 제거 오류를 삼키지 않는다. 실제 열린 handle이 있으면 복구도 시작하지 않는다. 모르는 target hash는 계속 보존/차단한다. published 뒤 정상 추가 쓰기는 옛 사본으로 덮지 않는다. legacy v1의 서로 다른 previous hash를 새 기준으로 강제 수정하지 않는다.

첫 prepared journal 쓰기 중 종료로 tmp-only가 남으면 온전한 v1 prepared·원래 target hash/부재·previous-good hash가 맞을 때만 sync/rename으로 복구한다. moving/published tmp-only나 손상/불명 기록은 보존/차단한다. 정상 base 옆 tmp는 해당 교환 복구가 성공한 뒤만 정리한다. SIGKILL로 finally를 실행하지 못한 target/recovery의 `.file-storage-part`도 v1 journal·이긴 DB·dataset 복구를 검증한 뒤 해당 두 경로만 지운다. 알 수 없는 journal/target이면 부분 파일도 보존하고 차단한다.

## 계정 변경 두 구간과 공개 저장

확인/remote preflight와 저장 권한·위치 선택은 account admission/session/DB 배타 밖에서 실행한다. 새 변경만 app support `account-change-recovery[-staging]/UUID/backup.db`에 영구 private 사본을 만든다. G1에서 기존 admission→session→file/exchange 순서를 유지하고 owner/scope·동일 transaction fingerprint와 사본의 논리 동등성을 확인한다. 화면 확인과 공개 복사는 그 구간에서 하지 않는다.

G1을 해제한 뒤 별도 검증된 cache 사본을 기존 PublicFileStorage에 보낸다. API24~28 권한, 29 MediaStore, 30+ 직접 Documents, 실패 시 명시 선택/백그라운드 미저장 정책은 기존 module 정책이다. foreground UI context는 기존 notice host가 제공하고 자동 CSV는 이 context를 사용하지 않는다. 공개 취소/실패는 releaseBinding/reset을 호출하지 않는다.

G2는 새 guard를 얻어 owner/identity/fingerprint/connected_at/target/dataset/work_generation/auth/config revision/DB path+inode 및 전체 개인 DB fingerprint를 다시 비교한다. 다른 lease ID 자체는 비교하지 않는다. 자료가 바뀌면 옛 사본으로 현재 DB를 초기화하지 않는다. 이 검사부터 기존 v1 phase P/C/R/W/F 상태기계와 reset 완료까지 exchange 배타를 유지한다. phase backup은 plain permanent File 문자열이다. 기존 public File phase도 계속 읽고 API28 이하 필요한 접근 허용은 잠금 밖에서 확인한다. 완료 phase 참조/미연결 사본은 GC하지 않는다.

## Dart control ledger 격리

기존 process-life owner 확인 뒤 module의 beforeOpen을 SQLite open/reopen/create 전에 호출한다. main/WAL/SHM/journal의 존재·size/hash·목적 경로를 C1과 같은 v1 manifest로 기록하고 이동마다 검증/진행 기록한다. main 이름은 기존 `.lost.<wall-ms>`를 유지하며 sidecar도 같은 집합에 연결한다. close 실패를 삼키고 새 ledger를 만들지 않는다. 부분 이동/증명 가능한 prepared new-only는 owner 아래 재개하고, 모호한 상태는 보존/차단한다. complete archive를 확인한 뒤만 새 epoch를 만들 수 있다. native CampaignControl의 기존 .corrupt/owner IO 이관은 C4로 남긴다.

## 사용처 이관표

| 사용처 | 이전 | C2 이후 |
|---|---|---|
| database_snapshot | 실패 target 직접 delete, readOnly.transaction | module family cleanup, 명시 read snapshot, 독립 출력 close/sync |
| local_database_exchange | File write/rename/copy/delete, 준비되지 않은 rollback copy | DatabaseFiles v1 journal/atomic copy/rename/strict sidecar, exact good backup |
| LocalDb backup/upgrade/import/restore | 직접 copy/temp/delete, target delete 후 rename | module 준비/사본/publish/cleanup, checkpoint·close ACK·undo 분리 |
| account change | UI와 public backup이 admission 안 | 확인 밖, private G1 → public 밖 → fingerprint 재검증 G2, v1 File phase |
| Dart control ledger/process life | main-only rename 실패 삼킴, fd leak 가능 | 집합 manifest/시작 복구/owner 확인, 같은 append+OS lock IO module 위임 |
| community rebuild 준비 backup | 직접 mkdir/rename | module DB domain directory/rename, 기존 job backup ref 유지 |
| 설정의 고른 DB·sidecar | system temp 직접 copy | module permanent prepared input/atomic copy, pending 종료 때 own input만 정리 |
| AppStoragePaths.exportsRoot | legacy 생성 함수 | 읽기 경로 반환; 생성/실제 public 쓰기는 PublicFileStorage |
| plate worker/headless 종료 | SQLite lifetime과 파일 작업 분리 | worker finally/실제 close ACK까지 connection protection |

Dart 임시 허용 43개를 제거하고 native C 63개는 byte 그대로 둔다. C3/C4의 business schema/sequence/lock inode/owner TTL/형식을 바꾸지 않는다. 수정 전 rowid 손실·잠금 안 확인 시험과 실제 SQLite에 대한 별도 Dart VM SIGKILL 종료, 부분 실패·반복 복구·두 isolate 연결 차단을 검증한다. 실제 Android/filesystem/API36·전원 손실은 C5 출고 게이트이며 host process exit를 전원 손실로 세지 않는다. C2 검수 통과 전 C3는 금지한다.

## engine 종료와 lease (2026-11-08)

실폰(폴드)에서 첫 화면에서 뒤로 가기를 누른 뒤 같은 프로세스에서 앱 화면이 다시 열리자 개인 DB를 열지 못해 게이트가 `local_db_unavailable`로 막혔고 재시도로 풀리지 않았다.
없어진 engine이 쥔 연결 lease가 남은 상태에서, `LocalDbService._open`이 **열 때마다** exchange(range1 배타)를 요구했기 때문이다.

- **detach는 실제 닫기 확인이 아니다.** sqflite_common_ffi는 SQLite를 helper isolate에서 돌리고, 부모(engine root isolate)가 끝나도 helper는 handle과 미완료 transaction을 쥘 수 있다(`test/storage/ffi_helper_outlives_owner_test.dart`, Reviewer(sol) 재현). Flutter embedding은 플러그인 detach를 Dart 종료보다 **먼저** 부른다. 그래서 detach 때 lease를 풀지 않는다(`DatabaseDetachSafetyReviewTest`). `DatabaseBridge.detach`는 lease를 남긴 engine으로 표시만 하고, Busy 진단이 `*_detached`로 보인다.
- **평상시 열기는 공유 연결 권한만 쓴다**(`LocalDbService._openOrdinary`). 연결 권한(range1 공유)을 쥔 채 파일이 있고 `.exchange.json`/`.exchange.json.tmp`가 없음을 확인한 뒤 version 없이 열어 `user_version == dbVersion`이면 그대로 쓴다. 그동안 다른 쪽이 교환을 시작하거나 진행 중일 수 없다(교환은 range0·range1 배타). 새 파일·복구 기록·버전 차이(변환·초기화·생성)·격리 복구 필요·그 밖의 실패는 지금처럼 exchange 경로로 연다. 그 조건에서 exchange 경로 본문(recover·migrate·reset)은 아무것도 하지 않으므로 결과가 같다.
- 열 때마다 하던 효과 보기(view) DROP/CREATE는 정의가 같으면 건너뛴다. 매번 본 DB 스키마 쓰기 잠금이 필요해, 남은 미완료 쓰기가 있으면 평상시 열기가 잠금 대기로 실패했다.
- 남은 lease가 있는 동안 막히는 것은 교환이 필요한 일(백업 복원·서버 DB 가져오기·계정 변경 자료 비우기·옛 버전 변환)뿐이고 "지금은 자료를 사용 중이라 이 작업을 할 수 없어요"로 안내한다(풀릴 때를 약속하지 않는다). 그 연결의 실제 닫기 확인(dbRelease)이 오면 같은 프로세스에서 다시 가능하다.
- 부수 효과: 백그라운드 작업이 개인 DB를 열 때 메인 화면의 연결을 닫게 하던 drain 요청이 평상시에는 생기지 않는다.
- 닫기(`closeDatabase`)는 lease 확인이 실패해도 진행한다. 거절하면 handle과 lease가 프로세스 끝까지 남는다.
- 진단: Busy details(막힌 단계·range·보유 현황 종류×self/other/detached·최대 나이 초)와 `SR_U2 {"event":"localDb"}`, engine 종료 때 `SR_U2 {"event":"dbLease","stage":"engine_detached","orphaned":n}`.
