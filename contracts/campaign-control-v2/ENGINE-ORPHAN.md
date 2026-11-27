# optlink-4.9 — engine loss while holding the original bootstrap (ENGINE-ORPHAN)

Implements Astra RV-ENGINE-ORPHAN adopted option (다), RV-LANE-44 L1 and RV-CORRECTION-48
(B1–B4, W1–W3, R1) with decision D240. Normative for Android now and for iOS (Darwin rules
below, not Android names). Changes, stated plainly ("control wire 0" was never a goal):
- **Channel 12→13:** one wake-only lifecycle method `awaitBootstrapAvailability` (4.1).
- **Ticket core:** optional signed `purpose:"bootstrap"` (5.1, D240) added to every ticket-
  shaped definition (issue args, stage/resolve/cancel ticket, requestHandle, transportReply
  ticket/handle). Absent → byte-identical old canonical core, old codec/HMAC vectors and
  old wire examples unchanged (validator proves both).
- **Storage API:** `controlBootstrap`/`controlRecoverySource` on app_file_storage `dbConnect`.
- Unchanged by this document (4.8): business24, numbered60 [E9: +case61, see CREATION-SCOPE F7], frozen key vectors, intake
  catalog/hash, every other definition. (The merged optlink-4.9 CREATION-SCOPE changes the
  catalog hash; see CREATION-SCOPE.md.) No bool proof replaces an actual registration or release.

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

`dbConnect` accepts ONE optional argument `controlBootstrap: <capability UUID string>`
(or, for D221 sources, `controlRecoverySource: <sourceCheckId>`; the two are mutually
exclusive). Absent → unchanged behavior. Present:
- `role` must be `activity` with the helper's `scopeReservation` and `hostId` (tag
  `scope:<host>:<rid>`): ONE lock-free record lease that fences the whole original
  bootstrap I/O body (open, migration, creator, UUID) run inside
  `DatabaseStorage.readActivity(..., controlBootstrap)`. It takes no coordinator range and
  opens no file. Opens inside that body keep their ordinary (unfenced) behavior, so the
  cached shared connection's later lifetime is not the bootstrap's. Anything else
  (no helper reservation, `pending`/plain role, untagged) is `database_bootstrap_unprovable`.
- `path` must resolve to the community family (`community.db` and its `-wal/-shm/-journal`
  names); `controlRecoverySource` additionally allows the personal family (R1 table).
  These families are recognized with the argument only for record leases and their
  reclaim (`dbResolve`, `dbReclaimClaim/Finish/Result`, `dbDetachedOwners`); personal
  exchange/drain/restore semantics never apply to the community family.
- `dbBorrow` with either argument is `database_bootstrap_unprovable` (an exchange-borrowed
  record cannot fence a bootstrap).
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
- Omission is not a bypass on the bootstrap path: the original bootstrap gateway has ONE
  I/O entry, which obtains the helper reservation and runs the whole body inside the
  fenced `readActivity`; without a reservation/record it fails closed before any I/O
  (no unfenced fallback). Ordinary non-bootstrap callers keep the absent behavior. Native cannot inspect the Dart heap to
  detect a defective original gateway that opens outside its scope (PROOF-BOUNDARY limit).
- Replay: the same call is a new record (leases are not idempotent); the gateway takes one
  record per bootstrap body and releases it with the existing `dbRelease` after the body's
  raw futures joined.
- No other storage method changes. `dbRelease`, `dbReclaimFinish` and detach notify the
  gate after they actually remove a bound lease (section 3.3), outside the storage lock.

Lock order is fixed: storage lock → gate (leaf); session serial/monitor → ledger →
gate (leaf). The gate never calls storage or session while holding its lock. The seal
step and `admit` are serialized on the gate lock, so a start either commits before seal
(and is ActiveIo) or is rejected; there is no window in which an unregistered start runs.

The CREATION-SCOPE (optlink-4.9) source/activation lease is this same bound record lease
of the same candidate; its freeze is a gate-leaf state checked at storage admission.

### 3.3 Admissible release of a bound lease

**A bootstrap record may be released by orphan reclaim only on evidence covering ALL actual
work enrolled in that body. A cancelled/reused open reservation proves only that open's
disposition and is insufficient for body drain. The helper must bind the scope to its
admitted SQL/children/finalizers and acknowledge their quiescence, or actual helper
exit/close must establish that scope's full termination. Live dbRelease still requires the
original raw body join. A cached/reused connection remains borrowed; unrelated work is not
force-closed.**

1. Live original consumer `dbRelease` after the raw body joined (every open/SQL/migration/
   UUID future of that body completed; a timeout wrapper does not count). Recorded as
   evidence `raw_join`.
2. `dbReclaimFinish` releasing it ONLY when the helper reported that scope `quiescent`
   through the authenticated settle of 3.4, or the helper's actual exit/close evidence lists
   that scope as terminated. Recorded as evidence `orphan_scope_quiescent` /
   `helper_exit_scope_terminated` — kept distinct from `raw_join`. Open-reservation states
   (`reserved`/`cancelled`/`reused`/`opened`/`failed`) are never body evidence.
3. Nothing else: engine detach, `detachAfterQueue`, plugin detach, helper `ping` failure,
   kill request, timeout, a caller-supplied rid or B's beginBootstrap is never a release.
4. Creator/file work: helper quiescence never states that an app_file_storage publish/file
   queue ended. A body that touched creator/publication also needs that queue actually
   drained (owner left its `detachAfterQueue` barrier) AND the journal op in a durable state;
   SQL rollback cancels only uncommitted schema/UUID work. Durable creation receipt, link/
   `target_durable`/published, CREATION-SCOPE record phases and committed SQL
   receipt.phase=activated are never undone; the same original op confirms/resumes them.
   A normal publication is never deleted as "failed".

Helper exit evidence for a host named by a bound lease must not be forgotten
(`referencedHosts` already counts every lease; the bound lease is an ordinary lease).
The engine-start reclaim and B's preparation entry run the community family reclaim too.

### 3.4 Helper body activity scope (sqflite_common_ffi helper patch)

- **Scope = the record's rid.** The helper keeps `_SrScope{rid, engine binding, state
  open|sealed|quiescent|busy|unknown, inFlight, transactions, cursors, children}`.
- **Binding to actual resources, not to a zone.** Every helper request issued by the body
  carries `srScope: rid`; the helper binds to that scope every DB handle opened, transaction
  begun, cursor opened and raw child worker registered under it (parent scope recorded on
  the resource). A later request that continues such a resource (SQL in its transaction,
  cursor step/close, COMMIT/ROLLBACK, child start) must present the same scope; otherwise it
  is refused. Omitting `srScope` or presenting a new rid cannot continue an enrolled
  resource. A Future callback in another zone or another isolate is never assumed to carry
  the scope; outside isolates receive only the authenticated original child binding.
- **Transaction ownership.** The scope owns a transaction as {DB handle id, handle
  incarnation, actual helper transaction id/state, scope}. The helper's existing
  transaction management state is used (not a `BEGIN` text search), including batch,
  SQLite automatic rollback after a failure, and savepoints. Other scopes and untagged calls
  cannot join that transaction.
- **Seal / ROLLBACK permission.** Rollback does not require proving engine death. Once the
  original scope is permanently revoked/sealed and the helper refuses every later SQL,
  COMMIT and new child of that scope — even if only the plugin detached and the Dart body is
  alive — the helper may roll back an uncommitted transaction the scope EXCLUSIVELY owns.
  Switching to a new scope to keep writing is also refused. A caller-supplied rid or a
  detach notice alone never rolls back another live scope: settle requires the native-issued
  reclaim claim plus the original host/rid/engine binding of the record.
- **`srSettleScope` order.** (a) Under the global handler lock only: atomically seal the
  scope and return; no waiting for inFlight 0 or a DB lock while holding it. (b) Queued
  requests of the scope are refused at their execution-time admission. (c) Outside the
  global lock, wait for already-running requests whose completion lowers inFlight. (d) For
  each owned transaction, under that DB's handler lock, recheck that it is STILL that
  original transaction; if it already committed or is another transaction, preserve the
  result (no mistaken rollback); otherwise ROLLBACK and confirm actual autocommit before
  removing ownership. (e) Cancel registered-not-started children; join started children to
  their actual close/exit; close cursors. (f) `quiescent` only when inFlight 0, no owned
  transaction, cursor or child remains. A failed rollback/close or an unknown child is
  `busy`/`unknown`, never `quiescent`. Rollback is cancellation of uncommitted work, not
  business success.
- **Exit evidence.** The helper's self-close (P10) adds `scopes:{rid: terminated|busy}`; a
  scope is terminated only if all its handles closed and no child remains.
- **Personal family.** `controlRecoverySource` on the personal family is bound to the
  existing coordinator activity connection (its range blocks drain/exchange), never a
  lock-free record.
- Not implemented → that coverage is INCOMPLETE and release-blocking.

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
3. B calls the new lifecycle method `awaitBootstrapAvailability({protocol:2, waiterId,
   generation})` on its own v2 channel. **One waiterId identifies one wait generation
   bound to one observed bootstrap row, not the whole preparation operation. Delivery
   retries reuse that ID. Only after that outcome is consumed and a new beginBootstrap
   observes Busy on a new row does the same preparation operation create the next
   waiterId.** `generation` is the gateway's monotone counter of those wait generations
   (1, 2, ...) for this session. Native, on B's session serial and under the ledger, checks
   the CURRENT bootstrap row: absent or drainable now → the waiter's outcome is recorded
   as available at once. Otherwise it registers ONE waiter `{session, waiterId, row id}`
   (check and registration in the same critical section, so no transition is lost); the
   waiter becomes available when that exact row is removed by a committed transition
   (verify, actualEnd, DetachedBootstrapDrained, B-side CAS). A later row of another
   engine C is a different row; B's retry then registers a new waiter for it.
4. Reply `{disposition:"BootstrapAvailable",grant:false,waiterId}` is a wake only: B then
   retries the ORIGINAL preparation operation once (a new beginBootstrap may be Busy again
   if another engine won). It grants nothing, carries no capability, is not a reservation,
   and no timer, poll or count ends the wait.
5. **W1 non-blocking registration.** Register/check on the serial, then return that serial
   task immediately; the deferred MethodChannel result is not a counted owner task, held
   ledger/session lock, native effect, or finish-blocking callback reference. Deliver after
   successful commit and outside locks. Removal/rollback never emits a false availability
   (the outcome is recorded from the committed removal only, via afterCommit).
6. **W2 B's end.** B's stopAdmission/controlled source cancellation, detach, and channel
   disposal atomically unregister the exact waiter; best-effort complete its original
   response with CompletionUnavailable outside locks. An already unavailable/detached
   session cannot register. Row removal and cancellation race through one winner; no
   waiter survives only because Dart cannot receive its final reply. A's actual cleanup
   continues independently of B's waiter cancellation.
7. **W3 delivery loss (method fixed: re-observation of the original result).** Exactly
   once refers to one logical waiter transition, not exactly-once IPC delivery. Native
   keeps ONE slot per session `{generation, waiterId, row, outcome}` bound to that wait
   generation; its reply/cache always names that generation.
   - Same generation and waiterId: join the pending waiter (the newer deferred response
     replaces the older delivery attempt, which is completed CompletionUnavailable outside
     locks) or retrieve the retained outcome immediately. Never permanent Busy, never a
     second waiter.
   - **Retired fence (W3-b):** a generation lower than the slot's, or the slot's generation
     with a different waiterId, is `Retired` and registers nothing; a late old request can
     never become a fresh waiter or overwrite the newer result. A higher generation is
     accepted only after the slot's outcome exists (consumed by the gateway); while the
     slot is pending it is `Busy` (error code `Busy`, added to the error enum for this
     lifecycle only; it means "another wait generation of this session is still pending").
     (B1) On Busy the gateway never timer-retries a higher generation; it re-observes its
     own pending slot (same generation/waiterId). Busy is retryable:false; a gateway that no
     longer holds the pending generation reports INCOMPLETE. The fence is the single monotone number per session
     (bounded), not a history of IDs.
   - **Dart attempts (W3-b):** the gateway keeps the logical waiter (generation/waiterId)
     apart from delivery attempts; a replaced attempt's late success or error (including
     CompletionUnavailable) is ignored and never cancels the original operation. Only the
     current attempt's outcome, or the session's own end (W2), completes the logical wait.
   - **Transport retry trigger (W3-c):** if the current attempt's reply is lost or its
     Future hangs, the gateway expires only that delivery attempt after a bounded backoff
     and re-observes the SAME waiterId/generation. Obligations: a finite backoff cap, no
     discarding the wait after a number of attempts, the same ID/generation. (Doubling from
     30 s capped at 10 min is the implementation's operating default, not an invariant.)
     This joins the same pending waiter; it is not bootstrap-state polling, creates no new
     waiter, re-runs no work and grants nothing by time. Without such a trigger a lost last
     reply would leave B with no basis to wake.
8. If A's I/O ends while no B exists, the drain runs on the original/process serial and the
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
- `retiredUnknownLatch` is false and the current ticket (if any) is classified: every
  ticket ever issued on the root carried `purpose:"bootstrap"` (5.1) or was staged with a
  bootstrap-family method;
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

### 5.1 Ticket purpose (decided: D240 option 가)

`purpose:"bootstrap"` is **not a bool stating that anything ended; it is a narrowing of
authority by which native restricts the methods the ticket may stage.**
1. Native records it at issue, after authenticating the original session/consumer/
   capability, into the original current and into the ct2 signed core exactly as given.
   Such a ticket can stage only `beginBootstrap`, `bootstrapDbVerified`,
   `bootstrapActualEnd`; any other stage is rejected natively (InvalidTransition, no
   sequence/head). An unknown purpose value is rejected (Invalid). A changed or removed
   purpose fails the signature and exact replay, so an altered purpose cannot pass the
   original cancel/ACK/resolve/cache. Only the original bootstrap private gateway requests
   it; actual I/O still goes through 3.2 registration, sealing and actual drain. Being
   signed is never recognition that any I/O ended.
2. **Absent = UNKNOWN** (no bootstrap default). Old tickets keep their existing canonical
   signed bytes: `purpose` is in the core only when present. No fallback that retries
   without the field for a downlevel consumer. Closing issue re-observation compares the
   whole original args including purpose.
3. The root's `nonBootstrapUse` and unclassified-issue history is a bounded monotone
   summary that cache GC never erases. Two different facts are kept apart:
   - the CURRENT ticket's classification is read from the producer row (purpose present,
     or staged with a bootstrap method) — it is a property of that live ticket, not a
     latch;
   - `retiredUnknownLatch` (request_stream row) is set when an unlabelled ticket is
     retired/cancelled/lost WITHOUT having been staged with a bootstrap method; it never
     goes true→false. `nonBootstrapUse` is set by any non-bootstrap stage and never clears.
   An unlabelled ticket later staged with a bootstrap method becomes classifiable for that
   ticket only; an already-lost old UNKNOWN is never erased by one bootstrap stage; a
   bootstrap label after nonBootstrapUse never erases past use; and the conservative old
   UNKNOWN latch is not counted as a residue of a new purpose ticket.
4. Zero retention is guaranteed when every related ticket issued by the new-contract normal
   bootstrap gateway carries the purpose, every actual raw scope was registered and has
   drained, the original requests' effects are terminal, and no other resource or unknown
   reference exists. Then issued-before-stage and the five cancel cuts all reach
   source_lost retirement/disposition with root 0. A label with unknown source coverage
   releases nothing. Earlier unclassified live tickets are never deleted to reach 0.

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

**R1 owner lifetime.** Every issued recovery-source phase obtains its owner before that
phase's first I/O. Rotation never drops the preceding owner's live registrations; each old
phase is sealed and retained through actual drain, then retired. Handoff waits for all
owners of the original source, not merely its latest checkId. Replay of an existing check
does not allocate another owner. Source success, rejection and cancellation each have
explicit seal/drain/retirement paths: success and rejection seal that phase's owner when
native commits the step result (no new I/O for that checkId) and retire it after drain;
cancellation (session stop/detach) seals every owner of the session.

**R1 coverage of D221 source I/O outside the community record.** Handoff requires every row
below to be in its stated scope and drained; a row whose binding is not yet implemented
and verified keeps §7 handoff WAITING. **WAITING is a safe wait, not completion: an
unimplemented row is INCOMPLETE and a release-blocking condition; a normal source left in
permanent WAITING is never reported as D236 repaired or same-process recovery done.**

| Source I/O (intake locators) | Actual owner scope | Drained when |
|---|---|---|
| community.db SQL/meta/v3_* reads, creator receipt rows | community record lease with `controlRecoverySource` (3.2) | 3.3 release of that record |
| personal DB `sync_meta` reads | personal family activity record with `controlRecoverySource` (same record rule on the personal family; blocks exchange adopt while held) | 3.3 release |
| personal exchange artifacts (`.exchange.json*`, `.exchange-*`) and Documents capture-retry files | **read-only result fenced/discarded** (Dart file reads in the source isolate) | NOT a physical close: accepted only after actual-source verification that the original function has no side write (save, cache repair, migration, delete, shared-authority change) and its continuation cannot start a write through another open plugin channel; otherwise it moves to a registered owner row |
| secure storage (`community_*`, consent/access), SharedPreferences | **read-only result fenced/discarded** (plugin reads on the source engine) | same condition as above |
| native control family/quarantine/journal, key/counter (`AndroidKeyStore`, `sequence-*`), work logs | native reads executed inside recoverControl calls on the source session serial | serial drained up to `sealDetached` (seal runs after them) |
| creator/publication writes (PublishNoReplace journal) | app_file_storage file queue + publish journal (OWNER) | storage owner left its `detachAfterQueue` barrier AND journal op terminal/resumable by the original op id |
| OWNER no-backup creation record transitions (CREATION-SCOPE PREPARED…ACTIVATED) | app_file_storage file queue under original target lock, bound to the same controlBootstrap/controlRecoverySource lease | transition fsync+read-back complete and queue drained; a durable phase is never rolled back by seal/orphan rollback |
| native installation ID strict read (CREATION-SCOPE §2) | **read-only result fenced/discarded** | same conditions as the read-only rows: no side write, no continuation starting a write through another channel |
| T3 transferred-in quarantine move + manifest (CREATION-SCOPE F6/D245) | app_file_storage file queue under the record owner's lease | manifest durable and move complete (or resumed by the same manifest); queue drained; never rolled back by seal/orphan rollback |

The two "read-only result fenced/discarded" rows never record that a file handle or lease
closed because the source was lost; any source step with a side effect moves to a
registered owner row above.

If a recovery source engine is detached between candidate creation and approval, the SAME
recoveryId/intake/candidate continues: after that source's storage scope drained by 3.3,
native lets the next session's `recoverControl.observe` receive a new native-issued
check/challenge bound to the new session/consumer for the same candidate and phase. The new
checkId never replaces the pinned publication-authorizing sourceCheckId in programRef or in
the CREATION-SCOPE activation binding (CORRECTION-45 Q-a); retiring the old phase's
BootstrapIoOwner does not erase that plan reference. No new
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
evidence. Helper scope (Astra direction Q1): cached/reused DB with a transaction/SQL
latch → plugin-only detach (Dart alive) → seal → late COMMIT refused → original tx rolled
back and autocommit confirmed → quiescent; another scope's transaction unchanged; a raw
worker or cursor latch keeps quiescent 0; a file publish latch or a failed rollback keeps
drain 0. Astra correction-48 additions: (B1) another engine presenting A's valid
capability first is refused and A's gate is unchanged; failure after admit before lease
record rolls back exactly; reply loss after record is reclaimed only by helper evidence.
(B2) release-before-seal drains at seal; B reclaim 0 then A release/CAS wakes B once;
another claimant completes; transition just before/after B's waiter registration; release
with no B then a new B enters Granted. (B3) native rows 0 but a live non-bootstrap
preparation latch (nonBootstrapUse or unbound ticket) keeps the root; L1 five cuts reach
0 only with bootstrap coverage + actual drain. (B4) engine loss during D221 source I/O
before sourceVerified/first bootstrap → same candidate continues only after actual
drain + A/F revalidation. Keep wrong-owner/CAS/real helper/1000 roots/late-call tests.
Astra re-check (54d9071d) minimum tests: waiter registration before/after A's CAS; B
stop/detach/channel disposal racing A's removal; reply loss → same waiter re-observed, no
double wake, no second waiter; sourceCheck rotation while the old phase's I/O latch is
held; purpose matrix (bootstrap ticket → non-bootstrap stage rejected; absent/unknown/
altered/removed purpose and other consumer; issue reply loss then closing re-observation;
detach right after issue before stage; five cancel/ACK cuts; root history kept after cache
GC; bootstrap-only 1000 roots → 0). Legacy dispatcher: dispatch result true, false and
exception (Exception and Error) each return/rethrow only after the owned disposal
`done` completed; `blocked` keeps the task without returning (native rundown is the
recovery path). Astra re-check 3 additions: (1) A outcome consumed → C Busy → new wait
generation; (2) old request/response arriving after the new waiter's cache; (3) same-
waiter re-observation turns the old attempt CompletionUnavailable while the original
operation stays alive; (4) last delayed reply lost / hanging Future → the same result is
confirmed automatically; (5) cached/reused connection with an SQL latch: scope reservation
cancelled/reused alone reclaims 0, actual body quiescence then reclaims 1; (6) a source
read-only continuation's side write is refused. Each on the real helper/original source;
a scalar state injection is not a substitute. Any coverage row still WAITING is reported
INCOMPLETE (release blocked). Real-device WM stop/JNI destroy/Activity recreation/FFI helper survival:
NOT_RUN until the orchestrator runs them.
