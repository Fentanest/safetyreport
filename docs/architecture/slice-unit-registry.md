# Product slice units (D71)

`CampaignSliceWiring.defaultUnits` registers U-M2 followed by the five descriptors
from `SliceUnitRegistry.product`. Construction does not open a database, read a
session, issue a permit, or invoke a business body. The existing scheduling
`enabled` flag and auth/services factory ownership remain unchanged.

The authprod prepared-unit controller captures one opaque ticket in each actual
native child execution before starting any body. `ProductSliceUnit` consumes that
same `UnitAuthSession`; it neither captures again nor uses a driver writer. Scope
requests contain fingerprint/dataset/local/connection/epoch/grant, with DB UUID
checked separately. The common product bridge and core remain the only owners
of canonical auth validation, native write admission, one SQLite transaction,
its real write context, rollback and actual Close.

| Unit | Approved owner entry | Preserved business binding | SQL composition |
| --- | --- | --- | --- |
| U-N | `runCampaignLane` / `CampaignSender.send` | incoming directive key/status/advertisement, M2 board builder, W4 snapshot/run ID, attempt and both leases | required original runner for schema, resolver helper, manifest/checkpoint/freeze/retry/lease cleanup and envelope state |
| U-R | `runReconcileStep` / `CampaignReconcileSender.step` | stored committed open attempt, expectedAttemptSeq, original W4 ID and six-key snapshot, fresh paired lease token; campaign advertisement does not gate it | common tx/WC passed to original reconcile pre/post ScopeFence, K preparation/sent/settlement/backoff and cleanup |
| U-C.recv | `ChallengeCoordinator.runDue` | original queue lease, durable received request ID and row identity | separate writer admission for claim/request ID and every late ACK/retry/yield/close |
| U-C.local | `ChallengeCoordinator.sweep` | original persisted ACK expectation, copy provenance and disposition/queue CAS | original AtomicV3State uses the injected runner; nested helpers join its tx/WC; HTTP zero |
| U-G | `ReconcileGc.gcStep` | original C/D rules, proof pin, 14 days and actual reopen, signal-generation CAS and per-event budget | schema/quota/cursor/resolution/audit/delete/reopen all use the original runner; mandatory `m1eChdispGateForGc` plus `requireDisposition` |

U-N, U-R and U-C.recv have `NetworkGatedUnit`. U-R also has `UploadPauseGate`;
local or known server upload pause prevents its entire caller, including schema,
session, signing and HTTP. The lane retains its own pause defense. Local recovery
and GC remain reachable when network gates close. U-N uses the existing
`ConsentCatchup` protocol/directive providers and approved `CampaignBoardBuilder`;
no campaign authority or manifest algorithm is recreated in the registry.

Session proof/sequence/signing/HTTP run outside SQL. Registry injects
`issueCampaignSliceSession` from the existing `v3/app_runtime.dart` entrypoint;
the unit delegates through `SliceSessionIssuer` and never constructs a runtime.
Missing issuance injection fails closed. The attached runtime consumes the
already opened store and unit runner; it does not install auth,
bootstrap, open another store or enter another driver. Attestation SQL lease and
session-attempt fragments use that runner; preferences are published after SQL
settles. Challenge HTTP retains the original account/deadline/401 checks and
also observes native Running plus the pinned product identity/scope before send.

`CampaignStore` without a runner is a reader. Mutable roots/init reject missing
writers. Bound helper calls consume the provided transaction, opaque original
ticket and WC. `SqlV3State` product roots come from the trusted bridge; bound
views preserve the original core ticket/WC across joint helpers. Authority,
cleanup and stale-scope failures cannot be treated as M1e storage errors or
trigger raw compensating writes. A business false is mapped only after its
exact common rollback and Close. Observed/replayed executions acquire no writer.

Due is read-only under the original inactive ticket view: no capture, writer,
checkpoint, session or HTTP. Owner APIs supply reconcile/GC/challenge floors;
normal campaign scheduling retains created/start delay, retry and lease floors.
The quota admission hook only reads the uploader's actual supplied transaction.
A process Expando marks actual Database connection objects after authorized
`recordReopen`; repeated units/captures on one connection do not increment it.
Durable reopen count and deletion decisions stay in the original GC store.
The original 100ms/20-event GC pass budget starts after authorized metadata
preflight. Native admission/Close latency before the event loop cannot consume
an entire pass with zero visited candidates. Event transactions still settle
fully before yielding; the original budget constants and event boundaries remain.

## Verification boundaries

The new product tests use file SQLite, actual ProductAuthFence/core and the
M1f write-port adapter. Native transport is the existing native-control reference
model; session/signing/HTTP boundaries are test doubles. These are not physical
MethodChannel/device tests or server validation.

- `control/product_registry_test`: all six registered before I/O, real slice
  reaches the five SQL writers in order, permits belong to their child, D54
  caller zero, and network-independent local/GC progress.
- `campaign_authorized_lane_test`: real W4/envelope/manifest/commit and child
  Fenced before schema yields SQL/session/HTTP zero with the driver still Running.
- `reconcile_authorized_step_test`: original K write-ahead/sent/settlement,
  exact snapshot/lease/attempt/WC and stop while HTTP is pending.
- `challenge_authorized_recv_test`: stop while HTTP is pending rejects late
  ACK/retry/close storage, no storage-error relabeling, normal reentry preserves
  the original durable request ID.
- `challenge_authorized_local_test`: local HTTP zero, child-only revoke,
  positive ACK/disposition/queue joint commit and postguard rollback.
- `reconcile_authorized_gc_test`: approved GR-C evidence, original 14-day/reopen
  sequence, D7 disposition, event-level audit/delete rollback and child-only revoke.
- `campaign_authorized_store_test` and `store_sql_participation_test`: missing
  writer/root/foreign DB/context/executor rejection, helper transaction identity,
  business decline rollback and metadata/schema admission.

Legacy algorithm tests receive explicit fixture SQL runners; their business
assertions and sequence counts remain unchanged. Those fixture calls are not
counted as product lifecycle evidence. Authprod-owned test changes are limited
to existing ProductAuthFence/core writer seed/call connections, as authorized.

## Legacy core writer compatibility

M3b's existing LegacyProductAuthority also owns an original core ticket and actual
WC, without a consumer UnitAuthSession. `legacyAuthorizedSqlState` requires both
non-null original core objects and the same transaction. It delegates binding to
`SqlV3State.inWrite`; it neither captures nor grants authority. LegacyOutbox now
requires the SQL-view factory explicitly, and runtime supplies
`authority.sqlState`. Its evidence-only state views are explicitly read-only.
Business decisions and existing A18/A19 expectations stay unchanged. The added
ticketless-state counterexample requires rejection, rollback of an earlier SQL
probe and actual native Close. Raw algorithm fixtures remain explicit test-only
connections; there is no ticketless product fallback in this new factory.
