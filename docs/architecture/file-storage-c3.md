# 파일 저장 C3

기준 C2 `cc774a66`는 정식 검수를 통과했다. 총괄의 2026-11-08 C3 GO로 먼저 아래 P3만 별도 커밋하고, 그 뒤 native C3 호출부를 이관한다. native journal/lock 수명 이관 C4는 C3 검수 통과 전 금지한다.

## 선행 C2 P3 보완

- owned worker 종료는 DB close 실패로 finish 전송을 생략하지 않는다. OwnedPending도 close를 시도한다. finish 자체의 r3 `resourcesEnded`/소유 증명 계약은 바꾸지 않아 pending에는 proof를 만들어 보내지 않는다. 관찰자·다른 session proof는 DB를 닫거나 finish하지 않는다. WorkManager 호환 진입도 finally에서 닫는다.
- publish의 죽은 copy 인자를 없앴다. 관리 DB actual close ACK 및 비어 있지 않은 WAL/SHM/hot journal 부재를 검사한다. 준비 입력은 caller가 닫은 불변 private snapshot이어야 하며 sidecar 의존성도 거절한다.
- 되돌리기 사본은 snapshot/checkpoint/close 뒤 `.import-undo-pending-UUID.db`로 보관한다. 실제 교환 성공 뒤에만 기존 `.before_import.<epoch ms>.bak` 이름으로 확정하고 최근 3개를 정리한다. 실패하고 원래 main hash가 그대로인 경우 pending을 지운다. 원래 main이 입증되지 않거나 성공 뒤 이름 확정 전에 프로세스가 끝나면 pending은 DB 폴더에 보존하고 undo 목록/3개 정리에는 넣지 않는다. 기존 v1 journal·SQLite byte/field 형식은 바꾸지 않는다.
- exportsRoot의 없으면 Documents 폴더를 만드는 기존 module 호환 동작을 복원했다. 목록용 exportRootsForReading/subDir는 생성하지 않는다. 실제 파일 저장은 기존 PublicFileStorage 권한·버전·명시 선택 정책을 쓴다. 생산 exportsRoot 참조는 계정 백업 기본 함수 identity이며 생성 호환 함수는 새 쓰기 경로로 사용하지 않는다.
- control reference boot는 owner denial을 Cold, close/manifest/저장 불명 예외를 Fault로 바꾼다. Fault에서는 fresh DB open/격리 계속을 시도하지 않는다. 실제 native control owner/격리 이관은 C4다.

### 계정 사본 수명 — 총괄이 승인한 C1 GC 금지의 좁은 예외

새 계정 변경 G1의 기존 admission/file 배타 안에서 이전 미사용 UUID 사본을 지우고 하나만 만든다. module activity를 공개 저장/G2까지 유지하며 다른 engine의 살아 있는 사본은 지우지 않고 새 시도를 거절한다. 완료 phase + restart 증거 + pending 부재가 확인되면 자신의 private UUID 사본을 지운다. F commit 뒤 ACK 실패도 같은 확인을 거친다. completed v1의 private File 경로 문자열은 그대로 보존하고, 파일이 없어도 기존 receipt/owner/target/session/restart 검증은 계속 요구한다. 미완료 phase의 유일한 사본·알 수 없는 파일·예전 public 사본은 이 정리 대상이 아니다. 일반 cache GC 권한이나 native 업무 lock/TTL/inode/phase 형식은 바꾸지 않는다.

## Native C3

선행 P3 커밋 뒤 구현/증거를 이 절에 기록한다. sequence/installation/work-log/state/probe의 기존 업무 잠금과 UTF-8/ASCII/JSONL LF·v1/v2 필드·순서를 유지하며 C1 checked backend를 연결한다.
