# 파일 저장 C3

기준 C2 `cc774a66`는 정식 검수를 통과했다. 총괄의 2026-11-08 C3 GO로 먼저 아래 P3만 별도 커밋하고, 그 뒤 native C3 호출부를 이관한다. native journal/lock 수명 이관 C4는 C3 검수 통과 전 금지한다.

## 선행 C2 P3 보완

- owned worker 종료는 DB close 실패로 finish 전송을 생략하지 않는다. OwnedPending도 close를 시도한다. finish 자체의 r3 `resourcesEnded`/소유 증명 계약은 바꾸지 않아 pending에는 proof를 만들어 보내지 않는다. 관찰자·다른 session proof는 DB를 닫거나 finish하지 않는다. WorkManager 호환 진입도 finally에서 닫는다.
- publish의 죽은 copy 인자를 없앴다. 관리 DB actual close ACK 및 비어 있지 않은 WAL/SHM/hot journal 부재를 검사한다. 준비 입력은 caller가 닫은 불변 private snapshot이어야 하며 sidecar 의존성도 거절한다.
- 되돌리기 사본은 snapshot/checkpoint/close 뒤 `.import-undo-pending-UUID.db`로 보관한다. 실제 교환 성공 뒤에만 기존 `.before_import.<epoch ms>.bak` 이름으로 확정하고 최근 3개를 정리한다. 실패하고 원래 main hash가 그대로인 경우 pending을 지운다. 원래 main이 입증되지 않거나 성공 뒤 이름 확정 전에 프로세스가 끝나면 pending은 DB 폴더에 보존하고 undo 목록/3개 정리에는 넣지 않는다. 기존 v1 journal·SQLite byte/field 형식은 바꾸지 않는다.
- exportsRoot의 없으면 Documents 폴더를 만드는 기존 module 호환 동작을 복원했다. 목록용 exportRootsForReading/subDir는 생성하지 않는다. 실제 파일 저장은 기존 PublicFileStorage 권한·버전·명시 선택 정책을 쓴다. 생산 exportsRoot 참조는 계정 백업 기본 함수 identity이며 생성 호환 함수는 새 쓰기 경로로 사용하지 않는다.
- control reference boot는 owner denial을 Cold, close/manifest/저장 불명 예외를 Fault로 바꾼다. Fault에서는 fresh DB open/격리 계속을 시도하지 않는다. 실제 native control owner/격리 이관은 C4다.

### 계정 사본 수명 — 총괄이 승인한 C1 GC 금지의 좁은 예외

새 계정 변경 G1의 기존 admission/file 배타 안에서 이전 미사용 UUID 사본을 지우고 하나만 만든다. module activity를 공개 저장/G2까지 유지하며 다른 engine의 살아 있는 사본은 지우지 않고 새 시도를 거절한다. 완료 phase + restart 증거 + pending 부재가 확인되면 자신의 private UUID 사본을 지운다. F commit 뒤 ACK 실패도 같은 확인을 거친다. completed v1의 private File 경로 문자열은 그대로 보존하고, 파일이 없어도 기존 receipt/owner/target/session/restart 검증은 계속 요구한다. 미완료 phase의 유일한 사본·알 수 없는 파일·예전 public 사본은 이 정리 대상이 아니다. 일반 cache GC 권한이나 native 업무 lock/TTL/inode/phase 형식은 바꾸지 않는다. 실패 경로 정리는 해당 흐름에서 이미 열고 확인한 DB handle만 읽는다. 닫혔거나 경로가 바뀌었으면 DB를 다시 열지 않고 사본을 보존한다.

## Native C3

C3는 C1의 checked backend를 실제 sequence/installation/work-log/state/probe 호출부에 연결한다. `NativeStorage.commitState`가 명시적 쓰기 진입점이다. 모듈 밖에서 typed state의 `.write`를 직접 부르는 것도 경계 검사에 잡히므로 native 소비자도 facade를 사용한다. file path/메서드/operation/hash가 고정된 예외는 63→21로 줄었다. 남은 16개는 C4 lock/격리이고, CampaignLedger의 5개 비파일 분류는 C5에서 마무리한다. 디렉터리/파일 전체 예외를 추가하지 않았다.

| 소비자 | 유지하는 정책·형식 | module IO |
|---|---|---|
| AttestationRuntime | 기존 JVM mutex + runtime.lock의 rw FileChannel lock, scopeHash와 ASCII 정수/상한 9007199254740991, 같은 파일 이름 | borrowed HeldStateLock → checkedState → 기존 Android AtomicFile reader로 재읽기. commit/sync/close/rename/directory sync/readback 불명은 성공 sequence를 반환하지 않는다. |
| NativeInstallation | 기존 @Synchronized + community_install.lock, community_install.id UUID 문자열 | 같은 checked reader/commit. 손상·new-only는 새 ID로 대체하지 않는다. |
| NativeWorkLogStore | writer.lock·기존 mutex, state v1/v2·migration, execution/row high-water·ACK/gap/retention·pending_append 순서 | Context가 정한 noBackup/work_logs만 허용. state의 bytes는 소비자가 만들고 module이 checked 저장한다. `pending 영속화 → JSONL UTF-8+LF → fd sync → pending 제거/state 저장`은 같다. tail 경계 관찰 뒤 자를지 결정하는 일은 기존 scan이 맡고 truncate/sync는 module이 실행한다. |
| work-log 내보내기 | 기존 owner/category projection과 JSONL UTF-8+LF, UI 공유 입력은 cache | sink를 소비자에게 넘기지 않고 byte Sequence를 module이 쓴다. cache 범위·고유 이름·activity·temp/rename·sync·SHA 재읽기로 완료 파일만 반환한다. |
| debug probe | 기존 debug 제한·config/outbox/result JSON 문자열 및 token/hash raw UTF-8, 이름/저장 순서 | module의 고정 filesDir 경로와 기존 private path lock 안에서 checked state를 쓴다. 빈 문자열도 종전 bytes와 구분 없이 보존한다. token/hash의 업무 검증은 기존 plugin에 남는다. |

일반 저장에서 DB root 권한을 넓히지 않았다. 기존 native/Java 업무 lock의 파일·rw 모드·수명·owner·90초 timer·detach·release 정책은 옮기지 않았다. 세 변경 클래스의 기존 lock 생성 표현도 같은 바이트로 유지했다. C4/C5 파일 5개 전체와 남은 21개 예외의 키/hash/count는 P3 기준과 같다.

### 시험 backend와 한계

Android 기본은 C1의 public Os.open/fstat/fsync/rename/remove와 checked Java stream close다. IO 성공 반환뿐 아니라 실제 파일·기존 reader의 byte 일치를 확인한다. 테스트 기본값은 null이며, 제품이 host backend를 자동 선택하는 분기는 없다.

Robolectric 4.16.1 ShadowLinux는 디렉터리 open에서 EIO를 던지고 rename syscall을 구현하지 않는다. 처음 실제 소비자를 연결했을 때 directory 오류 및 atomic_commit_mismatch로 **실패**했으며 성공 응답으로 바꾸지 않았다. 따라서 시험에서는 명시적인 `StorageSystemCalls` port에 실제 host FileChannel.force(directory), Files.move(ATOMIC_MOVE/REPLACE), Files.delete를 설치한다. 이것은 sync/rename 생략이 아니다. SDK24/28/29/33/35의 기존 AtomicFile reader·Context/Worker·caller를 이 checked host filesystem과 함께 검증한다. API36 runtime·실제 Android private filesystem·전원 손실을 검증했다고 해석하지 않는다(C5 출고 조건).

새 Robolectric application은 private 디렉터리가 달라지므로 시험에서 singleton을 초기화한다. 실제 Android 프로세스의 singleton 수명은 바꾸지 않는다. fault seam은 테스트 thread에만 적용되고 write-half/sync/close/rename/directory-sync/readback 실패가 실제 소비자에게 전달되는지 검사한다. 성공 response oracle은 단조 증가·실제 저장 값·상한·기존 lock inode를 확인한다. rename이 성공 반환만 하고 파일을 바꾸지 않는 경우도 sequence 성공을 반환할 수 없다.

기준 P3 native 코드의 sequence/설치 ID new-only 반례는 2개×5 SDK 모두 실패한다. 새 생산 호출부에서 같은 조건을 막고, base/bak/new·손상·기존 byte reader·probe 빈 값·work-log pending_append와 새/옛 record fixture를 검사한다. AndroidX Worker 시험은 Flutter engine/Activity 없이 application Context만으로 실제 singleton을 호출하며, 실패는 Retry로 남기고 ID 재생성/불확실한 sequence 성공을 허용하지 않는다. 이전 C1의 두 JVM writer/checked commit·Runtime.halt primitive 증거도 유지한다. 실제 Android 프로세스 사망은 C5로 구분한다.

C3 정식 검수 통과와 총괄 C4 GO 전 기존 native/Java lock IO 및 native 격리를 이관하지 않는다.

## C4 착수 전 C3 P3 보완 — 2026-11-08 총괄 결정

계정 사본 root `account-change-recovery[-staging]`는 **계정 변경 전용**이다. 다른 기능은 이 root를 쓰지 않는다. 새 시도가 만든 UUID 디렉터리에는 `.account-change-recovery.json`(version/purpose/directory) 표식을 먼저 저장한다. 정리는 이 정확한 표식과 경로가 맞는 디렉터리에만 적용한다. 과거 무표식·다른 purpose·손상/링크 표식은 보존한다. 따라서 최대 1개는 이 흐름이 만든 표식 있는 관리 사본에 대한 제한이며, 알 수 없는 기존 자료를 그 제한 때문에 지우지 않는다. 완료 여부가 불명확하면 복구 사본을 남기고, 닫힌 DB를 다시 열어 정리 근거를 만들지 않는다.

sequence/설치 ID의 최초 생성에는 새 보조 증거 `<base>.creation.json`을 쓴다. 기존 값의 ASCII/UUID 형식은 바꾸지 않는다. 증거가 `preparing`이고 base/bak와 다른 manifest 흔적이 없을 때만, 성공 반환 전 publish가 시작되지 않았음을 입증할 수 있다. 이때 `.new`는 `<base>.unacknowledged-UUID`로 sync/rename하여 보존하고 처음 생성을 재시도한다. data rename보다 먼저 `publish_started` 증거를 영속화하므로 한번이라도 성공했을 가능성이 있는 scope는 다시 처음으로 돌리지 않는다. 무표식 legacy new-only, publish_started, metadata new/bak/손상·알 수 없는 이력은 계속 차단한다. work-log/probe의 new-only 정책은 바꾸지 않는다.

읽기는 base만 있고 복구/증거 보완이 필요 없으면 fsync 없이 검증·기존 reader 재읽기를 한다. bak/new 복구·증거 보완과 쓰기의 file sync/close/rename/directory sync/readback은 유지한다. 기존 디렉터리 조회도 parent fsync를 반복하지 않으며 새 디렉터리 생성 때는 유지한다.
