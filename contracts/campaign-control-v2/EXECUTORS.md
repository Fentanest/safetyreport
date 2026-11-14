# Golden execution assignments (optlink-2)

Executor is the tested product layer, not a license to seed its verdict. Native-only does not mean JDBC covers Android Worker/plugin lifecycle. Every assigned case must execute, with missing adapters reported NOT_IMPLEMENTED, never PASS.

| ID | Case | Executor | Owner / platform |
|---|---|---|---|
| 1 | `normal_stage_execute_consume_ack` | `native_only` | Kotlin + Swift actual native |
| 2 | `lost_reply_replay_no_grant` | `native_only` | Kotlin + Swift actual native |
| 3 | `lost_ack_retry` | `native_only` | Kotlin + Swift actual native |
| 4 | `rollback_no_cursor_advance` | `native_only` | Kotlin + Swift actual native |
| 5 | `gap_and_other_nonce` | `native_only` | Kotlin + Swift actual native |
| 6 | `old_v1_rpc_rejected` | `native_only` | Kotlin + Swift actual native |
| 7 | `receipt_slots_20000_and_cleanup_reserved` | `native_only` | Kotlin + Swift actual native |
| 8 | `gc_replay_retired_never_reexecutes` | `native_only` | Kotlin + Swift actual native |
| 9 | `lane_bound_ticket_cannot_cross_consume` | `native_only` | Kotlin + Swift actual native |
| 10 | `native_producer_advances_before_first_dart_intent` | `native_only` | Kotlin + Swift actual native |
| 11 | `other_producer_wins_between_snapshot_and_stage` | `native_only` | Kotlin + Swift actual native |
| 12 | `auth_write_100008_controls_bound_to_real_sql` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 13 | `normal_short_roots_1000_leave_zero` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 14 | `retired_tasks_and_all_old_tickets_never_initialize_control` | `native_only` | Kotlin + Swift actual native; Android Worker/Robolectric, iOS removed-entry-before-store policy |
| 15 | `unselected_phone_all_three_native_gates` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 16 | `auth_preparation_does_not_require_active_consent` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 17 | `release_stop_reply_loss_retains_original_cleanup` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 18 | `release_stop_failure_is_pending_not_swallowed` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 19 | `actual_sql_child_raw_future_and_finalizer_delay_gc` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 20 | `private_gateway_skip_and_start_cancel_race` | `dart_only` | CONTROL Dart real private gateway/SQLite |
| 21 | `original_revision_normal_writer_and_lock_order` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 22 | `closed_root_never_reopens_for_late_callback` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 23 | `updated_legacy_capacity_preserves_data` | `native_only` | Kotlin + Swift actual native |
| 24 | `owned_worker_session_then_real_completion_source` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 25 | `legacy_boolean_and_cross_session_completion_rejected` | `native_only` | Kotlin + Swift actual native |
| 26 | `related_close_failure_never_mints_completion` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 27 | `owned_completion_reply_loss_is_one_lifecycle` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |
| 28 | `never_attached_worker_has_zero_control_calls` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS; iOS engine-unused variant is Dart-only |
| 29 | `completion_barrier_orders_late_native_and_finalizer` | `dart_native` | CONTROL Dart drives actual Kotlin JSON-lines host; Swift/iMac host for supported iOS |

## Reporting and handoff

For the original 23 cases: native-only13, Dart-only1, Dart/native integration9. Six lifecycle cases are added as24–29. Android totals are native14/Dart1/integration14; iOS case28 is Dart-only, so native14/Dart2/integration13.

Dart owns integration orchestration. It asks the orchestrator for Kotlin host seed/action support; Native adapters receive only action/args and expose actual state. No SharingStatusService/NormalProductAuthority/private gateway verdict is produced from scalar native seeds. Dart-only may stub the native admission contract, never the product function being tested. Integration uses real Dart source/local SQLite and actual native transitions.

Native reports its complete native assignment, distinguishing kernel/JDBC from Android Worker/Robolectric or Swift plugin tests. It does not report all29 native-only PASS. Each integration case is reported by the integration runner; Swift provides the iMac host/build evidence and does not fake Android WorkManager. Platform policy variants execute their own assertions, not skips. Native generation/file-recovery proof and whole application data-preservation/UI proof are reported separately.

The previous 100k evaluation soak is not case12 auth/write100008. Case12 requires real retained public Dart auth/write paths plus native control. An additional native-kernel soak is useful evidence but not a replacement. For case15 unselected/lazy lifecycle, use a lazy host invoker and native plugin attach test; do not instantiate the ledger to prove it was never instantiated.

## Native harness applicability

Native-only kernel/codec/migration cases can run on JDBC/native host as supported;
retired Android Worker and plugin-before-store behavior requires the production
Worker/Robolectric or platform plugin boundary, not a ledger-only scalar verdict.
Case25's boolean/cross-session/live-resource denials exercise actual native schema/
session validation. Case24 additionally requires Native worker identity injection
and shared serial-queue tests. Integration cases involving worker ready/finish use
the Android production session class and its channel/host facade; Swift runs the
explicit engine-mode variant. A JSON-lines fake Worker result is not Worker evidence.

## Barrier/DB integrity correction assignments (optlink-3)

The optlink-2 counts above describe cases1–29 only. Append the following mandatory
cases, on **both** platforms; no WorkManager/background scheduling is added on iOS.
Android totals: native23 / Dart2 / integration20 =45. iOS case28's existing override
still applies: native23 / Dart3 / integration19 =45. Old IDs/steps are unchanged.

| ID | Case | Executor | Evidence / owner |
|---|---|---|---|
| 30 | A: internal release without another owner | native_only | Kotlin + Swift actual lifecycle/rows, all TTL/replacement variants |
| 31 | B: retirement is not original release/ACK | native_only | Kotlin + Swift original bindings, real receipt/GC |
| 32 | C: Fenced/Revoking/Reserved valid mismatch | native_only | Kotlin + Swift real stop/revoke/permit transitions |
| 33 | Same/old-DB/ended observation cannot alter current DB | native_only | Kotlin + Swift legitimate exchange then old observation |
| 34 | Open business/protected/native effect prevents internal release | native_only | Kotlin + Swift actual permits/production pending boundary |
| 35 | Spoofed owner name and legacy unknown origin | native_only | Kotlin + Swift actual acquire; legacy serialized fixture only for missing origin |
| 36 | Actual Fenced Future + last native pending delay root | dart_native | CONTROL Dart raw Future/real host; Swift foreground host |
| 37 | Original release response/ACK loss, rollback, B race | dart_native | CONTROL Dart original intent/private broker + actual host |
| 38 | Real ProcessGone versus live-engine uncertainty | native_only | Each platform's actual independent OS processes/owner lock/store |
| 39 | UUID observation outside SQL, before original end | dart_native | CONTROL Dart actual SQLite scope + native; null/different/same and fenced variants |
| 40 | Existing provenance vs proven first creation | dart_only | CONTROL Dart actual bootstrap adapter/SQLite; OWNER provides existing source hook |
| 41 | Limited original recovery never waits for normal admission | dart_native | CONTROL Dart auth lifecycle/pending source + native protection |
| 42 | Corrupt store safety, explained preserved Fault | native_only | Each native durable open/process harness, no automatic reconstruction |
| 43 | Corrupt control with unselected/selected personal use | dart_native | CONTROL Dart orchestrates actual FLOW/OWNER entrypoints and lazy native boundary |
| 44 | Normal1000 + DB-observed1000 actual root lifetimes | dart_native | CONTROL Dart collector/native host; supported foreground-only Swift |
| 45 | Close/owner/rename/fsync/manifest fault cuts | native_only | Each production storage boundary/independent process durable harness |

Required-before-fix failures are A/B/C (30/31/32), not only another old soak.
The seven `killsMutations` mappings are mutation **requirements**, not claims that
mutation tests have executed. Owners must report surviving mutations/NOT_RUN honestly.
Swift's existing pressure and finish-binding negative/mutation tests remain required;
these new cases do not replace them. Missing harness actions are NOT_IMPLEMENTED,
not delegated PASS. Integration owners request native action support via orchestrator.

### Action semantics and actual projections

All new actions are declared under schema.x-barrierFixtureActions with exact input
arguments. No output/expect enters an action. Names mean real procedures below,
not a license to directly set a verdict. A matrix action runs every listed variant
with isolated real owners/state; each projected asserted value must hold in **every**
variant, not just the last. Counts marked count-per-variant are per run, not a sum;
testedVariantCount is the actual number run. The driver may compare actual per-run
values for equality to form a common projection, without receiving expected values;
it must fail/report differing values, never hide a variant. Logs retain per-run facts.

- 30: bootstrap D, enter H, observe null, actual native end and consume/ACK. Run
  elapsed0/40000 × absent/present replacement owner. Drain final native pending,
  finish original session, inspect real SQL/native rows. A new owned session must
  try actual normal reserve/enter/begin/enterWrite and non-db_reset protected paths;
  their grants stay0 under persistent DB fence. Do not create a different ready DB.
- 31: A acquire1000ms; actual elapsed+2000; B acquire/ACK; inspect A Released but
  unconfirmed. Attempt each wrong binding, then original A release with real intent;
  inspect before ACK and after consume/ACK. Clean up B. No Foreign-as-success.
- 32: independently create each participant state using real reserve/enter/stop and
  InUse permit for Revoking. For each observation send original dbResetObserved
  while original D==bound; inspect fence/target. Close real permits, release B and
  try normal paths. Reserved ends never_entered. resetTarget preservation compares actual before/after (including absence). If a
  target-bearing combination is reachable, build it through legitimate reset;
  never invent an unreachable target/state combination as a product seed. No
  direct scalar Fenced/state seed.
- 33: same UUID under each state changes nothing; independently perform legitimate
  protected DB exchange to D2 before old D mismatch; a live valid old-D handle, if still reachable under the actual drain rules,
  returns Stale; if the exchange required its actual End/GC, Ended/Foreign is correct.
  Assert zero DB changes/grants in every reachable path and record exact codes.
  Do not keep a live participant by bypassing drain or fake D2 in control. Ended
  and absent observations never fabricate an admission.
- 34: independent runs keep actual business InUse, protected InUse, or production
  native uncertain-effect registration. Observe mismatch and attempt collect. Close
  the actual held thing, drop pending via production completion, recheck. Project
  release count **per variant**; do not require a new owner/status to trigger it.
- 35: public acquire with the special text is ordinary. Load an actual supported
  old serialized row without origin under a still-live owned fixture; classification
  is unknown. This specific migration fixture may inject historical bytes, never
  a fake automatic-confirm result. Only original release or case38 ProcessGone ends it.
- 36: hold a real original Dart HTTP/raw Future before fencing; internal token may
  retire while source remains pending. Completion cannot close the root. Complete
  Future, actual end/ACK, hold final cleanup callback/pending, then drop it through
  production decrement path and finish. No Native pending0=>Dart HTTP-ended proof.
- 37: use actual commit-reply drop, ACK drop, before-receipt rollback and a controlled
  B acquire/A release interleaving. Count original Dart intent objects, retain and
  resolve them, then actual completion; no native scalar cleanup verdicts.
- 38: launch actual owner process A, create each unconfirmed origin in independent
  variants (a single global stop does not mean three simultaneously Held stops).
  Projection unconfirmedBarrierCount3 is aggregate across those three real runs.
  Process B cannot acquire while A lives. Detach/TTL/worker return cannot end A.
  Exit A, acquire from B, run real startup recovery; previous epochs never execute.
- 39: real SQL observes null/different/same; let transaction rollback/end, hold
  original scope, notify same intent (with reply loss), consume/ACK, then end. Record
  actual event ordering/intent IDs/SQL calls per variant. No native await inside tx.
- 40: inspect real DB and original creation/exchange evidence with missing native
  bound supplied only as control observation. All existing-history variants create0.
  A positive first-creation transaction creates1; crash after that creation commits but before verification, then re-entry verifies
  it without another UUID. Unknown absence is never used as positive new-install evidence.
- 41: run independent actual auth-pending/verified-DB and DB-reset/InProgress-target
  variants, verify each through original source, run its restricted bootstrap/read/
  protected recovery and retry
  its existing operation ID. Hold normal writer concurrently: body0 until auth
  recovery and canonical validation complete, then body1 with original request.
  This is existing source recovery, not optional corrupt-store reconstruction.
- 42/45: corrupt real production control bytes/family. Required result before a user
  decision is explained Fault with original or checked archive intact, never fresh
  reconstruction. Inject faults at **existing** storage close/owner/rename/fsync/
  manifest boundaries. A branch with no quarantine path must reject before invoking
  a move; its corresponding fault case asserts that hook/move was never reached
  and bytes remain, not a fake successful manifest recovery. Actual restart verifies
  preservation under each cut. Independent authority variants are real serialized
  DB/auth/exchange fixtures; none supplies a recovery verdict to native.
- 43: use real SharingStatusService and lazy plugin boundary before touching the
  corrupt file. Actual personal entrypoints use their personal sources; selected
  shared Fault must not trigger global logout/reset. OWNER/FLOW provide their
  current adapter, not a CONTROL reimplementation. A ledger instantiated as the
  setup of an unselected variant invalidates its native-file0 claim.
- 44: actual original source closure, 1000 normal roots plus1000 reset-observed
  roots, with verified DB recovery/new independent lifetime as needed between
  iterations. Do not force Ready or wipe unrelated authority to prepare a loop.

Automatic corrupt-control cold reconstruction is separately decisionPending; it
is not an unexecuted mandatory golden case and cannot be reported as implemented.
