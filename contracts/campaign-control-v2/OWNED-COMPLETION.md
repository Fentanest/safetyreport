> **Current Q1 correction: optlink-4.3** — see [INTAKE-COVERAGE.md](INTAKE-COVERAGE.md)
> and RECOVERY-QA.md fixed coverage/aggregation section. Same14/version1 wire fields;
> required67 subsource reads,all scopes/raw secure slots/native key-counter inventory.
> Unsupported/read failure is never absent. CONTROL Dart consumer ACTUALLY verifies
> JWK signatures; UPLOAD supplies pure inputs. Accepted4.1 key/Q2/platform rules stay.

> **Current correction: optlink-4.1.** [RECOVERY-QA.md](RECOVERY-QA.md) is normative
> for required sourceEvidence/intakeReadSet, phase×alias publication, platform24/28,
> case29's split and all-affected-root checks, and exact frozen-key verification.
> Old3386e34d source notice without evidence is rejected; no implicit fallback.

# Current frozen optlink-4.1 boundary

D221 Android recovery + D228 case59 limited exception + D227 iOS B are authoritative.
Business24/channel12. Old boundary sections below remain; historical decision-pending
labels are superseded by these selected policies. No generic unknown-fresh permission.


## The missing link in the inspected code

Dart18ba2bfb: background_login_check.sendWorkerFinish begins finish before
finishWorkerAfterDbClose, then sends resourcesEnded=true. worker_finish catches
close failure. OwnershipBroker.completionProof skips owned-work checks for legacy.
Kotlin9fed9d98: CommunityBackgroundWorker.ready returns only task/run_id; finish
uses outcome and destroys the engine. CampaignControlChannel has a separate serial
queue and unrelated default engine UUID. None is an original completion source.
These paths must be wired as below; resourcesEnded/void-close never authorizes GC.

## One native memory binding per engine, before any control DB access

Native creates CompletionSession {sessionId(UUID),engineId(UUID),kind(worker|engine),
runId(UUID for worker; null for ordinary engine), state, serial, root?, cache?}.
For a CommunityBackgroundWorker this happens AFTER retired-task classification,
before FlutterEngine creation. Set CampaignControl.engineIdentity around that engine
construction and map it to this session (or pass the actual native context through
the existing thread-local registration). CampaignControlChannel captures **the same
session object and serial executor**. No second engine ID/serial/session per client.
This memory context attaches a root reference only when a permitted real v2 call
lazily attaches the root. ready never calls get/attach/status/open SQLite.

Existing community_work.ready adds completionSession, and run_id must equal its
runId. It also returns controlBinding=null or the currently bound root identity/
generation/dartRoot capability from native memory, never by get(). This idempotent
ready re-observation resolves a lost first status reply without creating a root. Common status adds the **same** completionSession. An ordinary foreground or
plugin-owned engine gets kind=engine/runId=null in status. Native root binding is
recorded from its real attachment/ledger; caller IDs never select or create one.
The local ws-N label stays local and is not converted into a native session UUID.

## Exact Dart source/API (CONTROL Dart owns it)

OwnershipBroker keeps the native binding with its existing engine transport;
bindWorkerSession also records that binding from ready, validated against any
subsequent status. NativeCompletionBinding is decoded only by the engine/worker
adapter, not a widget-supplied identity. Source mismatch blocks completion.

`OwnershipBroker.prepareOwnedCompletion(binding, worker?, closeSource)` returns
a sealed `Future<OwnedCompletionResult>`: Ready(private proof),
NoControlScope(never used control), or Pending(original obligation). Null/failed
status is not treated as never-used. The worker with no root still forms its
private unused-scope completion against the native ready session; native checks
actual root absence. Existing-binding attempts with a lost status reply must be
resolved from the same session/status, never replaced by NoControlScope. The proof's constructor is library-private. Implement the completion collector
inside the existing ownership library (a part file is sufficient) so its sealed
RelatedCloseResult constructor is callable only by the original narrow resource
adapter after actual manager confirmation. worker_finish delegates to this
collector; callers cannot manufacture RelatedCloseResult from a bool or string.
The method is single-flight for that original engine/session and:

1. Seals normal actual starts/child registration (including legacy mode); joins
   its registered actual operations, bootstrap, children and related raw
   SQL/HTTP/stream/file continuations. Resolves/ACKs all original intents and
   cleanup obligations. An observed/unowned resource cannot create a proof.
2. Calls the narrow related-resource close source. The source returns a sealed
   RelatedCloseResult bound to this session/candidate, confirmed only after the
   **raw** close/borrow-release future and existing manager acknowledgment.
   Throws/failed/unknown preserve pending. No result from the old swallowing
   finishWorkerAfterDbClose helper is admissible. Independently manager-owned
   shared connections are not force-closed; this scope's own obligations must end.
3. Registers actual close/finalizer I/O BEFORE invoking it and joins it; then checks
   current work/owner revision, pending actual/child/bootstrap/cleanup/request/ACK
   counts again. All worker modes use these tests. Only then creates immutable
   {nativeBinding,completionId(UUID),ownerRevision} and completionReady state.
   Future completion/close callback is evidence, not a timer or literal count0.

The existing sendWorkerFinish is the sole worker encoder. It uses this method
AFTER the dispatch actual future; it must no longer cache a pre-close proof.
Caller cannot pass a bool, closed string or replacement owner to mint the proof.
The close source is the trusted original manager/wrapper, not native heap/socket
inspection. If source logic falsely claims done native cannot detect every such
bug; original gateway/raw-Future/manager tests remain mandatory.

`ControlV2Transport.finishOwnedScope(OwnedScopeCompletionProof)` accepts only that
original broker proof and revalidates its sealed revision/binding. It sends the
schema's args_finishOwnedScope. No ordinary client dispose/end sends this notice.
If the engine has **never used** control, return a private NoControlScope result
without making this v2 call (not even status); unselected control calls remain0.

## Smallest wire addition and existing Worker finish

The 24 business mutations stay. One lifecycle method finishOwnedScope is added to
the existing v2 channel (10 ->11). It is NOT executeRequest, grants no work, stores
no operation_receipt/cursor and never creates/attaches a root. Payload is original
identity/generation, dartRoot's existing producerCapability, native sessionId,
private completionId and ownerRevision. No resourcesEnded or six-domain proof.

Before lazy ledger() access the native channel handles this method against its
already-bound session/root or cached result. No root -> CompletionUnavailable,
no get/attach side effect. Wrong session/generation/engine/binding/capability ->
CompletionMismatch/Foreign. Native never chooses a root by the supplied rootId.

For an attached worker: after OwnedScopeClosed ACK, send existing community_work
finish with {outcome,completion:{sessionId,engineId,runId,completionId,ownerRevision,
control:closed}}. Native checks that exact session's cached closure ID/revision
before acknowledging task outcome/destroying its engine. Reply is workerFinishReply.
For a never-attached worker: same private source proof, control:unused, no v2 call;
Native independently checks rootWasEverAttached=false and its accepted-control
queue/effects0. This closes no control DB and does not claim every unrelated
subsystem's handle was released. Legacy resourcesEnded-only/outcome-only requests
cannot close a root or be treated as positive owned completion.

Pending proof/close failure sends no positive notice. Timeout/onStopped may report
its task result/revoke admission but MUST NOT manufacture source completion or
call the old unconditional destroy/GC path for live related control work. Separate
workResultSent, ownedScopeClosed and engineDestroyed guards; returning a WM result
is not permission to collect a root. Retain the engine/source needed for pending
cleanup, reattempt the same completion from original completion/ACK callbacks.
No new polling scheduler is added. Actual unresolved detach stays pending until
real confirmation or ProcessGone; normal completed scopes must not remain pending.

## What native must check, besides the source notice

Session admission closes at receipt under the **same session serial boundary**
as all accepted channel calls; recheck it before execution/get/attach. Drain earlier
accepted calls and native effects; allow only original resolve/ACK/cleanup against
an already-existing root while closing, never fresh bootstrap/reserve/enter/start.
Then closeAdmission on that actual attachment and run internal closeActualRoot:

- Same original session, object-bound attachment and epochs/generation/producer.
- Native validates the bound original session/capability and immutable completion
  ID/revision. The source, not native heap inspection, validates its sealed Dart
  candidate. No unresolved native
  pending/head/receipt/ACK/cleanup refs (not just receipt count); native effects and
  queued calls0, except this finalizer's bookkeeping itself.
- No Reserved/Running/Revoking/Fenced participant, Granted/InUse permit or Held/
  Stale barrier requiring this root. Terminal GC obeys parent/permit/ref checks.
- Actual related source join/manager close was provided by the original adapter;
  unknown is not terminal. Finalizer starting new physical I/O remains registered
  and blocks completion; it cannot enroll between final check and deletion.
- Hold the existing admission/serial fence through final current-state inspection,
  terminal GC, stream/producer removal and irreversible Closed. Manager reads are
  prepared outside SQLite locks, with original owner revision and monotonic existing
  release acknowledgment; no separate read-true then later delete gap.

Busy/live/ref -> CompletionPending, keep the same completion pending and engine
ownership. Lifecycle errors use accepted=null (there is no request sequence to
cancel). Fault/ambiguous commit preserves uncertainty, no forced Closed.

Native caches one immutable successful completion result per session until teardown.
Same ID/revision/payload -> identical OwnedScopeClosed, no extra GC/work. Changed
payload -> CompletionMismatch. Special cached handling precedes ordinary closed-root
checks. Late ordinary status/calls cannot recreate a closed session/root. Detach
releases only its session registry entry after queues/references end; no unbounded
global closed-session history. Failed/unconfirmed finish retries the original ID,
not a new cleanup intent. Do not destroy before sending the matching ACK.

## Actual root lifetime, including foreground/iOS

Auth preparation, account protection and each normal unit end their own resources
and ACKs; **they do not close the engine root after every unit**. One root is reused
by all clients throughout the engine. Per-operation terminal GC solves long runs.
A selected background worker closes at its original dispatch completion as above.
An ordinary engine uses the same prepareOwnedCompletion/finishOwnedScope helper
once BEFORE controlled engine disposal. FLOW's existing AppExit/engine-owner hook
must await this helper, not infer completion from AppExit.closeDatabaseBeforeExit
(which also has a timeout). If exit continues without actual confirmation, send no
positive notice; native detach only seals admission and keeps uncertainty. No main/
FLOW file is edited by the contract owner. CONTROL Dart provides the callback;
FLOW owns its single exit-hook integration. A forced OS/process death is recovery,
not a successful normal-completion measurement.

Plugin legacy backgroundTaskDispatcher has no community_work Worker owner. Its
adapter closes an already-used control root with this same engine binding before
returning to the plugin; unused control returns without v2. iOS uses engine mode
and this supported-control disposal path, with no Android Worker/WM simulation.
1000 normal controlled-disposal roots must leave0 on both supported platforms;
forcing every idle foreground root into permanent CleanupOnly is incomplete.

### Worker/foreground integration hooks and ownership

CONTROL Dart provides prepareOwnedCompletion and the validated transport encoder,
and updates background_login_check/sendWorkerFinish, worker_finish, broker/transport
binding. Kotlin owns NativeCompletionSession/worker/channel routing and the shared
serial barrier. Swift implements the same engine session/finishOwnedScope path,
not the Android Worker channel. FLOW owns the thin AppExit/pre-disposal call site;
CONTROL supplies the callback. A normal foreground engine keeps one root during
auth preparation/account transition/normal units and closes it only before its
controlled disposal. Forced exit without source confirmation leaves uncertainty;
do not claim this as normal1000 roots PASS. These are the only new lifecycle wires,
not a new observation system.

Native ownerRevision is a repeat/binding consistency check, not an independent
measurement of the Dart heap. Source checks its sealed revision on every retry.
Neither ready.controlBinding nor a completion ID authorizes shared work. Native
producerCapability is the existing original root capability and must never be
printed. If completion is pending, callbacks retry that same completion; they do
not run task dispatch again or mint a new worker/session.

### Collector implementation type boundary

The implementation may organize these declarations as a part of ownership.dart;
these are the fixed roles/signatures, not public bool constructors:

- NativeCompletionBinding: adapter-decoded native session + immutable current
  control binding; worker ready and later status must name the same engine/session.
- OwnedCompletionCandidate: broker-private, created after normal enrollment is
  sealed. Related cleanup/finalizer still registers before starting and is joined.
- RelatedCloseResult: sealed, constructors private to the original completion/
  manager-adapter library. Confirmed only from actual manager close/borrow release;
  Failed/Pending retain original scope/attempt. Never adapt a swallowing void helper.
- prepareOwnedCompletion(binding,worker?,closeSource) -> Future<OwnedCompletionResult>:
  Ready(OwnedScopeCompletionProof), NoControlScope or Pending. For Worker mode the
  unused-control ready-session proof is still validated by native root absence.
- finishOwnedScope(proof) -> Future<OwnedScopeCloseAck>: the transport validates
  identical broker/binding, current sealed owner revision and fixed completionId
  before encoding. Caller cannot supply arbitrary payload/closed state.

The narrow source collector owns storage close semantics. A session whose related
manager work is only a released borrower may confirm that borrower, without closing
an unrelated shared connection. A missing/failed related close leaves Pending.
Native does not independently inspect that Dart Future; it checks the trusted bound
source notification plus its independent native closure invariants. These sources
must be implemented and tested, not filled with stub confirmations to unblock GC.

## Barrier completion and recheck ordering (optlink-3, normative)

Native stop release is not root completion. After safe internal stop retirement,
Fenced actual work/related raw Futures still join/end before original completion.
Normal stop owner release confirmation and ACK must be resolved, never turned into
successful cleanup from Foreign. Old unknown-origin rows stay conservative until
original release or independently proven ProcessGone.

Recheck native internal stop release/terminal collection after mismatch recording,
participant end, actual permit close, receipt ACK, actual native callback/effect
completion, nativePending removal, and the guaranteed original finish drain. In
particular native_request currently ACKs/collects **before** nativePending.remove:
if that pending blocked release, removal must schedule/run the safe final recheck
in the existing serial boundary. Do not wait for another owner, status poll, TTL or
new work to happen. Keep session→ledger lock order; never newly acquire a session
lock from inside ledger lock. Pass a stable existing-serial view or recheck after
leaving ledger lock within the original serial executor. Final ref check and GC
remain fenced against fresh admission/finalizer enrollment.

Dart DB mismatch order is mandatory:

1. Read actual UUID under the original SQL/storage scope. Carry typed null/different
   evidence associated with its original participant and consumer; no UUID fallback.
2. Roll back/finish the SQL transaction. Do not await native from inside a SQL tx.
3. Before ending/GCing that original participant/scope, preserve **one** typed
   dbResetObserved intent on it and notify using original handle/consumer. A native
   Fenced/Revoking state does not suppress the notification. Null/different/same
   actual UUID produces 1/1/0 notification intents respectively.
4. Resolve original reply loss, consume/ACK, then perform original cleanup/end.
   Failed/unresolved notification keeps the original obligation; do not create a
   new success intent or close the handle first. No dead slice caller counts as
   retained production coverage. A bootstrap without a participant uses its actual
   verification failure/Recovering path, not an invented observation handle.

Every bootstrap uses README's strict provenance source. Missing native bound is
not permission to create a UUID. Restricted original bootstrap/read/auth-pending
recovery may proceed through its existing protection while ordinary upload/new
account work is blocked. Never make recovery wait on its own normal admission.
Android verified reconstruction is required by D221; old unknown/failure safety cases
remain intact. D228 case59 is the only selected legacy-empty exception; iOS execution
is D227 deferred, with required DTO/build behavior now.

## D221 durable recovery lifecycle — frozen optlink-4.1

recoverControl.observe does not require a prior status session descriptor; its
actual channel memory session is authoritative. Recovery is eligible only before
ordinary ledger publication in a newly owned OS process. Source verification opens
only the native-issued original recovery-consumer chain; normal admission remains
closed even after the existing bootstrapDbVerified makes the candidate health Ready.
Original auth pending finishes with the same operation/target/generation under its
actual protection. No source can wait for normal admission to perform that recovery.

Final source lease/revision and native effect/ref checks precede candidate approval
stamp; matching approved journal is flushed next; normal admission opens last.
A crash between stamps forces revalidation, never an unchecked cached completion.
First creation separately writes owner intent before target creation, SQL UUID/meta
receipt together, actual close/no-replace publication, and activates creation evidence
before the first possible normal grant. No generic empty-file fresh or UUID fallback.

### Revision1 durable/source ordering

Persist planned stage name/epoch/archive identity first; only its UNPUBLISHED partial
stage may rebuild. Published candidate damage cannot become first-create. Actual
no-clobber publish is required. Cache each sourceVerified/pendingResolved applied
checkId+payload digest+result/next IDs in the same serial transition, before returning
or advancing visible challenge. New-process replay revalidates with new actual binding.
Source snapshot holds authority A/existing frozen F, not personal unsigned append P.
SQL transaction closes before native await; short final A/F recheck retains only its
shared-authority boundary. Actual source/read/close errors remain pending/Fault.
Activation-before-first-binding crash resumes with intact never-bound candidate and
original SQL D/op, never activation rollback. Selected profiles are D228 first_binding_exception/D227 defer_ios. The runner
executes only materialized selected steps and reports exact deferred obligations.

## Selected policy precedence (D228 / D227)

Case59 alone may admit the D228 pre-current-creator legacy empty/no-valid-control-row
with no receipt and successful reads showing no positive canonical UUID/account-change/
shared journal/receipt/context/auth/access/exchange/recovery trace. Any positive trace,
unreadable/malformed/close failure, valid control row, current creation/activation or
receipt mismatch excludes it. Preserve bytes and record LegacyEmptyException policy
lineage; never claim unknown old obligations restored or forge positive creation proof.
Local redacted policy event only, no identifiers/206. This narrow rule takes precedence
over earlier blanket ambiguous-legacy denial. Other unknown/corrupt states stay Fault.
D227 defers iOS46–53/55–59 as13 iOS release blockers [E9: +61 → 14]; actual DTO54/build and case60/core45
are required now. Android PASS does not establish iOS PASS. See README/EXECUTORS.

## optlink-4.1 execution/source correction

See RECOVERY-QA.md Q1/Q2/platform/execution/key sections and machine-readable
executionSupplements. SourceEvidence is REQUIRED in both source notices; initial
legacy vector is durably pinned and repeated unchanged after own adoption. OWNER
owns the exact-pair publication primitive; generic S1 nlink guards stay. Every common
open checks its publication journal. App min24 is separate from control28. iOS34/60
all-root barrier repair and29 native negative are NOT deferred; only recovery13 are.
case29 step5 is native_only; integration complete needs both fixed-source evidence
sets. ExistingKeyId is canonical-JWK SHA256,never server UUID or SPKI; use returned
existingPublicKeyJwk to actually verify retained P1363 frozen signatures. Missing
verification/mandatory supplement is incomplete,not PASS. Business24/channel12/case60 [E9: +case61, see CREATION-SCOPE F7]
and old core definitions/examples/first45 objects remain; four actions unchanged.

## optlink-4.4 unassigned cleanup before collector completion

Native deadline/onStopped can stopAdmission while Dart holds an issued-unassigned
intent. Normal collector already checks pending. Direct original ticket cancellation
(cancelUnaccepted cancel→local disposition→same endpoint ack) needs no work stage;
current clears on cancel,pending cancellation pins until ack,actual joins still required.
Collector cannot produce finish proof while either phase unknown. No engine/detach/
timeout substitute. See UNASSIGNED-CANCEL.md for exact wire,cache and close invariants.

## optlink-4.5 original participant/permit cleanup

Auto terminal state from stop/expiry is not original acknowledgment. Keep participant
and permit rows until original ordinary end/finish or applicable permit cleanup returns
Ended/Closed with native confirmation in the execute tx;then ACK/ref checks permit GC.
The collector still owns suppress/join/SQL close and pending intent replay. Allocation
ACK/Foreign/TTL/detach cannot close that obligation. ProcessGone and unresolved L1 are [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]
separate;ticket cancellation cannot erase a related original resource cleanup.

## optlink-4.5 native completion progress

COMPLETION-PROGRESS.md fixes native→Dart wake shape/producer/retained-revision delivery.
Private Dart listener before first attempt,same original packet and actual joins,
one single-flight per new progress revision;no polling/self-failure loop. Memory
callback is wake ONLY,not proof/grant. Last-event/ACK loss retains dirty revision for
bounded-rate event delivery retry;no timer finish or source-lost disposition. Source
success unsubscribes,late/foreign revisions replay0. L1 remains outside this notice.

## optlink-4.6 item5 P1/P2 precedence

COMPLETION-PROGRESS.md supersedes4.5 item5 delivery/termination ONLY. First original
worker finishReply(or foreground final reply) commit is terminal progress exactly
once even root closed;cached replay/failure/dequeue revision0. Received acknowledges
scheduling responsibility,NOT original result receipt. Optional terminalResult carries
ONLY already committed immutable reply+original packet digest through same callback;
ResultReceived confirms original private source acceptance. Until then keep result
delivery armed independently of event Received/Closed/root closure. No timer finish,
state polling,new decision/grant/release/revision. Fault/Pending without terminal
reply waits for actual progress. Handler never awaits finish. L1 stays unresolved. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

## optlink-4.9 controlled return/pop/onTaskStopped and bootstrap rundown

ENGINE-ORPHAN.md sections 2–6 add: legacy dispatcher never returns false/exception while
owned cleanup is Pending; executeTask registers onTaskStopped to seal and await the same
collector; AppExit awaits closeOwnedControlBeforeEngineDisposal before a controllable pop.
Forced loss is handled by native DetachedBootstrapDrained/source-lost disposition only
after actual storage release; dead consumer ACK is never forged.
