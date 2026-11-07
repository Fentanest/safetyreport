# 파일 저장 C1 계약과 호출부 연결 게이트

C1은 `96bc3792`를 기준으로 primitive·계약·fixture·패키지 연결을 추가한다. **기존 DB 교체·계정 변경·sequence·installation·work-log·owner lock 호출부를 이관하지 않는다.** 아래 primitive가 현재 제품의 C 쓰기를 이미 보호한다고 해석하지 않는다. C 임시 허용 목록 106개는 그대로다. C1 고정 SHA의 별도 검수 통과 전 C2를 시작하지 않는다.

## checked state backend와 지원 범위

`NativeStorage`는 application Context만 받는 Java `@JvmStatic` facade다. Activity, Flutter engine/MethodChannel 등록, 사용자 인증 UI를 요구하지 않는다. `community_attestation → app_file_storage`는 Dart local path 및 Gradle sibling library의 단방향 의존성이다. 반대 참조는 없다.

`borrowStateLock`은 기존 RandomAccessFile/FileLock을 **빌려** 유효성·exclusive 모드·handle channel·path/fd의 device/inode를 검증한다. 기존 업무 JVM mutex와 owner/lease/epoch 판단은 호출자가 유지한다. adapter가 같은 업무 lock을 재획득하지 않는다. `checkedState`는 기존 noBackup의 installation/sequence/work-log state 세 경로와 그에 맞는 기존 lock 경로를 묶어 검증한다. 일반 private 저장은 기존 PrivateFiles가 맡으며 DB root는 generic PrivateFiles에 추가하지 않는다.

| 층 | 확정한 계약/지원 | 검증 한계 |
|---|---|---|
| Android OS backend | API24+에 있는 FileOutputStream/FD.sync/close, `Os.rename`, `Os.open(O_RDONLY)` + fstat 디렉터리 확인 + fsync/close, `Os.remove`를 사용한다. 실패/성공 불명은 예외다. | 부모 directory fsync를 지원하지 않거나 거절하는 파일시스템에서는 성공을 반환하지 않는다. fallback으로 내구성 조건을 낮추지 않는다. |
| AtomicFile reader 호환 | `.bak`이 있으면 유효성 검사 후 먼저 복원, base만 있으면 검증, base가 유효할 때만 미완료 `.new` 정리. 세 파일 모두 없을 때만 최초 생성. new-only/손상/불명은 보존 후 중단. | serializer/초기값/UUID/상한 판단은 업무 callback에 남긴다. 정상 `.bak` 우선순위는 기존 reader와 같다. |
| 실제 fixture SDK | Robolectric API24/28/29/33/35의 기존 AtomicFile reader와 교차 읽기, Linux/JVM의 실제 FD sync·atomic rename·directory force 및 fault backend를 사용한다. | Robolectric 4.16.1은 API36을 지원하지 않는다. 의존성을 올려 통과시키지 않았다. API36은 설치된 SDK 원문으로 `.bak/.new` 규약과 실패 반환을 대조한 정적 증거이며 API36 runtime 통과가 아니다. |
| 실제 Android/private filesystem | public API 조합을 사용하는 backend를 컴파일하고 application-only Java/worker facade 및 OS connection lock IO를 시험한다. | C1은 실폰/에뮬레이터를 조작하지 않는다. 각 실제 OS/filesystem의 fsync/rename 결과, API36 runtime, 프로세스/engine 차이는 C5 전용 합성 staging/API 보완 시험의 출고 게이트다. C3 호출부에서는 이 backend 실패를 성공 응답으로 바꾸지 않아야 한다. |

쓰기 성공은 **같은 업무 lock 안에서** 이전 후보 검사/복구 → 전체 bytes 쓰기 → 오류가 전파되는 FD sync와 close → checked rename → parent directory sync → exact bytes 및 기존 reader readback → lock 재검증을 모두 통과한 경우다. `AtomicFile.finishWrite` 반환/로그 파싱/재읽기 하나만으로 성공을 판정하지 않는다. write 실패의 `.new`는 증거로 남는다. base가 유효하면 다음 checked read에서 정리하고, 최초 생성 중 종료의 new-only는 초기값으로 덮지 않는다.

성공 sequence의 독립 oracle은 업무 lock 안의 성공 응답 시점을 기록한다. 0..9007199254740991 ASCII, 최초 생성, 상한, 손상, base/bak/new 혼재, half-write/sync/close/rename/directory-sync/readback 실패, 두 JVM 프로세스, 구 `.bak` writer와 신 adapter 경합, 실제 `Runtime.halt`(쓰기 중·rename 후), retry를 구분한다. 실패 호출은 oracle에 넣지 않으며 commit 뒤 응답하지 못한 값은 건너뛸 수 있다. OS 종료와 전원 손실은 다른 증거다.

`CheckedAppendFile`은 **이미 잡힌 writer lock** 아래 관찰한 offset에 bytes를 추가하고 sync/close/정확한 tail 재읽기를 확인한다. 길이가 다르면 중복 append하지 않는다. partial tail을 자동으로 추측해 자르지 않는다. 업무가 pending record를 검사한 뒤 관찰 길이를 넘겨 truncate를 요청한다. `pending_append 영속화 → JSONL+LF 쓰기 → fd.sync → pending 제거/state 저장`은 그대로 업무 상태기계의 순서다. ACK/gap/재전송/보존 기간은 모듈로 옮기지 않는다. v1 record는 execution_id/record_version이 없고 v2 wrapper/UTF-8/LF도 bytes를 바꾸지 않는다.

## DB coordinator가 필요한 근거와 범위

`LocalDbService._fileOp`, `_backgroundWork`, PlateGroupSql의 connection map은 isolate static이다. `file_storage_c1_coordinator_need_test`는 부모가 실제 기존 `withFileExclusiveForTest` 안에 있는 동안 별도 isolate도 같은 guard에 진입함을 재현한다. 이 test의 통과는 **기존 보호가 충분하지 않다는 증거**다. 단일 isolate의 기존 close/drain 시험을 engine/process 전체 배타 증거로 쓰지 않는다.

| 실제 연결 진입 | 리소스/수명 | C2에서 연결할 범위(C1은 연결하지 않음) |
|---|---|---|
| `LocalDbService._open` (`local_db_service.dart:353`) | 개인/데모 main singleton, engine별 FFI proxy | SQLite open 전 connection lease, 실제 close Future ACK 뒤 해제. startup exchange/격리 복구는 connection을 열기 전 별도의 drain/exchange 구간. |
| 같은 파일의 `migrateInPlace`, `migrate17To18`, `resetLegacyDatabase`, `backupBeforeUpgrade` (693/771/853/1343) | 별도 직접 연결·schema/write/checkpoint | open/close 수명에 참여. 실제 SQL write는 write guard, main 교체는 전체 close ACK 뒤 exchange. |
| `PlateGroupSql._forPath/selectAsync` | 별도 sqlite3 read-only 연결, worker isolate의 finally에서 closeAll | parent가 worker의 실제 close 완료까지 lifetime lease를 유지하거나 worker가 자체 참여. engine detach만으로 먼저 해제하면 안 됨. |
| `database_snapshot` (source/output), local copy output 978, external detect/import 4909/5499/5549, portable backup 5039, import target 5136, staged restore probe 5938 | managed source/새 staging/외부 입력을 구분한 독립 연결 | managed main을 읽는 연결만 해당 DB coordinator에 참여. staging/외부 입력은 자기 수명·검증을 갖고 main과 같은 것으로 잘못 잠그지 않음. |
| `CommunityStore.open`, community rebuild backup probe, report_sort_store | community/report-sort/backup 등 별도 DB | 개인 main의 lock으로 다 막았다고 주장하지 않는다. 기존 업무 admission/transaction 정책 유지. |
| Dart control ledger `factory.openDatabase`, native `CampaignControl.get` | 별도 control ledger, native process-life owner | 기존 owner 정책 유지. 격리의 owner 확인과 시작 gate는 각각 C2/C4에서 연결. |

`NativeStorage.personalDatabaseCoordinator`는 정확한 두 개인 DB 이름만 허용한다. **새 파일 `<db>.file-storage-connection.lock` 하나**의 byte range 0(open admission), 1(connection lifetime), 2(SQL write)를 사용한다. 기존 lock을 대체/rename/truncate/삭제하지 않는다. 경로 canonical 별칭은 하나의 process registry에 묶고 device/inode 변화를 감지한다.

- open은 range0 shared를 잠깐 잡고 range1 shared lifetime을 등록한 뒤 range0을 놓는다. 같은 JVM의 shared 중복 FD는 registry/refcount로 합친다.
- drain은 range0 exclusive로 새 open을 차단한다. 업무 코드가 module의 mutex/worker queue **밖**에서 모든 engine/보조 연결을 닫고 ACK를 모은다. 자기 connection을 잡은 채 upgrade하거나 무응답 actor가 있으면 `tryExchange`가 Busy로 중단한다. 기다리면서 release/close queue를 막지 않는다.
- 모든 참여 connection이 닫힌 뒤 range1 exclusive인 typed Exchange를 얻어 main/sidecar 교환·원복을 한다. 다른 DB의 token이나 SQL write guard로 exchange를 흉내낼 수 없다.
- 일반 SQL write는 해당 Connection의 range2 shared, 계정 변경 재검증~reset은 range2 exclusive다. guard가 살아 있으면 그 connection의 close도 거부한다. **connection lifetime 공유권만으로 SQL write가 배제되지는 않는다.** SQLite open/close의 실제 ACK와 SQL 진입을 연결하는 일은 C2 검수 대상이다.
- tryLock만 사용한다. module 안에서 업무 callback/engine 종료/TTL/owner release 정책을 실행하지 않는다. FD는 마지막 lease 해제 또는 프로세스 종료 때만 놓인다. detach 때 연결이 닫혔다는 증거 없이 해제하지 않는다.
- 새 lock에 참여하지 않는 구버전 actor는 이 lock으로 막을 수 없다. C2 도입/원복 때 구버전 프로세스 종료 확인이 필수다. 현재 C1 제품은 아직 이 lock에 참여하지 않는다.

### 획득/해제 graph와 계정 변경

현재 계정 변경: account-change admission → auth session transition → isolate file guard → community transaction → personal transaction. public 확인/백업 UI가 그 안에 있는 현재 호출부는 C1에서 그대로다.

C2의 새 G1/G2는 UI/권한/목적지 선택을 모든 잠금 밖에서 하고, 기존 admission/session 순서를 유지한다. G1은 필요한 connection + exclusive write guard에서 scope/일관 snapshot을 얻고 모두 놓는다. public 복사를 끝낸 뒤 G2는 새 guard/connection + exclusive write guard를 얻어 scope와 전체 논리 fingerprint를 비교하고 **그 guard를 reset 완료까지 유지**한다. DB 파일 자체의 교환이 필요하면 자기 connection을 닫은 뒤 drain→close ACK→Exchange로 분리한다. module 안의 단일 blocking worker queue에서 자기 release를 기다리는 구조는 금지한다. 일반 writer도 C2에서 실제 진입점을 모두 write guard에 연결해야 이 graph가 성립한다.

기존 잠금 수명은 별개다: runtime/installation/writer는 JVM+OS 업무 구간, campaign owner는 process 수명(명시 release/detach 해제 없음), session은 owner ID·무TTL·detach 해제 없음, publication은 해당 engine detach 해제 및 queued acquire 거절, refresh/send는 기존 owner ID·90초 timer·늦은 release 무효, Dart FileProcessLifeLock은 append open·process 수명이다. C1은 이들 호출부/정책을 통합하거나 변경하지 않는다.

## 격리 manifest v1과 시작 gate

새 파일은 `<db>.quarantine-<operation UUID>.manifest.json`이다. ledger/epoch/sequence/exchange v1 파일에는 필드를 추가하지 않는다.

| 필드 | 규칙 |
|---|---|
| format_version / operation_id / database | 정수 1, canonical UUID, 해당 scoped DB의 canonical 절대 경로. unknown key/버전 거절 |
| phase | prepared / moving / complete. complete는 기존 존재 항목 모두 moved=true이고 원 namespace가 비었음을 다시 확인한 뒤만 persist |
| files | 정확한 순서의 4개: main(`""`), -wal, -shm, -journal |
| 각 entry | suffix, was_present(bool), destination(같은 폴더, 기존 `.lost.<숫자>` 또는 `.corrupt.<UUID>` 이름), size(정수), sha256(64 lowercase hex), moved(bool). 처음 없던 sidecar는 size/hash=null, moved=false |

owner 확인 → 관련 handle 모두 close ACK → 집합/존재 비트/size/hash capture → checked manifest persist → 파일별 이동/검증 → recordedMoves persist → 원 namespace와 복구본 확인 → complete persist 순서다. C1은 capture/persist/진행 기록/검사 primitive를 추가할 뿐, 기존 손상 DB catch에 연결하지 않는다. 각 move는 C2/C4 업무 코드가 판단한다.

시작 시 `QuarantineFiles.beforeOpen`/`beforeOpenForOwner`는 **SQLite open/reopen/새 DB 생성 전** 실행해야 한다. personal은 해당 DB Connection proof, native control은 실제 campaign_owner.lock proof가 필요하다. `inspect`는 읽기만 하며 정상 base/bak 옆 `.new/.bak`, 또는 증명 가능한 첫 prepared new-only를 `needs_manifest_recovery`로 구분한다. 새 DB 허용은 아니다. personal 호출자는 connection을 닫고 drain/실제 close ACK/Exchange를 얻어 `recoverBeforeOpen`을 호출한다. native control은 기존 owner와 handle 종료를 확인하고 `recoverBeforeOpenForOwner`를 호출하며 `beforeOpenForOwner`도 이 checked 복구를 거친다. 정상 base/bak는 기존 bak 우선순위의 CheckedAtomicState.read로 sync/복원/new 정리/디렉터리 sync/재읽기 후 판정한다.

new-only는 **온전한 v1 prepared, moved 모두 false, 실제 원본 1개 이상, 네 원본의 원래 존재/부재·size/hash 일치, 모든 격리 목적지 없음**이 모두 증명될 때만 fresh sync → checked rename → directory sync → readback으로 prepared base를 되살린다. 이 예외는 격리 manifest에만 적용한다. sequence/설치 ID의 new-only는 계속 보존·차단한다. 원본 변경/누락, 목적지 중복, moving/complete new-only, 손상/알 수 없는 metadata·bak는 보존·차단한다. 복구 중 IO/proof 실패는 성공으로 반환하지 않고 다음 checked 재시도로 이어간다. main 없이 WAL만 남고 알려진 pending manifest도 없으면 중단한다. entry가 source에만 있거나 destination에만 있고 hash/size가 맞을 때만 verified resume 계획을 만들 수 있다. 양쪽 존재·양쪽 없음·내용 불일치는 보존 후 중단한다.

complete pending manifest도 먼저 복구 종료를 확인해야 하므로 open을 허용하지 않는다. **원 namespace가 비었음을 검증한 complete manifest를 checked rename+directory sync로 `.manifest.json.complete`에 보존한 뒤** 새 DB 생성을 허용한다. 이 archive가 있어야 새 main을 예전 부분 이동으로 오인하지 않는다. archive 자체도 schema·복구본 hash/size를 검사하고, 시작 gate는 directory sync 실패를 성공으로 바꾸지 않는다. `.lost/.corrupt`, pending/complete manifest와 유일 복구본은 일반 GC 대상이 아니다. archive/사본 보존 기간 축소는 C1 승인이 아니다.

구버전은 이 파일을 모른다. pending/부분 격리 상태에서 구버전을 시작하지 않는다. 검증 가능한 복구/격리 완료·archive 판정과 참여 process 종료를 확인한 뒤만 원복한다. 손상 metadata를 추론으로 지우고 새 epoch/DB를 만들지 않는다.

## 계정 변경 복구본과 논리 fingerprint

새 작업의 영구 경로는 app support `account-change-recovery[-staging]/<UUID>/backup.db`. `reserve`는 폴더만 만들고 빈 final DB는 만들지 않는다. 실제 SQLite snapshot 생성은 C2의 짧은 배타 구간이다. phase v1 backup은 `phasePath`가 확인한 **plain absolute File 문자열**이다. 기존 public File phase도 계속 읽고 자동 경로 변경/URI 치환하지 않는다. pending/완료 phase가 참조하면 GC하지 않으며 미연결 사본도 추측으로 지우지 않는다.

public API의 cache-only 입력 제한은 유지한다. `publicationCopy`는 잠금 밖에서 모듈 소유 고유 cache 사본을 만들고 길이/SHA256을 원본과 비교한다. failure/cancel/cache close가 영구 사본을 지우지 않는다. public 저장 실패/취소에서 계정 해제/reset이 없어야 한다는 실제 호출부 시험은 C2에 남는다.

`DatabaseFingerprint`는 호출자가 보유한 한 read snapshot을 streamed SHA256으로 읽는다. schema의 type/name/table/sql(내부 index 포함), user_version, 모든 지속 테이블(통계/sqlite_sequence 포함), rowid, 전 컬럼의 SQLite typeof/값/NULL/BLOB/IEEE754 real을 길이/타입 framing으로 고정한다. 행은 rowid 또는 WITHOUT ROWID PK 순서, 128행씩 읽는다. hidden rowid를 세 별칭 모두 가린 형식/모르는 값은 조용히 제외하지 않고 거절한다. C2 snapshot이 이 상태를 보존하지 못하면 비교 실패로 멈춘다.

**sqflite 주의:** 현재 readOnly.transaction()은 BEGIN을 생략하고 writable exclusive:false는 BEGIN IMMEDIATE를 쓴다. `SqliteReadSnapshot.run`은 공유하지 않는 전용 연결에 명시적 BEGIN DEFERRED→read→COMMIT/ROLLBACK을 보낸다. 이미 sourceSnapshot을 가진 호출자는 중첩하지 않는다. C1 fixture는 실제 SQLite/WAL에서 중간 다른 연결의 commit을 넣고 동일 snapshot fingerprint·기존 snapshot writer가 만든 사본과의 값/타입/형식 동등성을 비교한다. 기존 database_snapshot 호출부의 이관/보완은 C2다.

PreparationTicket은 메모리 값이고 auth capability나 새 generation이 아니다. owner/identity/fingerprint/connected_at/target/dataset/work_generation/auth/config revision/DB path+identity와 데이터 fingerprint를 모두 비교한다. 새 guard의 lease/receipt ID는 캡처한 옛 lease ID와 같아야 한다고 요구하지 않는다. 재검증 뒤 write 배제가 빠지면 이 비교 하나로 reset을 승인할 수 없다.

## B P3 보완

이전 두 sunwi latest 파일에 현재 설치의 소유 기록이 없을 때만 MediaStore를 조회한다. 정상 cursor 조회/소비/close가 끝나고 같은 대상의 안정된 metadata가 다른 패키지 소유임을 확정했을 때만 `.legacy-checked`에 byte 2를 기록해 부정 판정을 재사용한다. 이전 byte 1은 조회 전 시도 표식이므로 확정 증거로 보지 않고 재조회한다. OWNER_PACKAGE_NAME=현재 앱, 정확한 RELATIVE_PATH/DISPLAY_NAME/DATA canonical 경로, IS_PENDING=0, 단일 항목, 조회 전후 동일 fingerprint를 모두 확인한 경우만 설치의 소유 증거로 이관한다. unknown owner/다른 경로/다른 이름/pending/빈 결과/중복 결과/null cursor/조회 예외/API28 이하 등은 보존하고 부정 표식을 쓰지 않는다. 일시 오류나 불명 metadata는 다음 저장에서 다시 확인할 수 있다. Documents 경로 계산/검증도 try 안에서 처리해 실패가 표식이나 경로 예외를 남기지 않는다. 정상 소유 확인은 기존 fingerprint record로 저장하므로 이후 조회가 필요 없다. 손상된 기존 소유 기록을 새로 덮어 복구한다고 추정하지 않는다.

확인 불가 또는 API29 원자 갱신 미지원은 전용 오류로 반환한다. Dart는 현재 환경의 persistent seen/pending 안내를 사용해 삭제 후 다시 저장할 수 있다는 안내를 **한 번만** 남긴다. 동시에 실패한 두 CSV도 한 번만 안내하고 다음 동기화마다 generic 미저장 안내로 반복하지 않는다. API29의 기존 파일 원자 갱신 제한 자체는 C1에서 바꾸지 않는다.

native 경계는 Files.deleteIfExists/createFile/createDirectory/createDirectories/copy/writeString, Kotlin path alias import/deleteExisting/method reference를 추가한다. 완전한 native compiler/analyzer가 아니므로 새 primitive는 mutant와 함께 추가한다. 기존 fully qualified 모듈 PublicFiles.copy delegation은 direct File IO로 잘못 세지 않는다. 임시 허용 파일/폴더 예외는 추가하지 않는다.

## 고정 SHA 검수와 다음 단계

C1은 기존 C runtime 파일/형식/잠금과 106개 항목 불변, 새 primitive/fixture, 단방향 패키지 연결, 전체 analyze/Flutter 시험, 세 native 모듈 시험, production/staging release 빌드와 실제 source hash를 제출한다. 예외 주입·객체 재생성·실제 OS 종료를 서로 구분하고 API36/실폰/전원 손실 미실행을 숨기지 않는다. C1 정식 검수 통과 뒤 총괄의 C2 지시를 기다린다. 2.7.0 출고에는 C2~C5와 별도 담당자의 합성 staging 실기기/API 보완 시험이 모두 필요하다.
