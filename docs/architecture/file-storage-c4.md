# 파일 저장 C4

기준은 C3 검수 통과 `b9ae533b`다. 선행 P3를 별도 `01c0a2ca`로 고정하고 C4의 native/Java lock IO 및 native campaign DB 격리만 이관한다. C5는 C4 검수와 총괄 GO 전 금지한다.

## 선행 P3

- sequence/설치 ID의 최초 `.new`는 무조건 초기화하지 않는다. 새 보조 creation 증거가 preparing이며 base/bak·metadata new/bak 흔적이 없을 때만 미응답 후보를 sync/rename으로 `.unacknowledged-UUID`에 격리하고 처음 생성한다. publish_started를 data rename 전에 영속화하므로 성공 가능성이 있었던 scope는 reset하지 않는다. legacy 무표식·손상·혼합 증거는 보존/차단한다. payload ASCII/UUID 및 기존 파일명은 같다.
- base-only/복구 불필요 읽기는 fsync를 생략한다. bak/new·증거 복구, 새 디렉터리 생성 및 쓰기 durability는 유지한다. 기존 기준의 ID 읽기10회 file_sync10+directory_sync10=20회가 0회로 줄어드는 시험과 쓰기 sync 유지 시험을 고정했다.
- account-change-recovery[-staging] root는 계정 변경 전용이다. 새로 만든 UUID 디렉터리에 exact owner 표식을 쓰며 이 표식이 검증된 디렉터리만 정리한다. unmarked/다른 purpose/손상/링크 표식은 남긴다. 관리 사본 max1은 알 수 없는 자료를 지울 권한이 아니다.
- C3 문서의 계정 사본 절을 완전한 문장으로 명시하고 정책/증거 범위를 덧붙였다.

## IO와 업무 정책의 분리

`packages/app_file_storage`의 `NativeFileLocks`가 rw open, blocking lock/tryLock, overlapping/busy/error 시 FD 정리, release/close 및 path/FD dev+inode 검증을 맡는다. lock 파일을 truncate/rename/delete하지 않는다. root 자체 alias는 canonical로 비교하고 root 아래 lock link는 open 전 거절한다. descriptor는 raw RAF/sink를 소비자에 노출하지 않으며 `stateProof`로 기존 checked state에 연결된다. minSdk24 기본은 Android Os.lstat/fstat다. host 시험 identity는 명시적 test port의 실제 unix dev/ino 및 /proc/self/fd identity이고, 제품이 host backend를 자동 선택하지 않는다.

| 소비자 | 그대로 남는 업무 수명·owner 정책 |
|---|---|
| SessionOperationFence | static synchronized map·same-owner 재진입·matching owner release. TTL/detach release 없음. process death가 FD를 해제한다. |
| OwnershipPublicationFence | static monitor/map·engine owner. detached set과 acquire gate가 같은 monitor여서 queued acquire가 detach 뒤 등록되지 못한다. detach는 해당 engine만 해제한다. TTL 없음. |
| NativeOperationLocks | matching id·90초 timer·늦은 이전 id release 무효. |
| NativeWorkLogStore | 기존 writer mutex/lock 구간, send-owner lock의 matching id·90초 timer. |
| AttestationRuntime/NativeInstallation | 기존 mutex/@Synchronized 및 같은 runtime.lock/community_install.lock의 blocking 구간. |
| CampaignOwnerLock | process 수명. 제품 release/delete API 없음. path 교체·owner 불명이면 valid가 false이며 새 owner를 추정하지 않는다. |

테스트 scheduler는 지정한 callback/90초/SECONDS만 관찰하며 제품 기본은 원래 ScheduledExecutorService다. owner/lease/TTL/engine/sequence/receipt 정책이나 server 계약·기존 payload 형식은 module로 옮기지 않는다.

## Native campaign 격리

process/SDK 허용 확인은 디렉터리·lock·SQLite보다 앞이다. process-life campaign_owner.lock을 잡은 뒤 `resumeForOwner`가 미완료 manifest를 SQLite 첫 open/create 전에 검사한다. C1 v1 manifest의 전체 원 namespace/목적지/hash/길이를 검증하며 복수 pending은 모호하므로 차단한다. 준비 기록 영속화→파일별 owner 확인→checked rename/dirsync→진행 기록→완료 검증/archive 순서다. 중단 후 반복 복구도 같은 원본 집합으로 재개한다. 손상/owner 불명/close ACK 실패에서는 fresh DB를 만들지 않는다.

Android의 default DatabaseErrorHandler는 catch 전에 원본을 지울 수 있으므로, campaign open에는 삭제하지 않는 handler를 지정한다. SQLite open 또는 ledger 초기화의 corrupt exception에서 실제 close가 끝난 뒤에만 module의 quarantine을 호출한다. schema/IO 등 일반 오류를 임의로 손상으로 간주하지 않는다. 기존 `.corrupt.UUID` 파일명 형식과 ledger schema/epoch/sequence 형식은 유지하며, 새 metadata는 기존 C1 quarantine v1뿐이다.

## 증거 범위

실제 Java child JVM의 live/death/구신 actor, real path/FD inode·alias/link/교체, invalid owner/FD cleanup, engine detach/queued acquire, 90초/late release 및 실제 SQLite main/WAL/SHM/journal 바이트의 각 move 경계·재시작/반복 복구를 시험한다. native startup에서는 corrupt manifest/unknown owner/close 실패로 새 DB가 생기지 않는지 검사한다. before 반례는 b9의 public API로 컴파일/실행하는 테스트이며 새 생산 API에 의존하지 않는다.

Robolectric의 unsupported directory/rename syscall은 C3와 같은 명시적 checked host port를 쓴다. 순수 JVM lock 시험은 test-only reflection으로 FD 번호를 얻고 실제 /proc fd identity를 읽는다. main에는 java.nio.file/Unsafe를 추가하지 않는다. SDK24/28/29/33/35 모델과 host syscall 증거는 실제 Android filesystem/프로세스 사망·API36·전원 손실 증거와 다르다. 후자는 C5 출고 게이트로 남긴다. 기기 조작·배포·push는 하지 않는다.

C5 보완: 첫 생성 증거가 `publish_started`인데 base/bak 없이 `.new`만 남은 좁은 경우에는 응답 여부를 증명할 수 없어 계속 차단하며, 현재 복구 수단은 앱 데이터 삭제뿐이다. 사용자 자료 소실을 동반하므로 자동으로 삭제하지 않는다.

표식 도입 전 계정 변경 사본과 표식을 쓰기 전 종료된 디렉터리는 보존하며, 관리 사본 최대 1개 정책에 포함하지 않는다.
