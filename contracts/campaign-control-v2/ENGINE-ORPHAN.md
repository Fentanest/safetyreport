# optlink-4.8 — engine loss while holding the original bootstrap (ENGINE-ORPHAN)

Implements Astra RV-ENGINE-ORPHAN adopted option (다) and RV-LANE-44 L1. Normative for
Android now and for iOS (Darwin rules below, not Android names). Business24/channel12,
numbered60, key/coverage assets and every older definition are unchanged. "Control wire
0" is a **result, not a goal**: the app_file_storage lease API DOES change (section 3.2),
and section 4.1 adds one lifecycle method because a waiting engine cannot otherwise be
woken without polling. No bool proof replaces an actual registration or release.

## 1. Fact being fixed

Production detach (`CampaignControlChannel.detach` → session serial `sealDetached`) closes
admission only. The ledger `control.bootstrap` row of engine A remains; ordinary
`beginBootstrap` of engine B in the same OS process/processEpoch/ledgerEpoch returns Busy
forever. Only process init removes it. Reproduced (host, real channel detach, clock+1h):
B Busy/Busy, row owner A. Same structure exists in v2.7.5. Time never releases it.

## 2. Vocabulary (normative meanings)

- **Detach** = the original engine's control admission is permanently sealed (channel
  handler removed, session serial `sealDetached`). It is NOT actual end, NOT ProcessGone,
  NOT proof that any Dart Future/isolate/SQLite handle ended. Plugin remove/add, engine
  destroy and cached-engine reuse all reach it; they are not distinguished by detach.
- **BootstrapIoOwner** (native, process memory, one per granted bootstrap capability or
  issued recovery `sourceCheckId`, section 7): `{kind, engineId, key, state, storageOwner?,
  registrations}`. Created only after the ledger commit that granted it (a rolled-back grant
  leaves no entry), in the same session-serial step, before the reply is posted. Process
  memory is sufficient: process death already removes the row (ProcessGone).
- States:
  - `ReservedNoIo` — no storage start was admitted for this capability.
  - `ActiveIo` — at least one bootstrap storage lease was admitted and is not yet released.
  - `IoDrained` — the gate is sealed and every admitted lease was released by an
    admissible release (section 3.3); no admission is in flight.
  - Terminal (entry removed): confirm committed (`bootstrapDbVerified`), original
    `bootstrapActualEnd` committed, or native **DetachedBootstrapDrained** disposition.
- **DetachedBootstrapDrained** = native internal transition: session detached AND gate
  sealed AND state ReservedNoIo or IoDrained → CAS-remove `control.bootstrap` only if its
  `id==capability && engineId==A`. It is native's own transition, not a forged
  `bootstrapActualEnd`; no receipt/ACK is fabricated for the dead consumer.
- **Unknown** = gate sealed, a lease still held with no admissible release. Kept forever
  in this process (fail-closed). Expiry/timeout/retry count is never converted to drained.

## 3. Original storage coverage (the actual I/O registration)

### 3.1 Why storage, not control wire

Bootstrap I/O is community.db open/migration/creator/UUID work executed by the engine's
owner SQLite helper (Android: sqflite_common_ffi helper per engine root; Darwin: its
existing coordinator helper). The storage owner already issues native leases tagged with
the helper's (host, reservation/handle) BEFORE the open is sent, a process-wide exit
observer keeps helper close evidence, and `dbReclaimClaim`/`dbReclaimFinish` releases a
detached owner's leases only on that helper's receipt. Binding the bootstrap to that real
lease gives native a start-before-I/O registration and an actual close confirmation. A
control RPC carrying `ioStarted`/`ioEnded` would be a caller bool and is forbidden.

### 3.2 Exact storage payload (app_file_storage channel, OWNER)

`dbConnect` and `dbBorrow` accept ONE optional argument `controlBootstrap: <capability
UUID string>`. Absent → unchanged behavior. Present:
- `path` must resolve to the community family (`community.db`, its `-wal/-shm/-journal`
  and creator stage names of that family). The managed-family whitelist gains this family
  for leases/reclaim only; personal exchange/restore semantics do not apply to it.
- `role` must be `pending` (open reservation `pending:<host>:<rid>`) or `activity` with
  `scopeReservation` (borrowed work on an already-open shared connection,
  `scope:<host>:<rid>`). A plain untagged/unprovable lease with `controlBootstrap` is
  rejected (`database_bootstrap_unprovable`), never accepted as unknown.
- Admission (`BootstrapIoGate.admit(capability, storageOwner, leaseId, engineBinding)`) runs
  inside the storage lease critical section BEFORE the lease is recorded and before the
  helper open is sent. **First admission must prove that the storage channel owner and
  BootstrapIoOwner belong to the same actual native engine attachment** — `engineBinding`
  is the storage plugin's own engine BinaryMessenger object (in-process identity, never a
  string); native resolves the control session bound to that same object and requires its
  engineId to equal the owner's, before pinning storageOwner. engineId strings are never
  compared across plugins and no caller-supplied owner is trusted. A copied valid capability
  presented first by another engine is `database_bootstrap_foreign` and cannot claim or
  poison A's gate. Reject `database_bootstrap_sealed` if the gate is sealed. Later admits
  must match the pinned storageOwner. On success state→ActiveIo and the lease records
  `bootstrap=<capability>`. Reply shape unchanged (token string).
- `controlBootstrap` is NOT bearer authority: it opens no new file, family or permission; it
  is an extra fence on the original lease the caller was already allowed to take.
- Atomicity: if anything fails after a successful admit and before the lease is recorded
  (quarantine check, connection close), storage calls `abortAdmit(capability, leaseId)`,
  which removes exactly that never-started registration (not a release; may drain a sealed
  owner because no I/O started). Reply loss after recording keeps the lease; it ends only
  by 3.3 (helper reservation evidence), never by being "unknown to Dart".
- Omission is not a bypass on the bootstrap path: the original bootstrap gateway runs its
  open/migration/UUID I/O inside its ControlStorageScope, and that scope attaches
  `controlBootstrap` to every lease created in its zone (not a per-call option). Ordinary
  non-bootstrap callers keep the absent behavior. Native cannot inspect the Dart heap to
  detect a defective original gateway that opens outside its scope (PROOF-BOUNDARY limit).
- Replay: the same call is a new lease (leases are not idempotent today); Dart keeps one
  reservation per bootstrap open/scope and releases it with the existing `dbRelease`.
- No other storage method changes. `dbRelease`, `dbReclaimFinish` and detach notify the
  gate after they actually remove a bound lease (section 3.3), outside the storage lock.

Lock order is fixed: storage lock → gate (leaf); session serial/monitor → ledger →
gate (leaf). The gate never calls storage or session while holding its lock. The seal
step and `admit` are serialized on the gate lock, so a start either commits before seal
(and is ActiveIo) or is rejected; there is no window in which an unregistered start runs.

### 3.3 Admissible release of a bound lease

1. Live original consumer `dbRelease` after the raw open/SQL/migration/UUID futures of the
   bootstrap actually completed (raw future join through ControlStorageScope; a timeout
   wrapper does not count). For a shared singleton connection only the bootstrap's
   borrowed `scope:` lease ends; the connection is not force-closed.
2. `dbReclaimFinish` that releases it from helper evidence (existing rule: handle in
   `closedIds`, reservation cancelled/failed/closed per receipt or exit evidence).
3. Nothing else: engine detach, `detachAfterQueue`, plugin detach, helper `ping` failure,
   kill request, timeout or B's beginBootstrap is never a release.

Helper exit evidence for a host named by a bound lease must not be forgotten
(`referencedHosts` already counts every lease; the bound lease is an ordinary lease).
The engine-start reclaim and B's preparation entry run the community family reclaim too.

## 4. Native rundown and B's continuation

- **Seal and last release both atomically reevaluate zero registrations** (under the gate
  lock). At detach (same session serial, after `sealDetached`): seal; if no registration is
  held (ReservedNoIo, or every lease was already released BEFORE detach) the drain is
  scheduled immediately. If ActiveIo → keep row and capability.
- Gate wake: the admissible release that brings a sealed owner to zero registrations
  schedules the drain check on the ORIGINAL session serial when it accepts work; if that
  queue rejects (shut down), the same task is handed to a process control serial without
  loss. The check runs inside the ledger transaction and re-reads the row (exact CAS).
- B's `beginBootstrap` (ordinary, unchanged wire): before answering Busy, native runs the
  same drain check for a row whose owner session is detached. Ready → Granted to B in the
  same transaction with a new capability; A's capability is gone.
- B never presents A's capability and never calls A's public end/verify.

### 4.1 B's waiting: one fixed method (`awaitBootstrapAvailability`)

Astra B2 option chosen: an original-operation availability waiter (not "retry only if my
reclaim released > 0", which misses another claimant's or A's own late release). Fixed:

1. B's beginBootstrap returns Busy (unchanged wire).
2. B's original bootstrap gateway runs the community family reclaim once (existing
   native-issued claim; a concurrent claimant's result is joined, never re-run).
3. B calls the new lifecycle method `awaitBootstrapAvailability({protocol:2})` on its own
   v2 channel. Native, on B's session serial and under the ledger, checks the CURRENT
   bootstrap row: absent or drainable now → immediate reply. Otherwise it registers ONE
   waiter for B's session on that row (registration and check in the same critical
   section, so no transition is lost) and replies later, exactly once, when that row is
   removed by any path (verify, actualEnd, DetachedBootstrapDrained, B-side CAS).
4. Reply `{disposition:"BootstrapAvailable",grant:false}` is a wake only: B then retries
   the ORIGINAL preparation operation once (a new beginBootstrap may be Busy again if
   another engine won; then B waits again). It grants nothing, carries no capability,
   and no timer, poll or count ends the wait. B's own detach completes its waiter with
   `CompletionUnavailable`; a second concurrent waiter of the same session is `Busy`.
5. If A's I/O ends while no B exists, the drain runs on the original/process serial and the
   next B's beginBootstrap observes it immediately.

Why a method and not a native→Dart callback: the 4.5/4.6 completionProgress callback is the
original completion's wake and must not be reused for preparation (Astra correction-48 A);
a deferred reply needs no new native→Dart producer. This is the one control channel
addition (12→13 lifecycle methods; business24 unchanged).
- A's late calls are impossible through its removed handler; a still-live A Dart (plugin
  remove) has its storage `admit` rejected as sealed, and its pending open reservation is
  cancelled by the helper on reclaim. A's own completed raw futures still release its
  lease (3.3.1), which drains the scope without B.
- Confirm committed before detach: row already removed, Ready kept. Stale gate entries are
  removed at confirm/actualEnd commit, so an old cleanup never touches B's capability.
- Ready/bound data, resetState, resetTargetUuid, auth/frozen data, processEpoch and
  ledgerEpoch are never written by this transition. No hot reset/new epoch.

## 5. Bootstrap-only root and source-lost disposition (includes L1)

**Eligibility requires positive original enrollment/coverage that every I/O obligation of
this scope belonged to the sealed bootstrap owner and has drained (or native-authoritative
never-started suppression). Absence of current resource rows is necessary, not
sufficient. Unknown or non-bootstrap preparation excludes source_lost root closure even
when the ticket itself is unassigned/cancelled.** There is no public `bootstrapOnly` input.

Native positive coverage of a detached root is ALL of:
- every request ever staged/executed on the root was `beginBootstrap`,
  `bootstrapDbVerified` or `bootstrapActualEnd` (native root latch `nonBootstrapUse`, set
  in the stage transaction of any other method and never cleared);
- every ticket ever issued on the root is bound to the bootstrap purpose (section 5.1) or
  was staged with a bootstrap-family method;
- every BootstrapIoOwner of the session is drained (or never admitted), no participant/
  permit/barrier row, no native pending/effect, and each remaining head/receipt is a
  bootstrap-family request whose effect native proves terminal from that exact request/
  receipt (Granted capability already removed, Ready committed, Ended). A staged but
  unexecuted bootstrap head is NOT terminal and keeps the root.

For such a root native, in ONE `v2Transaction` on the original serial
(or the process control serial after it ended), records `sourceLostDisposition` and:
- retires a proven-unassigned `current` ordinal (re-checks the UNASSIGNED-CANCEL predicate;
  assigned/head/receipt winners are NOT bootstrap-only and stay);
- clears pendingCancel pins and acked caches as **source_lost**, never as `Acked`;
- removes those terminal receipts/heads with cursor kept (original result preserved in
  `control`; completed `bootstrapDbVerified` is not reverted, no replay, no new grant);
- runs internal closeActualRoot (admission already closed) and frees the session entry.
The disposition is a separate native transition (`sourceLostDisposition`). It never sets
`originalEndConfirmed`/`originalCloseConfirmed`, never writes participant/permit state
and never opens the original-confirmation GC path; a root that still has a participant,
permit or barrier row is by definition not bootstrap-only.
Any other live reference (SQL/HTTP/permit/barrier/assigned head/unknown commit) keeps the
root and the obligation; this disposition is not widened to it. Bootstrap-only orphan
roots left by repeated engines must reach root/head/receipt/permit/bootstrap rows 0.

### 5.1 Purpose binding of an unassigned ticket (OPEN — orchestrator/Astra decision)

Native learns a ticket's method only at stage. An issued-but-unstaged ticket therefore has
no native-known purpose, and under the eligibility rule above it is UNKNOWN: its root is
retained (its pin too), which does not block B (B uses its own root) but leaves one
retained root per such orphan. Closing the five L1 cut points for bootstrap tickets needs
a native purpose binding at issue. Proposed: an optional signed ticket-core field
`purpose:"bootstrap"` on `issueIntentTicket` (old args unchanged when absent), recorded in
the producer row, accepted only while the session holds no non-bootstrap use, and a
bootstrap-purpose ticket may only stage bootstrap-family methods. This changes the
issue/ticket definition and therefore needs explicit approval; until then L1 closes ONLY
for tickets native saw staged with a bootstrap-family method, and other unassigned
tickets keep their root (never auto-released).

L1 cut points (cancel commit before/after, cancel reply lost, local disposition before
ack, ack commit reply lost): after production detach, disposition happens only under the
positive coverage above, in the same PID/epochs once the bootstrap scope drained. Live
sessions keep the original-consumer ACK rule.

## 6. Controlled completion first (OWNED-COMPLETION addition)

The forced path above is the fallback, not the normal path:
- Legacy plugin dispatcher: while owned control/bootstrap cleanup is Pending it does not
  return to the plugin (no false/exception that lets the plugin destroy the engine). It
  joins the original body, resolves end/consume/ACK and owned completion, then returns the
  task result. "Retry the work" and "engine may be destroyed" are separate results.
- WorkManager `onTaskStopped`: registered with `executeTask`; it seals the original scope
  and awaits the same collector. Registration is not a claim that every OS stop is caught.
- AppExit: before a controllable pop, await `closeOwnedControlBeforeEngineDisposal`; show
  a short plain "정리 중" state while it runs. The personal DB 3s close wait is not
  control completion. Activity config-change detach without engine destroy keeps the
  original session (no seal, no disposition).
- NativeWorker keeps its engine-retaining behavior.

## 7. D221 junction (recovery candidate source lost)

Registration timing (Astra B4): source inspection and creator/publish I/O run BEFORE any
bootstrap capability exists. When `recoverControl.observe` issues a `sourceCheckId` bound
to the session/recovery consumer, native creates a BootstrapIoOwner of kind
`recovery_source` keyed by that `sourceCheckId`, before the first source I/O. Storage
lease calls of that original source carry the separate optional argument
`controlRecoverySource: <sourceCheckId>` (same admission, engine proof, atomicity and
release rules as 3.2/3.3; `controlBootstrap` is never filled with a recovery id and the
two arguments are mutually exclusive). Its drain does NOT touch `control.bootstrap`.

If a recovery source engine is detached between candidate creation and approval, the SAME
recoveryId/intake/candidate continues: after that source's storage scope drained by 3.3,
native lets the next session's `recoverControl.observe` receive a new native-issued
check/challenge bound to the new session/consumer for the same candidate and phase. No new
candidate epoch, hot reset or ledger publication shortcut; normal admission stays closed.
Without drained evidence the candidate waits (preserved), never cold-start-only. This is
limited to recovery sources; it is not a general normal-source transfer.

## 8. iOS (Darwin) rules

Use the existing Darwin coordinator/helper lease and its actual close/exit evidence; bind
the bootstrap capability to that lease at admission before the first open, seal on engine
detach/`detachFromEngine`, and apply sections 4–5 with the Darwin serial. Do not port the
Android BinaryMessenger/WM names. This is lifetime cleanup, not a D227 deferred case.

## 9. Required evidence (none is satisfied by asset validation)

Host (real channel `detach` op, same PID/epochs): ReservedNoIo detach → B Granted;
ActiveIo latch (open/SQL/migration/creator publish) → B Busy even after clock+1h →
admissible release → B Granted. Cuts: begin reply lost, before/just after admit, helper
open reply lost, migration tx, creator link/publish, IO end before confirm, confirm commit
before reply, cleanup ACK lost; UUID/original op unchanged, late A start/confirm 0, B's
capability untouched; wrong capability/owner/host/close bool → no release. Bootstrap-only
1000 engines → rows 0; another live root kept. Separate tests: plugin remove/add, same
messenger re-registration, cached engine, worker vs UI engine, new process ProcessGone,
helper surviving with an open transaction. Normal-path: legacy pending no return,
onTaskStopped ok/failing, AppExit pop after completion. Mutations, each must fail:
detach deletes cap immediately; skip storage registration; drained before actual close;
remove original cap CAS; restore pending false return; remove legacy stop handler;
ignore root refs; epoch rewrite. A scalar `engineGone`/`io=0` host injection is not
evidence. Astra correction-48 additions: (B1) another engine presenting A's valid
capability first is refused and A's gate is unchanged; failure after admit before lease
record rolls back exactly; reply loss after record is reclaimed only by helper evidence.
(B2) release-before-seal drains at seal; B reclaim 0 then A release/CAS wakes B once;
another claimant completes; transition just before/after B's waiter registration; release
with no B then a new B enters Granted. (B3) native rows 0 but a live non-bootstrap
preparation latch (nonBootstrapUse or unbound ticket) keeps the root; L1 five cuts reach
0 only with bootstrap coverage + actual drain. (B4) engine loss during D221 source I/O
before sourceVerified/first bootstrap → same candidate continues only after actual
drain + A/F revalidation. Keep wrong-owner/CAS/real helper/1000 roots/late-call tests.
Real-device WM stop/JNI destroy/Activity recreation/FFI helper survival:
NOT_RUN until the orchestrator runs them.
