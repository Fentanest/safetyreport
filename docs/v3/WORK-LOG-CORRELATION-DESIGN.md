# Native work_log 실행 식별과 wire 상관 ID 설계

상태: **M4a 설계 제안, Astra 검토 전. 구현·이관·실기기 시험 미실행.**
기준: 모바일 `56bebde39b341591f23ae49487a09865515f76e2`, N2 계획 §0·§1.2 M4a·§1.3, D26 수정.
이 문서는 public Dart API와 후속 M4b/M4c의 합격 기준을 제안한다. 서버·계약·uploader 코드를 변경하지 않는다.

## 1. 현재 코드와 문제

- `lib/services/work_log.dart`의 `begin`은 실행마다 UUID를 만들고 `workLogBegin.run_id`로 전달한다. `WorkLogRun.id`와 `workLogFinish.run_id`도 같은 값이다. `track`은 action을 부르기 **전에** begin한다.
- `NativeWorkLogStore.kt`의 `active` key, `finish`, `interruptEngine`, terminal 복구는 모두 이 `run_id`를 실행 식별자로 쓴다. `recover`는 모든 과거 terminal의 `row.run_id`를 active에서 지운다. A(K) 완료 → B(K) 시작 → 재시작이면 B의 interrupted가 소실된다. active 중복 거부만으로 순차 재사용은 안전하지 않다.
- 기준 커밋의 `community_uploader.dart`는 실행별 lease owner로 먼저 배제한다. busy는 work_log 없이 끝나고, lease 획득 뒤 `WorkLog.track`을 시작한다. `_runUpload`의 gate·context 확인 뒤 `resolveUploadRunSnapshot`이 keyed ID를 확정한다. `onResolved`는 이미 기록한 started 행을 바꿀 수 없다.
- `run_identity.dart`의 `UploadRunSnapshot`은 run ID와 owner/dataset/local/generation/connection/grant/writer 등의 scope를 함께 고정한다. 이 snapshot과 전송 fence를 그대로 사용해야 한다. native에서 keyed 값을 재계산하지 않는다.
- `nextBatch`, `read`, `export`는 JSONL wrapper의 `row`를 내보낸다. 내부 정보를 `row`에 추가하면 현행 wire allowlist를 깨뜨린다.

근거 파일은 모두 위 기준 커밋의 소스다. 과거 검수 `mobile-9feea868.md` P2-B는 실패의 배경이며, 현재 N1에서는 고유 UUID로 되돌려 놓았다. 이 문서는 과거에 이미 소실된 active를 복원할 수 있다고 주장하지 않는다.

## 2. 결정 1 — 네 종류의 식별자와 unknown

| 이름 | 발급·수명 | 쓰임 / 금지 |
|---|---|---|
| `execution_id` | native store가 실행마다 발급하는 로컬 opaque ID. `store_generation UUID:execution_no` 문자열 | active key, finish handle, engine interrupt, terminal 복구의 유일한 실행 식별자. wire·health에 보내지 않는다 |
| `correlation_run_id` | uploader가 lease 안에서 확정한 `UploadRunSnapshot.runId` UUID. 같은 keyed scope의 재실행에서 공유 가능 | work_log와 envelope/receipts의 정확한 상관 키. native가 만들거나 prefs에서 추정하지 않는다 |
| `wire_run_id` | begin에서 고정하는 UUID. correlation이 있으면 그 값, 없으면 별도로 발급한 fresh UUID | wire v1의 필수 `row.run_id`. 시작·종료·복구·재전송 동안 불변. execution ID를 넣지 않는다 |
| `health.attempt_id` | upload session 요청 전에 발급·저장하는 기존 attempt UUID | health와 서버 session attempt의 연결. 위 세 ID로 대체하지 않는다 |

`store_generation`은 v2 첫 전환 때 한 번 생성하여 state에 저장한다. `execution_no`는 store 전체에서 증가하는 정수(1..9007199254740991)이며 owner·engine·stream과 독립적이다. 정수 소진 시 writer를 오류로 중단한다. 새 generation으로 조용히 회전하지 않는다. store 삭제·재설치는 새 generation이며 이전 handle은 거부한다. 정상 데이터/로그 retention은 generation과 counter를 초기화하지 않는다.

`unknown`은 **상관 증거 없음/아직 없음**이다. 업로드 실패·증명 실패·receipt 부재의 확정 사유·0건·완료를 뜻하지 않는다. N1 고유 UUID, preflight, legacy migration 행, native-only 작업은 대개 정확한 join 증거가 없다. 시간대 근접, 같은 기기, 마지막 prefs 값으로 연결하지 않는다. UUID 필수 필드에 문자열 `unknown`, null, 빈 값, 고정 sentinel UUID를 넣지 않는다. 서버는 기존 exact join과 unknown 판정을 그대로 유지한다.

같은 K의 A/B 실행은 로컬 E1/E2로 구분되지만 서버 v1에서는 K로 묶인다. 서버에서 실행별 duration/counts를 확정적으로 분해하거나 같은 K의 started/terminal을 순서만으로 짝짓는 기능은 이 변경에 포함하지 않는다. wire의 개별 행 식별자는 기존 `(install_id, stream_epoch, seq)`다.

## 3. 결정 2 — 서버 무변경과 저장 경계

`contracts/diagnostics-v1/request.schema.json` 및 MANIFEST, codes, 서버 SQL/RPC/Edge/콘솔은 그대로 둔다. `contract_version=1`도 유지한다. row는 다음 9개 필드만 쓴다.

```json
{
  "contract_version": 1,
  "kind": "work_log",
  "owner_user_id": "11111111-1111-4111-8111-111111111111",
  "install_id": "22222222-2222-4222-8222-222222222222",
  "stream_epoch": "33333333-3333-4333-8333-333333333333",
  "batch_id": "44444444-4444-4444-8444-444444444444",
  "expected_ack_seq": 0,
  "rows": [{
    "seq": 1,
    "occurred_at_client": "2026-11-01T00:00:00.000Z",
    "run_id": "55555555-5555-4555-8555-555555555555",
    "category": "upload",
    "stage": "upload",
    "result_code": "started",
    "counts": {"attempted": 0},
    "duration_ms": 0,
    "app_version": "2.7.0"
  }],
  "gaps": []
}
```

여기서 `row.run_id`는 correlation이 있으면 K다. 새 `execution_id` / `correlation_run_id` / `correlation_kind` 필드를 row·batch·counts에 추가하지 않는다.

로컬 v2 JSONL wrapper는 기존 `owner`, `login_epoch`, `install_id`, `stream_epoch`, `row`, `terminal`을 유지하며 **wrapper에만** 다음을 추가한다.

| local field | 내용 |
|---|---|
| `record_version` | 2. 없는 wrapper는 legacy v1으로 읽는다 |
| `execution_id` | opaque E. 새 실행의 각 행과 terminal에 같은 값 |
| `start_stream_epoch`, `start_seq` | started 행의 durable pointer. 이관 active에서 입증할 수 없을 때만 null |
| `correlation_run_id` | UUID 또는 null. wire의 unknown 표기가 아닌 로컬 상관 증거 |
| `correlation_kind` | `keyed`, `unbound`, `legacy_unknown` 고정 코드 |

`correlation_kind=unbound`는 K 미지정을 뜻하며 owner의 `unbound`와 별개다. 로그인한 user의 preflight도 K가 없으면 이 값이다. native API를 두 번 새로 begin한 호출은 별도 E를 받는 별도 실행이다. 하나의 E를 다시 시작하는 호출과 구분하며, 응답 소실을 이유로 begin을 재호출하지 않는 규칙을 §6에 둔다.

내부 ID는 `state.active[E]`와 wrapper에 보관한다. 전체 payload를 영구 이력으로 state에 복사하지 않는다. read/export/nextBatch는 명시적 allowlist로 `row`를 추출하며 wrapper를 내보내지 않는다. read/export도 기존 9개 필드를 유지하여 UI에 E를 노출하지 않는다. 로컬 metadata도 noBackupFilesDir 안에서 기존 14개 날짜/20 MiB 정리 대상이며, state에 종료된 실행의 무제한 원장을 만들지 않는다.

## 4. 결정 3 — state v2와 복구·이관

### 4.1 v2 불변조건과 append protocol

state에 `format_version=2`, `store_generation`, `execution_high_water`를 둔다. `install_id`, `streams`, `current`와 각 stream의 `last_seq`, `ack_seq`, `gaps`, `pending`, `probe`, `blocked`, row/gap limit을 유지한다. `active`는 E key로 바꾸고, owner/login_epoch/category/stage/engine/started_ms/app_version에 더해 wire UUID·correlation·started pointer를 보관한다.

- begin은 native가 E를 발급한다. caller는 E를 지정할 수 없으며 같은 E를 다시 begin하는 API를 제공하지 않는다. 내부 begin 전이도 이미 할당된 E의 재사용을 거부한다. counter high-water는 retention 후에도 유지하므로 종료된 E의 재발급을 막기 위한 거대한 tombstone 집합이 필요 없다.
- 같은 K에 서로 다른 E로 begin하는 것은 허용한다. native logger는 upload 배제 장치가 아니다. 실제 전송의 배제는 기존 uploader lease가 담당한다.
- finish는 **E만으로** active를 찾고 begin 당시 owner/epoch/K를 쓴다. current user/K로 다시 찾지 않는다. engine detach도 E 단위다. 오래된 finish·다른 generation·없는 E는 거부하고 다른 active를 바꾸지 않는다. Dart의 같은 handle 두 번째 finish는 기존처럼 no-op이며 native에 직접 들어온 중복 finish는 거부한다.
- recovery는 v2 terminal의 `(execution_id, start_stream_epoch, start_seq)`가 일치하는 active만 지운다. `row.run_id`로 지우면 안 된다. owner/epoch/wire 불일치는 형식 오류로 중단한다. legacy terminal은 v2 active를 지울 수 없다.

JSONL fsync와 AtomicFile 사이에서 죽어도 started/terminal을 중복하지 않도록 state에 **1개의 `pending_append`**를 둔다(전송용 `stream.pending`과 별개). writer.lock 안에서 다음을 수행한다.

1. 입력을 검증하고 E·wire UUID·stream/seq·시각·counts를 확정한다. counter/seq 예약, active 전이 정보, 완성된 local record와 대상 날짜 파일명을 `pending_append`로 AtomicFile에 저장한다. 새 E의 started pointer도 이때 고정한다. 재시작 시 날짜·시간대가 달라도 원래 파일로 재생한다.
2. JSONL에 같은 record와 개행을 append하고 fsync한다.
3. active 확정(begin이면 유지, terminal이면 해당 E만 제거)을 state에 반영하고 `pending_append`를 지워 저장한다. 그 뒤에만 begin/finish 성공을 응답한다.

재시작 시 개행까지의 행을 읽는다. `pending_append`와 같은 stream/seq의 완전한 행이 있으면 전체 내용 일치를 확인하고 3으로 간다. 없으면 저장된 record를 같은 seq/시각/UUID로 2부터 재생한다. 내용 불일치, 완전한 JSON 불량 행, 내부 seq 누락은 fail closed다. 부분 tail만 기존처럼 truncate+fsync한다. pending 처리가 끝나기 전에는 다른 seq를 발급하지 않는다. begin 응답을 잃으면 잔류 active의 interrupted로 남고, finish fsync 뒤 죽으면 원래 terminal을 확정한다. 저장된 finish를 별도 interrupted로 바꾸지 않는다.

그 뒤 미완 active를 E마다 한 번 interrupted로 닫는다. 복구 terminal도 같은 pending_append protocol을 쓴다. 새 process에서 복구를 반복해도 terminal은 한 번뿐이다. 같은 process에서 IO 오류 뒤 재진입하는 경우도 매 writer 진입마다 pending_append를 먼저 확정한다(초기 recovered flag 한 번만 검사해서는 안 됨). cleanup은 pending_append 확정 뒤에 하며 그 payload를 retention 밖에 무기한 보관하지 않는다. 완료 wrapper가 이미 retention으로 삭제됐어도 state의 high-water와 active 정합성을 유지한다.

이 설계는 현행 native singleton과 같은 Android process 안의 여러 Flutter engine을 전제로 한다. 다른 OS process의 살아 있는 active를 재시작으로 처리하지 않는지는 M4b에서 호출 경로를 확인한다. 여러 OS process가 실제 존재한다면 process owner 생존 판정 설계를 먼저 보완하고 이 전제로 구현하지 않는다.

### 4.2 1 → 2 일회 변환

1. writer.lock을 잡고 AtomicFile(.bak 포함)에서 v1을 읽는다. 구 `recover()`는 호출하지 않는다. 전송·새 begin·cleanup 전에 이관한다. 모르는 version은 거부하고 원본을 보존한다.
2. JSONL의 부분 tail만 복구하고 완전한 행, owner/stream, seq, 기존 state 정합성을 검증한다. 완전한 행으로 last_seq 지연분을 보충한다. 기존 ACK/gap/probe를 추정하여 진전시키지 않는다.
3. v1 완전한 행은 **고쳐 쓰지 않는다**. row.run_id, seq, 시각, terminal, owner/epoch는 그대로다. legacy 행 사이의 E 대응을 추측하지 않는다. 과거 행을 읽을 때 `(install, stream, seq)`가 행 식별자이며 correlation은 `legacy_unknown`이다.
4. v1 active를 옛 run key 사전순으로 순회하여 각 entry에 새 generation의 순차 E를 할당한다. 옛 UUID는 wire UUID로 유지하고 correlation=null/legacy_unknown, started pointer=null로 저장한다. 구 active에는 started seq가 없으므로 과거 terminal과 run UUID가 같다는 이유만으로 닫지 않는다. started_ms와 occurred_at의 근접성도 증거가 아니다.
5. streams의 pending/probe와 구 완전 JSONL을 바꾸지 않고 변환된 state를 **한 번의 AtomicFile commit**으로 version 2로 만든다. commit 전에는 v1이 정본, 뒤에는 v2가 정본이다. 그전에 interrupted를 append하지 않는다. 도중 종료되어도 원래 v1 또는 완성된 v2에서 재개한다.
6. v2 commit 뒤 이관 active에 한 번 interrupted를 append한다. 이 terminal은 record_version=2와 새 E를 가지므로 이후 복구에서 해당 E만 닫을 수 있다(null started pointer는 이관 실행에 한해서 서로 일치). 구 pending이 있다면 그 범위보다 뒤의 seq이며 먼저 있던 pending payload/ACK를 바꾸지 않는다. legacy started를 새로 만들어 내지 않는다.

v1에서는 terminal fsync 후·active 제거 state 저장 전 crash와, 과거 terminal과 같은 UUID의 새 active를 완전히 구분할 수 없다. **active를 지우지 않고 interrupted를 한 번 남기는** 쪽을 선택한다. 이때 completed와 interrupted가 같은 옛 UUID로 겹칠 가능성을 수용하고 legacy_unknown을 유지한다. 이관 전 이미 active가 사라졌다면 재구축하지 않는다. 이 모호성을 새로운 keyed 대응 증거로 바꾸지 않는다.

### 4.3 pending·ACK·downgrade

기존 pending batch는 같은 batch_id, expected_ack_seq, rows, gaps, 순서, canonical payload digest를 유지하여 재송신한다. 과거 row.run_id를 현재 keyed ID로 교체하지 않는다. gzip 등 전송 인코딩과 canonical payload identity는 구분한다. 신구 행은 섞일 수 있으나 wire projection은 모두 v1이다.

전송 뒤 ACK를 잃었으면 같은 batch를 재송신하고 정확한 ACK만으로 cursor를 진전시킨다. 401 뒤에도 같은 owner의 JWT만 쓴다. 409는 기존 probe, 만료는 기존 gap/stream-conflict 규칙을 따른다. 앱 변경이나 migration을 ACK로 간주하지 않는다. retention으로 pending payload를 지울 때 기존 probe를 먼저 저장하는 순서를 유지한다.

구 binary는 v2를 거부한다. v2를 version 1로 되돌리는 downgrade, 파일 삭제, cursor 되감기는 제공하지 않는다. 로컬 손상 시에도 진단 failure를 남기고 자료를 버려 새 stream을 임의로 시작하지 않는다. release rollback이 필요하면 v2 reader를 포함한 호환 binary를 준비한다. 이것은 schema 역변환이 아니다.

## 5. 결정 4 — identity/epoch와 health의 경계

begin은 owner와 login_epoch를 한 번 snapshot하여 active에 고정한다. owner 없는 작업은 기존 `unbound` 영역에 남기고 나중에 로그인한 user에게 귀속시키지 않는다. correlation 있는 begin은 그 correlation의 owner/epoch가 현재 workLogIdentity와 일치하는지 Dart에서 검사한다. 로그인 교체를 발견하면 keyed로 시작하지 않는다.

begin 뒤 A/e1 → B/e2 또는 A/e1 → A/e2로 바뀌어도 해당 handle의 finish/recovery는 A/e1로 기록한다. logger는 진단 귀속만 다룬다. 실제 데이터 전송 중단 책임은 uploader auth/snapshot fence에 있으며 로그 성공을 전송 허가의 근거로 삼지 않는다. B의 flush/read/export/ACK에서 A의 자료를 다루지 못함을 시험한다. 같은 owner의 옛 epoch 로그 재송신은 기존 owner 단위 diagnostics 사양을 유지한다.

`health.attempt_id`는 기존 session pre-send helper와 prefs bridge 경로를 유지한다. native execution counter나 begin/finish 때문에 attempt를 발급·갱신하지 않는다. K 하나 안에 여러 E와 session attempt가 있을 수 있다. work_log K와 health attempt를 동일시하거나 서로 대체하는 getter를 만들지 않는다.

## 6. public Dart API 제안(구현 아님)

기존 category/stage/action, result/counts callback과 기존 호출을 유지하며 named optional correlation을 더한다.

```dart
// signatures only; constructor validation/implementation is M4b.
class WorkLogCorrelation {
  final String runId;       // lowercase UUID, pinned UploadRunSnapshot.runId
  final String owner;       // pinned owner
  final String loginEpoch;  // pinned workLogIdentity login epoch
  const WorkLogCorrelation({
    required this.runId, required this.owner, required this.loginEpoch,
  });
}

// additions to WorkLog:
static Future<WorkLogRun> begin(
  WorkCategory category, WorkStage stage, {
  WorkLogCorrelation? correlation,
});
static Future<T> track<T>(
  WorkCategory category, WorkStage stage, Future<T> Function() action, {
  WorkLogCorrelation? correlation,
  WorkResult Function(T)? result,
  WorkCounts Function(T)? counts,
});

// WorkLogRun public getters; finish signature stays unchanged.
String? get executionId;       // opaque native handle, null if unavailable
String? get correlationRunId;  // accepted correlation only
String? get wireRunId;         // accepted native wire UUID
@Deprecated('Use executionId for the local handle')
String? get id;                // alias of executionId; never a join key
```

`WorkResult.checkpoint('checkpoint')` 추가를 제안한다. 기존 wire schema/codes에 있는 코드이므로 서버 추가는 필요 없다. preflight 종료를 upload completed로 오인하지 않도록 다음 절의 용도로 쓴다.

새 channel message는 `workLogBegin`에 `local_api_version:2`, owner/epoch/category/stage와 nullable correlation_run_id를 전달한다. native는 E와 fallback UUID를 발급하고 `execution_id`, `wire_run_id`, `correlation_run_id`, `stream_epoch`, `start_seq`를 반환한다. `workLogFinish`는 `local_api_version:2`, `execution_id`, result_code/counts를 받는다. 구 `run_id`를 finish ID로 해석하는 암묵적 fallback은 금지한다. Dart/Kotlin은 같은 앱 업데이트로 전환한다. API version 혼용은 정해진 writer failure로 처리하며 keyed ID를 execution에 대입하여 계속하지 않는다.

logger 불가 시 기존 `work_log_writer_failure` marker와 inert handle을 유지한다. action 실행 여부는 uploader gate/fence가 결정한다. 응답 없는 begin을 새 E로 자동 재시도하지 않는다(첫 begin의 durable 여부가 불명). active는 다음 process recovery에서 interrupted로 남길 수 있다. finish도 다른 E로 재시도하지 않는다. 기준 소스에서 `.id`를 UUID로 송신하는 기존 Dart 사용처는 발견하지 못했으나 M4b에서 저장소 전체 이용을 다시 검색한다.

## 7. 결정 7 — uploader begin 시점과 muse-mobile 요청

**권고안은 preflight와 keyed 실행을 별도 execution으로 나눈다.** started를 사후 변경하는 late-bind API는 만들지 않는다. K를 모르고 시작한 로그를 같은 K로 소급 변환하면 이미 frozen pending/ACK가 된 started identity를 깨뜨린다.

M4c에서 muse-mobile에 요청하는 순서:

1. 현행처럼 execution별 lease owner로 upload lease를 잡는다. busy는 begin 0회, session attempt 0회, upload_runs 무변경이다.
2. lease 획득 뒤 **correlation 없는 preflight handle**을 시작한다. 기존 gate, token/context 확인, lane 판정, keyed snapshot 확정까지 여기에 포함한다. category/stage는 기존 upload/upload, counts는 전송수를 포함하지 않고 0이다. 계약에 새 stage/code를 추가하지 않는다.
3. 조기 return은 preflight만 deferred/notEligible/failed의 기존 결과로 닫는다. 예외는 request_failed, process kill은 interrupted다. 미로그인은 unbound다. preflight wire UUID는 독립적이며 join unknown을 수용한다. lease/store open 자체의 실패는 현행처럼 begin 0회로 두고 가상의 작업 이력을 만들지 않는다.
4. gate 성공 및 snapshot 확정 뒤 preflight를 terminal `checkpoint`, counts 모두 0으로 닫는다. checkpoint는 준비 경계 기록이며 upload 완료나 coverage 진전이 아니다. 이후 upload 결과에 preflight counts/duration을 더하지 않는다.
5. owner/login_epoch와 UploadRunSnapshot fence를 재확인하고 **같은 lease를 유지하며** `WorkLog.track(..., correlation: WorkLogCorrelation(...))`로 keyed execution을 시작한다. 확정된 snapshot/runId를 runtime/envelope/uploader 결과에 그대로 전달한다. 다른 resolver/prefs 재조회로 K를 교체하지 않는다. upload session 요청과 ingest envelope 전송보다 먼저 수행한다. preflight의 auth 갱신·광고/status 조회 HTTP는 허용하며 이를 ingest 전송수로 세지 않는다. M1b gate가 upload session 요청까지 포함한다면 그 요청을 keyed 구간으로 옮길 경계를 muse-mobile이 먼저 제안해야 한다.
6. fence 불일치면 같은 execution을 새 K로 갈아 끼우지 않는다. context_mismatch로 중단하고 다음 새 실행에서 새 snapshot을 잡는다. keyed 없는 legacy lane/해결 fallback은 correlation=null인 별도 실행으로 기록하며 keyed로 보고하지 않는다.
7. keyed handle은 action의 finally에서 한 번 finish한 뒤 lease를 해제한다. 기존 외부 track을 통째로 남겨 upload 전체를 추가로 감싸지 않는다. 두 실행의 경계를 명시하여 같은 전송을 이중 계산하지 않는다.

요청 인터페이스는 `begin/track(correlation:)`, 수락한 identity를 반환하는 handle, `WorkResult.checkpoint` 세 가지다. muse-mobile은 `_runUpload`의 gate/resolve 경계를 분할하고 pinned auth identity와 snapshot을 함께 전달해야 한다. 기존 `onResolved`의 사후 통지만으로는 부족하다. M4b는 native/Dart logger만, M4c uploader 배선은 muse-mobile 소유다. preflight checkpoint와 keyed 본 실행의 두 단계가 기존 화면에서 오해를 만들지 않는지 M4c에서 검수한다. 화면 변경이 필요하면 소유자에게 요청한다.

## 8. 결정 6 — fixture·검증 계획

합성 자료만 쓴다. M4b는 Kotlin/Robolectric의 실제 파일+fsync/AtomicFile+fault injection, Dart MethodChannel 시험으로 아래를 만든다. M4c는 실제 uploader/runtime/diagnostics delivery를 통과한다. mock 최종값만으로 native 재시작이나 exact join을 입증하지 않는다.

| fixture / 조작 | 필수 관측·합격 조건 |
|---|---|
| v1 active만, terminal만, 양쪽, 빈 state | install/stream/ACK 유지. active만 한 번 interrupted, terminal만 있으면 추기 없음. 두 번째 재시작은 증가 없음 |
| v1 A(K) terminal → B(K) active, 같은 ms 행, started append 전 crash | 과거 terminal이 B를 지우지 않음. active를 한 번 legacy_unknown interrupted. 시각으로 연결하지 않음. 모호한 completed+interrupted를 허용함을 명시한 oracle |
| v1 pending 미전송 / 전송 뒤 ACK 소실 / probe / gaps | 이관 전후 canonical payload/hash/batch_id/expected ACK/row 순서 일치. recovery 새 terminal은 pending 뒤. 재송신 exact ACK만으로 진전 |
| 부분 tail, 완전하지만 불량 JSON, 모르는 record/state version | 부분 tail만 truncate. 완전한 손상·모르는 version은 failure, 기존 자료 초기화 금지 |
| migration commit 전후, .bak 복원 | 원래 v1 또는 완성 v2. interrupted 중복 없음, pending 무변경. v1 recover의 구 삭제 처리 실행 금지 |
| v2 A(E1,K) finish → B(E2,K) begin → process death | rows는 started/completed/started/interrupted, E1≠E2, 모든 wire K. B만 복구. 다시 재시작해도 terminal 증가 없음 |
| 같은 E begin/finish 재투입, 옛 handle, 다른 generation | native 거부, seq/active/pending 불변. 같은 K의 별도 E와 여러 engine begin 허용. counter는 retention 후에도 증가 |
| begin/finish 각 AtomicFile 저장 전후, append 중, fsync 뒤, 응답 소실 | prepared record를 같은 seq/시각/UUID로 재생하거나 확정. started 1개/terminal 최대 1개. 같은 seq의 다른 payload는 failure |
| engine detach와 다른 engine 지속 | 대상 engine E만 interrupted. 같은 K라는 이유로 다른 E를 지우지 않음 |
| login A/e1→B/e2 및 A/e1→A/e2, unbound→login | finish는 옛 귀속. 새 user로 재귀속 금지. owner별 read/export/flush/ACK 분리, uploader fence 전송 거부 |
| 신구 JSONL 혼재, 14개 날짜/20 MiB 정리, pending 만료 | wrapper와 내부 metadata도 정리. gap/probe는 삭제 전 durable. high-water 유지, 실행 이력으로 state 무제한 증가 금지 |
| wire schema 정례와 금지 field | correlation K와 fallback UUID 모두 v1 validator 통과. execution_id 추가, run_id=null/unknown/opaque E 거부. row 1024 B, batch 32행/16 KiB 상한 유지 |
| Dart 구 호출/새 correlation 호출, native 불가·API mismatch | 기존 action/result/counts/finally 유지. finish는 E, wire는 K. writer failure marker, unknown을 keyed로 위장 금지 |
| uploader busy, gate 조기 실패, 예외, keyed 성공, scope 변경 | busy begin 0. 조기 실패 unknown preflight만. 성공은 checkpoint preflight와 K 본 실행. 각 finally 한 번, lease 유지, 옛 K로 HTTP 금지 |
| 같은 K의 session 재시도, diagnostics HTTP 재송신 | E와 health attempt 별개. 실제 envelope/receipt K와 keyed work_log K 비교. session 미발급/거절도 attempt helper 값 유지, 미ACK payload 불변 |

M4b 검수는 plugin native 시험, 관련 Dart 시험, analyze, 전체 `flutter test`, diagnostics 계약 hash를 고정 SHA에서 확보한다. M4c 결합 시험과 최종 M6 전체 시험에서 다시 실행한다. adb/실기기·실서버는 이번 작업에서 사용하지 않는다.

## 9. 설계 검수에서 남길 위험

- v1 소실은 완전 복원 불가다. 모호한 active의 보수적 interrupted는 옛 terminal과 중복될 수 있다. migration을 정확한 과거 실행 재구축으로 취급하지 않는다.
- wire v1은 E를 전송할 수 없다. 정확한 K join은 회복하지만 같은 K 안의 실행 단위 서버 분석은 해결하지 않는다.
- pending_append와 migration은 writer의 장애 복구 경계를 넓힌다. 구현 전 Astra 검토와 M4b crash-point oracle이 필수다. 단순한 active key 교체로 끝나지 않는다.
- preflight와 keyed의 두 로그는 의도한 기록 단위 변경이다. checkpoint를 completed로 표시·집계하지 않고 전송수를 중복 가산하지 않음을 M4c에서 확인한다.
- v2 downgrade 불가와 OS process 전제는 출고 전에 확인한다. writer 장애가 있어도 upload 성패를 위장하지 않고 진단 failure와 unknown을 구분한다.

후속 착수 조건: 오케스트레이터가 이 고정 문서를 Astra 설계 검토에 올리고, 통과 뒤 M4b를 발주한다. M4b R2와 M1b R2 뒤에만 muse-mobile이 M4c를 배선·통합한다.
