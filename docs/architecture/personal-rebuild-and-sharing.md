# 개인 다시 불러오기와 선택 공유

`CommunityRebuild`의 개인 수명은 `runPersonal`이다. FLOW가 주입하는
`personalCheck`는 로컬 주인·공식 계정·버전 접근을 확인하며 미배선은 ready가 아니다.
원 scope/account generation, 파일 수명, 원 lease, 취소, 목록 완전성, 명시적 gaps
확인을 유지한다. D220에 따라 계정 소유 보류는 개인 수집을 막지 않고 공유만 막는다.

개인 수집은 공유 gate나 manifest를 기다리지 않는다. 기본 `RebuildEngine`은 기존
`SyncEngine`을 fullSync/rebuildRunId로 사용하며, 정부 상세를 받기 전에 주입된 단일
SharingStatusService에서 로컬 최종 동의 출처를 고정한다. 미선택·철회·소유 보류는
개인 원문을 저장하고 새로운 공유 관측을 만들지 않는다. 원 grant의 공유 draft가
있으면 기존 pending → 개인 save/witness → mark 순서를 따른다.

## 백업과 개인 완료 증거

원 managed 개인 연결의 읽기 트랜잭션을 기존 `copyReadOnlyDatabaseSnapshot`에 넘긴다.
복사기는 모든 표의 값·타입·행 수 및 integrity를 확인한다. 원 source 파일의 managed
lease와 runBackgroundWork를 유지하고, 백업 목적지 게시에만 exchange 잠금을 쓴다.
실패한 백업으로 수집을 시작하지 않는다. 같은 run의 원 백업은 다시 쓰지 않고
재사용 시 실제 파일 존재와 integrity를 검사한다.

상세의 실제 개인 commit 뒤 **개인 DB** `sync_meta` 의 항목 행 `rebuild_v2:item:<run>:<source>` 에
fetched checkpoint와 근거(`proof`)를 개인 tx 한 번에 기록한다(2026-12-05 이슈 152, 구판은 공유
`community.db` meta `rebuild_personal_commit_v1:*`). 원 run·개인 세대·report hash·검증된 raw
hash/수집시각/출처를 묶고 물리 경로는 쓰지 않는다. 보통 개인 저장은 이 키를 쓰지 않는다.
개인 save 뒤 checkpoint 전 crash는 해당 항목을 다시 받는다. commit은 200개 단위로
실제 개인 자료와 근거를 재검사하며 shared staging/detail_status를 대신 쓰지 않는다.
근거 없음·위조 fetched 수·DB/scope/lease 변경·불완전 목록은 개인 완료가 아니다.

## 별도 공유 결과

개인 완료와 `RebuildSharingProgress`는 독립이다. 서비스 미배선, 미선택, 소유 보류,
원 grant 변경, 확인 불가를 구분한다. 공유 완료는 normal head + purpose upload의
공통 원 receipt/completion validator로만 확인한다. 개인 fetched 수나 병합 성공을
receipt 완료로 세지 않는다.

개인 완료 시 원 staging의 작은 영속 pending 표시를 남기고 기존 pump를 깨운다.
정상 pump는 원 authenticated writer의 같은 transaction에서 현재와 같은 grant의
saved 원 관측만 20개씩 병합한다. 삭제/blocked/새 관측을 덮지 않고 미포함 행을
보존한다. 실패는 그 tx만 rollback하며 개인 완료와 원 staging은 남는다. 남은 병합도
기존 durable due와 단일 controller timer를 사용한다. 원 범위가 없는 옛 병합 helper는
명시적 오류로 닫혀 있다. 새 grant에 옛 payload를 이식하는 길은 없다.

새 동의의 전체 작업은 별도 grant job으로, 기존 전체 SyncEngine을 다시 실행한다.
동의 전 개인 rebuild 완료를 나중의 grant 전체 수집 완료로 채택하지 않는다.

## 다시 불러오기 상태의 개인 귀속 (이슈 152, D520)

안내 확인·run 머리·항목·누락 제안·면제 근거는 개인 DB `sync_meta` 의 `rebuild_v2:*` 행이다(스키마 19·새 표 없음,
키 목록은 `contracts/storage-contract.json` sync_meta, 규칙은 `contracts/community-ingest/rebuild.md`).
범위는 (필요 버전, 개인 세대, 공식 계정)이라 공유 DB 가 다시 만들어지거나 dataset 이 돌아도 상태가 그대로다.
- **개인 세대**: 같은 파일을 옮기면 유지된다. 복원·되돌리기는 준비 사본에서 새 세대를 발급하고(옛 행 보존, 실행 안 함)
  기준을 만족한 백업이면 새 세대의 면제 근거를 같은 사본에 적어 교환 journal 로 발행한다.
- **배타권**: 기존 공유 lease 하나. 쓰기 순서는 공유 lease tx → 개인 tx. 읽기는 개인만 본다.
- **구판 인계**: 같은 설치·같은 범위의 공유 `rebuild_jobs/items`·확인·증거를 개인 tx 한 번에 옮기고 `rebuild_v2:adopted:*`
  로 표시한다(공유 구판 행은 지우지 않음). 활성 run 은 원 사전 백업을 확인(존재·무결성)하고 SHA-256 을 기록한다. 확인하지 못하면
  멈추고 사유를 보인다. 근거 없는 구판은 추정하지 않고 안내를 한 번 다시 보인다.
- **공유 게시**: 개인 완료는 공유 쓰기를 기다리지 않는다. 공유에는 `rebuild_shared_pending_v1:<run>`(origin=personal_v2)만 남고,
  남기지 못하면 개인 `rebuild_v2:publish:<run>`(pending)이 다음 기동에 다시 인계한다. due 와 merge 는 같은 조건(`rebuildPublicationGate`).
