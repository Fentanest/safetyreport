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

## 고아 연결 회수 (B단계, 2026-11-08)

- **사실(실기기 S20·소스):** engine destroy는 root isolate만 끝낸다. sqflite_common_ffi helper isolate는 살아남아 SQLite handle·미커밋 transaction을 쥔다. helper가 끝날 때에만 그 isolate의 NativeFinalizer가 `sqlite3_close_v2`를 부른다(onExit 전에). 주의: engine `runtime/dart_isolate.h:45–46·147–148` 주석 "When the root isolate dies, all isolates in its group are terminated"는 이 버전(af7e796e)·Dart VM(b530c21f)의 구현과 다르다 — 구현은 root만 `Dart_ShutdownIsolate`하고 group은 마지막 isolate가 끝날 때만 내린다. 주석을 믿고 detach 때 lease를 풀지 않는다.
- **(a) 고아를 만들지 않기:** 앱이 스스로 닫는 곳(첫 화면 뒤로·X, 필수 업데이트 화면 뒤로, 보안 저장소 복구 '앱 종료', main `_exit`)은 `AppExit`이 `LocalDbService.closeDb()`의 실제 닫기 확인을 최대 3초 기다린 뒤 닫는다. 백그라운드 작업이 DB를 쓰는 중이면 빠른 확인이 불가능하므로 기다리지 않는다. 넘기면 예전처럼 닫는다.
- **(c') 회수:** 각 engine의 helper 요청 port를 그 engine의 lease 소유자 UUID 이름으로 `IsolateNameServer`에 등록한다(`OwnerHelperPortServer`, lookup은 항상 null — engine마다 helper 하나는 그대로). 연결 lease는 열기 응답 뒤 helper의 db id로 표시한다(`dbTag`), `readActivity` 연결은 handle 없는 표시(`activity`).
  - 교환(`dbExchange`)·drain·연결이 Busy이거나 SQL이 잠금 오류(SQLITE_BUSY/LOCKED)로 끝나면 `DatabaseStorage.reclaimOrphans`(앱 `OrphanDbRecovery.reclaim`)를 한 번 부른다(프로세스당 한 번에 하나).
  - native `detachedOwners(family)`: 없어진 engine마다 handle id 목록과 `provable`(표시 안 된 연결=열기 도중, 또는 drain/exchange=교환 도중이면 false).
  - provable인 owner마다: 이름으로 helper port 조회 → ping 2초 → 그 helper에 `closeDatabase(id)`(handle마다 2초, 미커밋 transaction은 rollback; "not found"는 이미 닫힘) → 모두 확인되면 native `releaseDetached(owner, family)`가 그 owner의 그 family lease만 해제(쓰기 → 연결). 살아 있는(attached) owner·다른 family·provable 아닌 owner는 native가 거절한다. 실패하면 그대로 둔다(다음 Busy에서 다시 시도).
  - 해제했으면 막혔던 단계를 한 번 더 시도한다. 진단 `SR_U2 {"event":"dbLease","stage":"orphan_closed"|"orphan_kept","owners","handles","skipped","ms"}` — 이름·경로·계정 없음.

## B2-1 회수 기반 (2026-11-08, Astra `astra-orphandb.md` B2 / 구현 방식 결정 (가))

c202d49b 검수 반려(activity·미완료 cursor를 helper ACK로 덮음, 회수 조정 범위)와 Astra 재설계에 따른 첫 묶음이다. **B2-1 단독은 B2 완료가 아니다**(B2-2 raw worker, B2-3 pending·borrowed·scope 복구가 남음).

- **고정 사본:** `third_party/sqflite_common_ffi`(2.4.3, 원본 해시·라이선스·`SR_PATCHES.md`), `pubspec.yaml` `dependency_overrides`. 업그레이드 없음(lock은 이 패키지 source만 바뀜).
- **helper 안(패치 P1~P6):**
  - close는 모든 cursor statement를 먼저 닫는다(정상 close·AppExit·회수 공통).
  - open 응답에 helper host id. 열기 도중 수를 센다.
  - `srQuiesceClose(operationId, family, ids)`: 그 family의 새 open·대상 handle의 SQL을 거절하고, 실행 중 statement 뒤에 닫는다. 버려진 transaction 뒤 대기 SQL은 실행하지 않고 취소한다.
  - 영수증(`closed`/`closed_before`/`unknown`)을 operation id별로 보관한다(같은 id 재요청 = 같은 영수증, "not found"는 증거 아님).
  - spawn 직후 첫 요청 전에 control port·terminate capability를 helper에 등록한다(onExit 기반. 자동 회수는 kill을 쓰지 않는다).
- **native(`DatabaseBridge`):**
  - write lease는 그것을 얻은 connection을 부모로 기억한다.
  - handle 태그는 `handle:<host>:<id>`.
  - `dbReclaimClaim`: family별 프로세스 공용 claim. 살아 있는 claimant면 Busy. claimant engine이 없어졌으면 **같은 operation id**로 인계. timeout으로 아무것도 풀지 않는다.
  - `dbReclaimFinish(claimId, owner, family, host, closedIds)`: 현재 claim·detached owner만 처리한다. 그 host의 그 id handle connection과 그 위의 write만 반환한다(옛 claim id·live owner·다른 host·activity·열기 도중·drain/exchange는 그대로).
  - `dbReclaimDone`·`dbReclaimResult`로 family별 결과를 남긴다.
- **회수 흐름(`OrphanDbRecovery`):**
  1. claim
  2. detachedOwners
  3. owner별 helper ping → `srHost`
  4. 그 host의 handle id로 `srQuiesceClose`
  5. 영수증의 closed id만 finish
  6. claim 해제(실제 반환 건수 기록)

  같은 owner에 activity(번호판 raw worker 등)가 남아도 helper writer는 닫혀 일반 쓰기는 회복되지만, activity 보호는 남아 파일 교환은 계속 거절된다.
- **SQL 자동 재시도:** 아무것도 하지 않고 잠금에 걸린 문장만 한 번 한다(autocommit 단일 문장, BEGIN). transaction 안·batch는 재시도하지 않고 호출자에게 돌려준다(중복 쓰기 방지).
  - 수정 1회차(Reviewer(sol) b21-c97b3db0 P1): "단일 문장"을 SQL 문자열로 확인한다(`isSingleSqlStatement`: 문자열·이름 따옴표·주석 밖의 `;` 뒤에 다른 문장이 있으면 여럿). 한 호출에 문장이 여럿이면 앞 문장이 이미 커밋됐을 수 있어 재시도하지 않는다. trigger 본문처럼 `;`가 든 문장도 여럿으로 보아 재시도하지 않는다(안전 쪽). 재시도 대상 메서드는 execute·insert·update·query, cursor 진행 중은 제외. SQLite 문서대로 transaction 밖 단일 문장이나 BEGIN의 BUSY는 효과 없이 실패한 것이라 다시 실행할 수 있다.
- **기다린 caller (수정 1·2회차, P2):** claim을 요청하기 **전에** family 결과(native `dbReclaimResult`: 끝난 실행마다 1씩 오르는 `revision`과 줄지 않는 누적 반환 수 `releasedTotal`, host는 IsolateNameServer 회차 이름)를 받아 둔다. 기다린 뒤 claim을 얻으면 그 사진보다 새 revision이 있고 인계가 아닐 때 기다린 caller가 끝낸 것으로 보고, 누적 반환 수가 늘었으면 true(한 번 더 시도할 만함)로 답한다. 이 claim은 released=-1로 닫아 결과를 덮지 않는다(Busy 응답 직후에 끝난 회수도 놓치지 않는다, 2회차). **인계받은 claim(같은 operation id, takeover)이나 결과를 모르면 회수를 직접 이어서 한다** — helper가 같은 operation id에 보관한 영수증으로 답하므로 중복 close가 없다. 0건으로 claim만 닫지 않는다.
- **같은 실제 파일 (수정 1회차, P2, 패치 P2b):** helper의 family 비교는 실제 파일 경로(symlink 해석, 아직 없는 파일은 디렉터리 해석)로 한다. 별칭 경로로 연 handle도 quiesce 대상이 되고, 별칭 경로의 늦은 open도 거절된다.
- **종료 관찰자 (수정 1회차, P2, Astra 구현 방식 결정 2, 패치 P6b):** 프로세스에 하나인 관찰 isolate(`HelperExitObserver`, 이름 `sr.helper_exit_observer`)가 helper마다 onExit를 받아 둔다. `createIsolate`가 helper를 돌려주기 전(첫 open 전)에 `OwnerHelperPortServer.srHelperSpawned`가 그 helper의 host id와 control port를 관찰자에 등록하고, 같은 control 채널의 ping 응답으로 listener 설치를 확인한다. 관찰자는 어느 engine root에도 묶이지 않으므로(engine을 없애도 spawn한 isolate는 남는다) helper가 engine과 회수 caller보다 늦게 끝나도 기록이 남는다. 회수 때 owner의 **handle host마다** 관찰자에 묻고, `exited`로 기록된 host의 handle은 owner의 지금 helper가 응답하든 말든 모두 닫힌 것으로 finish한다(수정 2회차: 같은 owner가 끝난 helper A와 새 helper B를 함께 남긴 경우 A도 반환, B는 B의 영수증으로). 나머지 host는 응답하는 helper의 영수증으로만(종료한 isolate의 native finalizer가 statement·handle을 닫는다 — fd 0 시험). 포트 소실·kill 요청·timeout·관찰자에 없는 host(`unknown`)는 증거가 아니며 보호를 유지한다. 관찰자가 사라지면 기록도 없으므로 보호 유지. 자동 회수는 여전히 kill하지 않는다.

## B2-2 raw worker 관리 (2026-11-08, Astra 구현 방식 결정 3)

- **대상:** `PlateGroupSql.selectAsync`(lib의 유일한 raw sqlite3 open). 결과·`normalize_plate` UDF·readOnly 의미는 그대로다.
- **순서:**
  1. 등록: 이 engine의 helper `srRawRegister` → `(host, workerId)`. 아직 아무것도 실행·open 안 함.
  2. 보호: `readActivity(…, workerHost, workerId)` — native activity lease가 `activity:<host>:<workerId>` 태그와 **같은 호출**로 생긴다(틈 없음).
  3. 실행 허가: `srRawStart` — helper가 worker를 직접 spawn하고 onExit 수신기를 먼저 단다.
  4. worker: open → select → `closeAll` → 닫힘 성공 여부를 helper에 보고(자기 close 영수증).
- **engine이 사라져도:** helper가 worker 상태(registered/running/closed/close_failed/exited/cancelled)를 보관한다. 회수자는 `srRawSettle`로 묻는다(registered는 cancelled로 바꿔 늦은 start를 거절). closed/exited/cancelled인 worker의 activity lease와 그 위 write만 `dbReclaimFinish(closedWorkers)`로 돌려받는다.
  - running이면 보호를 유지한다(자동 회수는 kill하지 않는다).
  - plain activity(관리되지 않는 guard, 예: `_openOrdinary` 검사)는 B2-3까지 미증명으로 남는다.
- **명시 중단(수정 1회차):** worker는 entry를 실행하기 전에 helper에 시작 허가를 묻는다. 그 전에 받은 stop(spawn 대기 중 포함)은 취소로 답해 worker가 아무것도 열지 않고 끝난다(관찰된 onExit). 실행 중의 stop은 **SQL 중간에 죽이지 않는다**: 즉시 kill은 FFI open/prepare와 native finalizer 연결 사이에 걸리면 파일을 연 채 끝나는 일이 있었다(종료가 관찰돼도 fd가 남음, `b22r3/immediate-kill-leak.log`). 그래서 kill은 worker의 다음 이벤트에서 효력이 나며(동기 entry가 자기 연결을 닫은 뒤), stop은 그 close 영수증과 종료를 기다린다. kill 요청만으로는 증거가 아니다. 제품 경로는 stop을 쓰지 않는다(조회는 끝날 때까지 보호 유지).
- **결정(2026-11-09, 총괄): 즉시 kill은 종료 증거로 쓰지 않는다.** FFI open/prepare와 finalizer 연결 사이에 걸린 kill은 fd를 남긴다(위 증거). `srRawStop`은 worker의 다음 이벤트(자기 close 뒤, 또는 시작 허가 대기 중)에만 효력이 나고, 보호는 worker의 close 영수증이나 관찰된 onExit까지 유지한다. 제품 경로는 stop을 쓰지 않는다. 같은 결정을 `third_party/sqflite_common_ffi/SR_PATCHES.md`에 적었다.
- **close 실패 보고 뒤 종료(수정 1회차):** worker가 `closed:false`를 보고한 뒤 실제 종료가 관찰되면 `exited`로 바꿔 기록한다(종료한 isolate의 native finalizer가 남은 연결을 닫는다). 회수자는 그 worker 보호를 돌려받는다.
- **close 실패 보고는 종료까지 답하지 않는다(수정 2회차, P7b):** worker가 `closed:false`를 보고하면 helper는 그 worker의 관찰된 onExit까지 `srRawStart`의 답(오류·rows)을 미룬다. 살아 있는 caller의 `readActivity`가 오류를 받자마자 guard를 풀어, 열린 raw 파일 앞에서 교환이 허용되던 틈을 막았다. 시간 제한은 두지 않는다(살아 있는 worker는 보호 유지).
- **helper 종료 기록과의 관계(B2-1 수정 1회차 위에 다시 얹음):** 종료 관찰자의 helper `exited` 기록은 그 helper의 SQLite handle만 증명한다. helper가 spawn한 raw worker는 별도 isolate라 helper가 끝나도 살아 있을 수 있으므로, 그 activity 보호는 worker 자신의 close·onExit 영수증 없이는 풀지 않는다.
- **관리 helper가 없을 때**(host 시험, helper가 아직 없을 때): 예전 비관리 경로로 실행한다(plain guard, fail-closed).

## B2-3 열기 도중·borrowed·교환 scope 회수 (2026-11-09, Astra 구현 방식 결정 4·4.5)

B2-1/2에서 미증명으로 남긴 정상 경로(열기 도중 connection, `_openOrdinary`의 plain activity, exchange scope의 borrowed handle, drain/exchange)를 회수 가능하게 했다. B2-1·B2-2·B2-3을 합쳐야 B2 후보다(출시 게이트는 Astra 7절 그대로).

- **open 예약(패치 P8):** 모든 coordinated open은 먼저 helper에 `srOpenReserve` → `(host, reservation)`. native lease는 그 예약으로 **같은 호출에서** 태그된다(`dbConnect role=pending` → `pending:<host>:<rid>`). open 요청에 `srReservation`을 실어 보내고, helper는 생성 지점에서 `opened`+db id(또는 `reused`/`failed`)를 기록한다. 응답이 오면 lease를 `handle:<host>:<id>`로 바꾸고(같은 host만 허용) 예약을 지운다. 응답 유실·`dbTag` 전 종료에도 helper 장부에 남는다.
- **`_openOrdinary` scope:** 검사 guard와 그 안의 한 번의 open이 예약 하나를 함께 쓴다(guard 태그 `scope:<host>:<rid>`, open은 zone으로 같은 예약). scope가 끝나면 예약을 지운다.
- **borrowed handle:** exchange scope 안의 open은 자기 lease가 없으므로 native에 `dbBorrow`로 exchange 아래 기록(`Borrowed`, 태그 pending→handle). 정상 close·재사용·오류 때 기록을 지운다.
- **회수:** owner의 helper에 `srSettleOpens` — `reserved`는 `cancelled`(늦은 open 거절), `cancelled/failed/reused`는 닫힘, `opened`는 그 db id를 닫기 대상에 넣고 영수증으로 닫히면 예약도 닫힘. `dbReclaimFinish(closedReservations)`가 그 예약의 pending/scope lease(borrowed 포함)만 반환한다. B2-1 종료 관찰자에 `exited`로 기록된 host의 handle·예약(borrowed 포함)은 owner의 지금 helper가 응답하든 말든 host마다 반환한다. exchange가 있는 owner에서 아무 finish도 없었으면 빈 finish를 한 번 보내 drain만 남은 경우를 풀어 준다.
- **drain/exchange (4.5 순서):** 옛 자원 종료(위) → **파일 실행열 barrier**(engine 종료 처리 `detachAfterQueue`가 그 engine의 파일 실행열 맨 뒤에서 detach한다; 그 전까지 owner는 attached라 회수·finish·인계 모두 거절) → borrowed가 모두 증명되면 `dbExchangeAdopt`로 drain+exchange를 **해제하지 않고 회수 engine에 넘김**(그 사이 다른 open 불가) → 그 보호 scope(`withAdoptedExchange`)에서 `LocalDatabaseExchange.recover`로 교환 기록 복구 → scope를 정상 해제해 일반 admission 재개. borrowed가 남거나 복구가 거절되면(불명확 기록 = 기존 무결성 정책대로 중단) 보호와 기록이 남는다. exchange 없이 drain만 남은 owner는 파일 작업 전이므로 finish가 drain을 푼다.
- 시험: host `test/storage/b23_scope_test.dart`, Kotlin `OrphanReclaimBridgeTest`(예약·borrowed 인계·drain만·파일 실행열 barrier).
- **수정 1회차(Reviewer(sol) b23-0dcb5821):**
  - **exchange 안 raw/activity도 장부에(P1):** exchange scope 안의 `readActivity`(번호판 raw worker, `_openOrdinary` 검사 guard)도 native에 `dbBorrow(role activity)`로 그 exchange 아래 기록한다. 태그는 `activity:<host>:<worker>` 또는 `scope:<host>:<rid>`이고, 그 worker의 close·onExit 영수증(또는 예약 settle)으로만 반환된다. helper 식별이 없는 borrowed 자원(예약 없는 open, 관리되지 않는 activity)도 태그 없는 `Borrowed` 기록을 남긴다. 그 기록은 살아 있는 소유자만 풀 수 있어서, 남아 있으면 인계가 거절된다(fail-closed).
  - **복구 거절 뒤에도 보호 유지(P1):** 넘겨받은 scope는 교환 기록 복구가 **성공했을 때만** 끝나고 drain/exchange를 푼다(`withAdoptedExchange`). 복구가 거절되거나 오류가 나면 scope를 연 채로 두어 일반 admission은 계속 막힌다. 같은 family의 다음 회수(일반 사용 중 Busy에서 불림)가 같은 보호 아래 복구를 다시 시도한다. 성공하면 scope가 끝나고 admission이 재개된다. 진단 `SR_U2 dbLease stage=exchange_recovery_held`.
  - **끝난 root의 helper 정리(P2, 패치 P9):** helper는 자기를 만든 isolate를 지켜본다. 그 isolate가 끝났고 아무것도 쥐고 있지 않으면 바로 끝난다. 끝난 기록만 남았으면 마지막 요청 뒤 2초에 끝난다. 열린 handle·열기 도중·예약·실행 중 worker가 있으면 남는다(회수가 먼저 닫는다). 종료 관찰자는 그 종료를 기록하고, owner 이름 등록이 그 helper를 가리키면 지운다.
  - 시험용 스위치 `DatabaseStorage.debugNativeBridge`(기본 false): host 시험에서 native bridge 분기를 mock 채널로 돌린다.

## B2-4 끝난 engine의 helper 자기 정리 (2026-11-09, Astra 'P10 판단' 수정 채택, 패치 P10)

S20 14번(엔진 반복 생성·종료)에서 끝난 engine의 helper가 community.db 등 다른 DB를 쥔 채 남아 helper·fd가 회차마다 늘었다. 회수는 개인 DB family만 닫기 때문이다. B2-4는 **자기 정리와 native lease 반환을 분리**한다.

- **시작 확인(계약 1):** helper를 만든 isolate의 control port를 spawn 인자로 넘긴다. helper는 그 isolate의 종료 수신기를 등록하고, 같은 control 채널의 immediate ping 응답으로 등록을 확인한 뒤에야 요청 포트를 내준다. 그 전에 만든 isolate가 끝나거나 답이 없으면 아무것도 허가하지 않은 채 끝나고, `createIsolate`는 실패한다(멈추지 않음).
- **자기 정리(계약 3~5, Android 기본):** 만든 isolate가 끝나면 그 첫 동기 단계에서 helper 전체를 막는다. 새 open·예약·SQL·cursor·raw 등록·시작을 받지 않고, transaction 뒤 대기 작업도 실행 직전에 다시 검사한다. 이어서 외부 회수와 **같은 close**(전역 lock으로 직렬화, 이미 닫힌 것은 closed_before)로 모든 handle을 닫는다: 개인·데모·community·in-memory·ATTACH, 미커밋 롤백, cursor finalize. raw worker는 등록만 된 것은 취소, gate 전은 gate에서 취소, 실행 중은 자기 close나 실제 종료까지 기다린다(죽이지 않음).
- **밖으로 넘기는 증거(계약 6):** 끝나기 전에 `{closedIds, reservations, workers}`를 종료 관찰자에 넘기고 수락을 받는다. 수락이 없으면 영수증을 가진 채 남는다. 관찰자는 이 준비 기록과 실제 helper 종료를 따로 둔다. 회수의 종료 경로는 handle·예약은 host 종료로, **raw worker는 준비 기록에 끝남이 적힌 것만** 반환한다. 준비 기록 없는 비정상 helper 종료로는 worker를 반환하지 않는다.
- **반드시 도는 회수 시점(계약 7):** 새 engine의 helper가 처음 생길 때 개인 family(일반·데모)를 회수한다(`reclaimAtEngineStart`). 끝난 engine들의 native lease가 Busy 없이 다음 engine 시작에서 반환된다. 이어서 어떤 lease도 가리키지 않는 종료 기록은 관찰자에서 지운다(지우는 기준은 아래 통합 검수 수정 ③). 마지막 engine이 끝난 뒤 다음 engine이 없으면 그 lease는 다음 시작까지 남는다(증거는 있음).
- 외부 회수는 그대로 claim·영수증을 따른다. 자기 정리는 lease 반환·교환 인계를 직접 허가하지 않는다. drain/exchange는 파일 실행열 barrier와 adopt→복구 절차를 그대로 거친다.
- host 기본값은 자기 정리 끔(`srSelfCleanupOnCreatorExit`, P9 helper)이다. 외부 회수 시험이 "끝난 engine의 helper가 자원을 쥔 채 남는" 상황을 그대로 쓰도록 하려는 것이다. B2-4 시험은 engine isolate에서 켠다.
- **B2-3 수정 2회차(Reviewer(sol) 재검수 c781de7c, B2-4 위):**
  - **P9 helper도 증거를 넘기고 끝난다(P9b):** 자기 정리를 끈 helper(host 기본)도 끝나기 전에 닫은 handle·예약·raw worker 상태를 종료 관찰자에 넘기고 수락을 받는다. 수락이 없으면 영수증을 가진 채 남아 나중에 다시 시도한다. 2초 유예 종료가 끝난 raw worker의 유일한 닫힘 영수증을 버리던 문제를 막는다. helper 종료 자체는 여전히 worker 증거가 아니다.
  - **복구 성공은 scope가 끝난 뒤에:** 넘겨받은 scope의 복구가 성공해도, drain/exchange 해제까지 끝난 뒤에야 성공을 알린다. caller의 한 번 재시도가 아직 drain이 남은 때에 쓰이지 않는다. 해제가 실패하면 그 scope 상태(같은 토큰)를 남기고 다음 회수에서 다시 시도한다(아래 통합 검수 수정에서 '남은 해제만'으로 바뀜).
  - **비개인 DB writer:** B2-4 자기 정리(Android 기본)가 끝난 engine의 helper가 쥔 모든 DB(community 포함)를 닫는다. host 기본(P9 helper)에는 해당하지 않는다.
  - **회수 중 helper 종료:** 자기 정리를 마친 helper가 회수 대화 도중 끝나면, helper가 답하지 않은 경우에 한해 종료 관찰자의 기록을 잠깐(최대 `step`) 기다렸다가 종료 증거로 이어 간다. 이미 닫힌 자원에 대해 "회수 0"으로 답하지 않는다.
- **B2-3·B2-4 통합 검수 수정(Reviewer(sol) 62b8e296, P2 다섯 건):**
  - **① 일부만 해제된 scope:** 넘겨받은 scope가 끝난 뒤(기록 복구·handle 닫힘)에는 해제만 남는다. `DatabaseStorage`가 exchange 토큰별로 "끝남·exchange 해제됨"을 기억하고, 재시도(`finishAdoptedExchange`)는 **남은 토큰만** 해제한다. 이미 해제된 exchange로 복구를 다시 시작하지 않는다(그러면 `database_lease_missing`으로 영원히 실패했다). 모두 해제된 뒤에만 성공이다.
  - **② raw worker 닫힘 기록:** `readActivity`는 guard·연결·borrow 기록이 native에서 모두 해제된 뒤에만(또는 native가 아무것도 허가하지 않았을 때) `onReleased`를 부른다. `PlateGroupSql`은 그 뒤에만 helper의 worker 기록을 지운다. 해제가 실패하면(조회 결과와 상관없이) 닫힘 기록을 남겨, engine이 끝날 때 helper가 넘기는 증거에 들어간다.
  - **③ 종료 기록 정리 기준:** "detached 목록에 없음"은 "어떤 lease도 이 host를 가리키지 않음"의 증거가 아니다(파일 실행열 barrier 전의 owner는 attached라 목록에 없다). native `dbReferencedHosts`가 모든 owner(attached 포함)·모든 family·exchange 아래 borrow 기록의 lease tag에서 host를 모으고, barrier를 기다리는 engine 수와 진행 중 claim 수를 함께 준다. 지우는 것은 **native에 묻기 전에 이미 종료된 host** 중 어떤 lease도 가리키지 않는 것뿐이고, barrier 대기 engine이나 claim이 하나라도 있으면 아무것도 지우지 않는다. (plugin detach 표시는 root isolate가 끝나기 전에 일어나므로, 이미 종료된 host의 engine은 barrier 대기로 세어지거나 대기열 호출이 모두 반영된 뒤다.) native에 물을 수 없는 source(host 시험 모델)는 이 프로세스의 회수가 영수증을 넘긴 host 중 owner가 더 이상 목록에 없는 것만 지운다.
  - **④ 관찰자 확인 실패:** 종료 관찰자가 watch를 거절하거나 증거 포트 설정을 확인하지 않으면 helper 생성이 실패한다(패치 P10b). 이름을 지우고 아무것도 허가하지 않은 helper를 끝낸 뒤 `sr_helper_observer_failed`로 열기가 실패하며, 다음 요청이 다시 시도한다. 관찰자용으로 만든 helper는 증거 포트가 없으면 빈 기록일 때만 넘김을 마친 것으로 본다.
  - **⑤ 첫 일반 열기의 예약:** 설치 직후 첫 `LocalDbService.db`처럼 helper가 아직 없을 때도 `OwnerHelperPortServer.ensureCurrent`가 먼저 helper를 만든다(관찰자 확인 포함). owner helper가 있는 factory에서는 예약 없이 native guard를 받지 않는다. helper나 예약을 얻지 못하면 guard 없이 교환 경로가 판단한다. owner helper가 없는 factory(host)만 예전처럼 일반 guard를 쓴다.
- **재검수 50b3b8dc 수정(helper 준비 상태, 패치 P10c):** helper 생성은 시작되자마자(아무것도 띄우기 전) `OwnerHelperPortServer`에 알려지고, 결과는 하나의 Future로 받는다. 요청 포트(`currentPort`)와 포트 이름은 외부 watch·증거 포트 확인까지 끝난 **준비 완료 때만** 공개한다. 생성 중에 오는 호출(`ensureCurrent`, 번호판 조회, 첫 일반 열기)은 모두 같은 결과를 기다리고, 실패하면 모두 실패한다(다음 요청이 새로 만든다). 생성이 어느 단계에서 실패했든(spawn, ffiInit, creator watch, 관찰자) owner helper 생성이 있었던 요청은 실패로 끝나며, owner helper가 없는 factory로 오인해 예약 없는 guard를 받지 않는다. null은 owner helper 생성이 아예 없었던 경우(host factory)뿐이다. FFI 계층은 isolate마다 helper 하나를 두므로 이 상태도 그 isolate의(설치된 factory의) helper 기준이다.
- **B2 게이트 보완 — close 실패(패치 P10d, 별도 커밋):** helper가 handle을 닫다가 실패해도 나머지 handle은 계속 닫는다. 실패한 handle은 열린 채 남고, 닫힘으로 보고하지 않으며 `closeFailed`에 따로 적는다. 외부 회수(`srQuiesceClose`)는 그 handle을 `close_failed`로 답하고 그 영수증을 저장하지 않는다(같은 작업을 다시 보내면 다시 닫아 본다). 회수는 `close_failed`를 닫힘으로 세지 않으므로 그 lease와 교환은 그대로 묶여 있다. 자기 정리는 증거를 넘긴 뒤 평소처럼 끝나며, 그 실제 종료(isolate의 native finalizer가 오래 열린 handle을 닫음)가 그 handle의 증거가 된다. 예전에는 실패가 `srSelfClose` 밖으로 던져져 helper isolate가 처리되지 않은 오류로 죽었고, 증거(raw worker 영수증)를 넘기지 못했으며 남은 handle을 직접 닫지도 않았다. 시험용 장치 `srDebugFailClose`는 assert가 켜진 debug 빌드에서만 동작한다.
- **B2 기기 보완에서 고친 두 가지(S20, 원문 `s20-b6`):**
  - **교환 기록의 덜 써진 첫 기록(`2b426edc`):** journal은 `<journal>.tmp`에 쓰고 flush한 뒤 이름을 바꾼다. 첫 기록을 쓰는 도중에 engine이 끝나 빈(또는 잘린) `.tmp`만 남고 journal이 없으면, 게시는 아직 아무것도 바꾸지 않은 것이다(게시는 첫 기록을 기다린 뒤에야 dataset·파일을 바꾼다). 그래서 그 기록만 버리고 원래 자료로 연다. 예전에는 이것을 모르는 기록으로 보고 매번 실패해, 넘겨받은 교환이 계속 묶이고 앱이 DB를 열 수 없었다. 완전한 미지 형식 기록과 잘린 journal은 그대로 막는다.
  - **중복 재계산 임시 폴더(`07fa6028`):** Android의 `Directory.systemTemp`는 code_cache라 native 파일 저장의 private 경로가 아니다. 중복 재계산(복원 뒤 포함)은 `DatabaseFiles.temporary`(앱 cache)에 임시 폴더를 만든다.


### iOS owner 기반 구현 경계

Darwin은 `native/sr_storage.c`가 포함하는 `sr_coordinator.inc` 한 사본을
제품 플러그인과 FFI worker가 공유한다. owner는 임의 64비트 ID이며 admission
작업마다 별도 ticket을 발급한다. detach는 admission을 닫고 마지막 ticket
완료 뒤 detached로 표시한다. registrar publish가 detach callback을 연결한다.
이는 SQLite close ACK가 아니므로 connection/activity/exchange lease는 남는다.

slot은 owner, pinned root와 상대 lock 경로, 확인한 lock inode로 식별한다.
같은 owner의 range별 참조만 합치고 다른 owner는 독립 OFD를 사용한다.
connection은 range 0 공유→1 공유→0 해제, drain은 0 배타, exchange는
connection이 사라진 뒤 1 배타, activity는 connection 아래 range 2를 사용한다.
부모는 자식이 남으면 release를 거절한다. lock 파일은 release 때 unlink하지 않는다.
모든 OFD 호출은 nonblocking이며 C mutex를 비동기 대기 중 보유하지 않는다.

`DarwinOwnerBarrier`는 비동기 작업 전체를 ticket으로 감싸는 도구다.
이 기반만으로 제품 DB admission을 허용하지 않는다. helper의 reservation/tag,
실제 SQLite close receipt, orphan claim/adopt, quarantine/첫 생성 검증은
제품 DB open 차단을 해제하기 전에 연결해야 한다. 죽은 IO worker의 checked
handle 정리도 아직 이 ticket 도구가 증명하는 범위가 아니다.

제품 `DarwinStoragePlatform`의 identity와 `_DarwinFiles`의 각 공개 작업은
환경에서 확인한 해당 engine의 owner ID로 `DarwinOwnerBarrier.run`을 호출한다.
ticket은 비동기 검증·worker IO·최종 close까지 유지된다. 입구가 닫힌 owner는
새 작업을 접수하지 못한다. 이 범위는 file-operation barrier이며 장기간 열린
SQLite connection이나 비정상 종료 worker의 잔여 FD에 대한 close receipt는 아니다.


### 코드 대조 정정 — iOS 실제 SQLite 연결

초기 iOS 구현의 "owner coordinator 부재로 모든 DB open 거절" 경계는
현재 별도 iOS initializer와 필수 db* 계약 연결로 대체되었다. owner helper의
reservation 없는 일반 open은 계속 거절한다. `lib/services/darwin_sqlite.dart`가
같은 bundled native asset의 NOFOLLOW open과 FULL/fullfsync/checkpoint_fullfsync
설정·readback을 수행한다. Android initializer의 기존 함수 본문과 host 기본 선택은
유지하며 iOS만 native reclaim/creator-exit 정책을 설치한다.

일반 open은 quarantine을 검사하되 복구하지 않는다(`recover:false`). 미완료
exchange journal이나 orphan sidecar가 있으면 새 빈 DB로 바꾸지 않는다. 격리
복구와 파일 변경은 exchange 권한 아래에서 진행한다. 실제 두 engine detach,
비정상 IO worker FD 정리, VFS trace 및 전체 복구 시험이 끝나기 전에는 S1b/S1c
전체 완료로 판정하지 않는다.


### iOS file-worker 실제 종료와 SQLite receipt의 분리

`sr_io_workers.inc`는 open과 같은 C 호출에서 checked FD를 worker에 귀속한다.
독립 observer가 실제 worker exit를 관찰한 뒤에만 reap하고, actual creator exit와
모든 file-worker FD receipt가 모여야 남은 file-operation ticket을 완료한다.
그 과정은 SQLite connection/activity/exchange lease를 해제하지 않는다.
close 결과가 불확실하면 새 admission을 차단하고 프로세스 재시작 복구를 기다린다.
observer의 cross-engine 메시지는 controlPort·기본 자료형만 사용한다.

root의 F_GETPATH가 등록 당시 이름과 달라지면 ESTALE로 막는다. helper는
reservation의 owner·host·id·root inode를 재확인한다. DB가 없는데 미완료 사본이나
알 수 없는 가족 파일이 남으면 새 빈 DB를 만들지 않는다. 검증한 quarantine
complete manifest의 정확한 archive 목적지만 명시적인 비움의 증거가 된다.

실제 두 engine 검증은 XCTest 전용 host에 있고 정상 제품은 시험 채널을 등록하지
않는다. 종료된 engine의 txn/cursor를 실제로 닫은 뒤에도 실행 중 raw worker의
lease/FD는 유지한다. raw worker가 정상 종료하고 receipt를 회수한 다음 독립
fstat scan으로 같은 inode의 FD 0개를 대조한다. VFS trace/fault wrapper도 별도
integration test에만 있으며 정상 SQLite 설정이나 검사 강도를 바꾸지 않는다.


### Darwin close 불확실성과 임시 tree 경계

외부 handle close뿐 아니라 내부 pin duplicate/parent walk의 close 오류도
반영한다. 모호한 close를 재시도하지 않고 process health를 오류로 유지한다.
신규 admission과 양성 파일/owner receipt·reclaim/adopt는 프로세스 재시작까지
막힌다. 이 경계는 fsync 오류(복구 기록으로 다음 시도 가능)와 구별한다.

C owned-tree registry는 native 생성 시 root/dir inode와 owner를 함께 기록한다.
subtree mutation/GC permit은 실제 DB lease와 checked FD가 있으면 획득/해제할 수
없고, generic GC는 DB 이름/SQLite magic을 발견하면 전체 inventory를 보존한다.
삭제는 no-follow로 전체 inventory를 검증한 뒤 inode를 재확인하며 진행한다.
프로세스 종료 뒤의 임시 DB tree는 prefix나 TTL만으로 인수하지 않는다. 새 디스크
소유권 형식을 추가하지 않았으며 모르는 old DB staging은 보존한다. 제품의
DatabaseFiles/PrivateFiles 연결과 관련 전수 시험이 끝나기 전에는 이 C 기반만으로
GC 경계 완료를 보고하지 않는다.
