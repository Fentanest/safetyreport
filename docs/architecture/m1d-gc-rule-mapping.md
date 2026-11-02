# M1d quarantine GC 규칙과 구현

기준은 팀 정본 `reports/m1d-gc-rule-astra.md`이다(SHA-256 `c19773eeb58d7fd0288d5d5b26caef548cc24f3fe1414130d80ae1e9f8edec38`). 이 문서는 삭제 허가를 새로 정하지 않고 그 결정표를 현재 코드에 연결한다. 모든 경로의 시작점은 `lib/community/campaign/`이다.

## 생성과 삭제 결정표

| 행 | 코드 | 보존/정착 조건 |
|---|---|---|
| C0 / D0 | `reconcile_gc.dart:gcStep`, `recordReopen`, `evaluateQuota` | 명시적 `ReconcileUnitGuard` 없거나 `AlwaysValidGuard`이면 쓰기 0. 각 writer tx의 같은 executor로 사전·사후 검사. 공급 부재를 auth 비활성으로 해석하지 않는다 |
| C1 | `gcStep`의 사건별 `DatabaseException` 처리 | SQL 읽기·쓰기 오류는 malformed와 구분한다. 사건 tx rollback, 성공 계수는 commit 후만 반영 |
| C2 | `reconcile_gc_rules.dart:decodeQuarantineTarget`, `validGcOwner` | T의 필수 타입·UUID·정확한 int·scope 역결합, raw UTF-8 크기/hash, 고정 event/supplement/observation schema. 손상/legacy 보존 |
| C3 | `_recordResolution` | 원문 존재를 확인해 no-replace. malformed gcres도 교체하지 않고 D3으로 보존 |
| C4 | `_evidence`, `verifyGrC`, `V3ReceiptGcEvidence.verify` | 독립적으로 검증한 GR-C 우선, GR-N 대안. 아래 두 증거 사슬 없으면 기록 0 |
| C5 | `_recordResolution` | 실제 reopen counter와 유효 시각을 확인해 append-only v2 기록. 생성 호출에서는 삭제하지 않음 |
| C6 | `gcStep` 제어 metadata 검사, `_recordResolution` | 불명 generation/시각/counter를 0이나 현재 값으로 보충하지 않음 |
| D1 | `_collectedAuditValid` | qbatch/qack 모두 부재 + 엄격 gcres 및 qevidence 상관일 때만 AlreadyCollected |
| D2 | `_deleteOne` source 부재 분기 | audit 불명 또는 qack만 남으면 SourceMissing, 잔여 자료 보존 |
| D3 | `_resolutionValid`, `validGcTuple`, `validGcProofRef` | 버전은 int 2, 완전 tuple·주소·payload/digest·proof ref·시각 검사. digest만으로 누락 tuple 대체 불가 |
| D4 | `_evidence(pinned: ...)` | 기록된 정확한 source와 proof ref 재검증, 다른 E2/certificate로 교체 불가 |
| D5 | `reconcile_gc_rules.dart:auditReferences` | 전체 prefix를 읽어 아래 R0~R9 및 qintent/repair/guard를 AND 감사 |
| D6 | `_deleteOne`, `_reopenCount` | 최소 14일 + 기록 뒤 실제 재오픈. 누락·타입 오류·미래·역행은 Keep |
| D7 | `GcChallengePolicy`, `chdispGate` | Unknown은 Keep. Disabled는 명시적 설정만. RequireDisposition은 필요한 qack의 정확한 S/K/원문 digest를 확인하는 공급자 필요 |
| D8 | `_deleteOne` qevidence 비교 | 기존 불변 audit 충돌/손상은 Keep. qbatch/qack/gcres 원문 UTF-8 digest와 바이트 수 고정 |
| D9 | `_deleteOne` | 한 tx에서 qevidence 선삽입/동일 확인 → 정확한 S/K qack·qbatch 삭제 → 사후 guard → commit |
| D10 | `gcStep` 사건 rollback | 사후 guard, 정확한 삭제 건수, SQL/commit 실패 시 중간 audit·삭제 rollback. 실패 사건의 성공 계수 0 |
| D11 | strict decode 및 각 Keep 분기 | 읽은 값을 증명할 수 없으면 삭제 허가로 승격하지 않음. 보존 후보도 영속 cursor를 진행시켜 뒤 후보를 검사 |

`GcResult.decisions`는 규칙 행과 보존/대기 사유를 반환한다. rollback된 중간 Eligible/RecordedOnly 결과는 성공 결과에 싣지 않는다. 기록·삭제는 사건마다 독립 tx이므로 앞 사건의 이미 commit된 결과를 뒤 사건의 실패가 취소하지 않는다.

## 참조 결정표

| 행 | `auditReferences`의 대응 |
|---|---|
| R0 | SQL 오류를 상위 사건 tx로 전파, storage rollback |
| R1 | 모든 link/settlement의 strict JSON·필수 타입·물리 key·scope를 먼저 검증. 불명 행을 다른 event라는 이유로 skip하지 않음 |
| R2 | 완전히 감사한 집합에 관련 참조가 없을 때 NoReference |
| R3 / R4 | L만 존재하거나 E 주소/identity/source/state 불일치면 Unresolved |
| R5 | delivered tracking은 자기 event의 content/binding/ACK 내구 사슬, quarantine은 정확한 marker, source-final은 고정 non-event codec 검사 |
| R6 | L/E 모든 상관과 kind/reference 사슬이 일치할 때 Released. 존재하는 실제 queue도 scope/item/source/identity/state 일치 필수; prune은 완전 L/E가 있을 때만 허용 |
| R7 | 고아 E 또는 L과 다른 event의 옛 E로 현재 참조를 해제하지 않음 |
| R8 | 행의 타입·주소 및 실제 queue 상관을 먼저 검증한 뒤 다른 event/완전 KnownNonEvent만 NotRelevant |
| R9 | 그 밖 조합은 Unknown/Unresolved로 보존 |

qintent·qguard·repair도 독립적으로 감사한다. repair의 source_report_id/hash/binding/주소/명시적 requested가 모두 맞아야 qintent만 해제하며 L이나 GR을 대신하지 않는다. qguard의 실제 intent 집합·개수·대표 주소가 맞아야 한다.

## 해결 증거 사슬

**GR-C** (`reconcile_gc_proof.dart`): 22필드 certificate를 타입 검증한 후 digest를 계산한다. run/attempt/동결 items·pages/fix/K의 주소·타입과 canonical request schema/body digest/owner/dataset/binding/request ID/attempt를 교차 확인한다. 정착 tx가 만든 `cert_gc_v2`에는 request body digest, binding, device counts, settlement digest가 함께 들어간다. compact/device phase와 verified 시각도 같은 정착을 가리켜야 한다. 닫힌 attempt는 자기 archived checkpoint만 사용하며 새 current checkpoint로 보충하지 않는다. 기존 projection/copy 충돌은 conflict marker로 보존하고 덮어쓰거나 compact-only legacy를 backfill하지 않는다. 고정 ref에는 copy digest도 포함한다.

**GR-N** (`reconcile_gc_receipts.dart`): 정상 upload lane/빈 head namespace의 활성 E2만 허용한다. T와 다른 E2의 typed tracking, 원 ACK의 고정 schema 및 event/request ID/request digest/content, receipt schema와 published·attested·binding provenance를 재검증한다. `_validated` 등의 flags만으로 승인하지 않는다. 원 ACK가 정리되어 없으면 이 GC 증거는 불명으로 보존한다. 고정 ref는 tracking·ACK·receipt content·binding digest를 포함한다. SQL verifier가 만든 `VerifiedNormalProof`만 GR-N 권한으로 소비하며 임의 callback의 `GcEvidence`는 권한이 아니다.

공통 strict decoder(`reconcile_gc_decode.dart`)는 중첩/escape 동등 key의 중복, 잘못된 문자열·수치·객체를 거절한다. SQL 오류는 형식 오류로 숨기지 않는다. `reconcile_gc_schema.dart`의 고정 8개 schema 사본은 불변이며 원 contracts와의 일치 시험을 둔다. malformed proof는 해당 후보의 Unproved이고 정상 다음 후보를 막는 cast 예외가 아니다.

## 검증과 통합 경계

- `reconcile_gc_r4_{test,gcres_test,proof_test}.dart`: 검수 반례의 portable 회귀 29건. 공유 producer의 connection/grant를 attempt와 동일하게 맞춘 유효 양성 fixture를 사용한다. 이 고정 입력을 이전 제품 14159673과 수정 제품에 동일하게 적용해 역검증한다.
- 보존된 검수 원본은 `.agent-runs/m1d-r4/original/`에 바이트와 hash를 유지한다. 원본 GR-C 양성 fixture는 request의 connection/grant와 attempt의 값이 달라 새 엄격 검사에서 보존된다. 원본 실패를 지워 통과로 보고하지 않으며 원본 결과와 유효 portable fixture 결과를 구분한다.
- `reconcile_gc_r4_family_test.dart`: 단일 필드 누락/float/중복 key, schema와 맞는 hash 변형, pinned source 유실, closed attempt/archive, repair/queue/R8, 원 ACK/receipt 손상, qack 변경/정책 부재, 실제 SQL 실패/rollback, 재오픈 및 cursor 진행의 조합을 확인한다. 기존 GC·reference·fence 시험의 보존 단언은 유지한다.
- 실제 `AuthCommitFence`/native write context·permit의 제품 공급과 다중 connection/실기기 통합은 별도 게이트다. 이 브랜치는 미공급을 닫으며 새 인증 정본·물리 fence·가짜 제품 권한을 만들지 않는다. 시험 SQL guard는 합성 DB 전용이고 제품 배선 증거가 아니다.
