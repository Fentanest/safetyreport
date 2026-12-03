> **Current Q1 correction: optlink-4.2** — see [INTAKE-COVERAGE.md](INTAKE-COVERAGE.md)
> and RECOVERY-QA.md fixed coverage/aggregation section. Same14/version1 wire fields;
> required67 subsource reads,all scopes/raw secure slots/native key-counter inventory.
> Unsupported/read failure is never absent. CONTROL Dart consumer ACTUALLY verifies
> JWK signatures; UPLOAD supplies pure inputs. Accepted4.1 key/Q2/platform rules stay.

> **Current correction: optlink-4.1.** [RECOVERY-QA.md](RECOVERY-QA.md) is normative
> for required sourceEvidence/intakeReadSet, phase×alias publication, platform24/28,
> case29's split and all-affected-root checks, and exact frozen-key verification.
> Old3386e34d source notice without evidence is rejected; no implicit fallback.

# Frozen optlink-4.1 execution assignments

D221 Android recovery; D228 case59 first-binding exception; D227 iOS B. Both policies
are SELECTED. Old wire definitions/examples/cases1–45 remain unchanged. Missing
production actions/source adapters are NOT_IMPLEMENTED, never scalar-seeded PASS.

Android61 assignments: native28 / Dart2 / integration31 (E9: +case61). iOS47 actual: native24 /
Dart3 / integration20; exact14 DEFERRED_IOS (E9: +61) are NOT_IMPLEMENTED and iOS release blockers.
Case54 actual deferred DTO/plugin/simulator-module build is required now;60 and core45
execute their existing support. No Android PASS copied, no skip/NOT_APPLICABLE rename.

| ID | Case | Executor / Android owner | iOS |
|---|---|---|---|
| 1 | `normal_stage_execute_consume_ack` | native / Kotlin | actual supported variant |
| 2 | `lost_reply_replay_no_grant` | native / Kotlin | actual supported variant |
| 3 | `lost_ack_retry` | native / Kotlin | actual supported variant |
| 4 | `rollback_no_cursor_advance` | native / Kotlin | actual supported variant |
| 5 | `gap_and_other_nonce` | native / Kotlin | actual supported variant |
| 6 | `old_v1_rpc_rejected` | native / Kotlin | actual supported variant |
| 7 | `receipt_slots_20000_and_cleanup_reserved` | native / Kotlin | actual supported variant |
| 8 | `gc_replay_retired_never_reexecutes` | native / Kotlin | actual supported variant |
| 9 | `lane_bound_ticket_cannot_cross_consume` | native / Kotlin | actual supported variant |
| 10 | `native_producer_advances_before_first_dart_intent` | native / Kotlin | actual supported variant |
| 11 | `other_producer_wins_between_snapshot_and_stage` | native / Kotlin | actual supported variant |
| 12 | `auth_write_100008_controls_bound_to_real_sql` | integration / CONTROL Dart (actual host) | actual supported variant |
| 13 | `normal_short_roots_1000_leave_zero` | integration / CONTROL Dart (actual host) | actual supported variant |
| 14 | `retired_tasks_and_all_old_tickets_never_initialize_control` | native / Kotlin | actual supported variant |
| 15 | `unselected_phone_all_three_native_gates` | integration / CONTROL Dart (actual host) | actual supported variant |
| 16 | `auth_preparation_does_not_require_active_consent` | integration / CONTROL Dart (actual host) | actual supported variant |
| 17 | `release_stop_reply_loss_retains_original_cleanup` | integration / CONTROL Dart (actual host) | actual supported variant |
| 18 | `release_stop_failure_is_pending_not_swallowed` | integration / CONTROL Dart (actual host) | actual supported variant |
| 19 | `actual_sql_child_raw_future_and_finalizer_delay_gc` | integration / CONTROL Dart (actual host) | actual supported variant |
| 20 | `private_gateway_skip_and_start_cancel_race` | Dart / CONTROL Dart | actual supported variant |
| 21 | `original_revision_normal_writer_and_lock_order` | integration / CONTROL Dart (actual host) | actual supported variant |
| 22 | `closed_root_never_reopens_for_late_callback` | integration / CONTROL Dart (actual host) | actual supported variant |
| 23 | `updated_legacy_capacity_preserves_data` | native / Kotlin | actual supported variant |
| 24 | `owned_worker_session_then_real_completion_source` | integration / CONTROL Dart (actual host) | actual supported variant |
| 25 | `legacy_boolean_and_cross_session_completion_rejected` | native / Kotlin | actual supported variant |
| 26 | `related_close_failure_never_mints_completion` | integration / CONTROL Dart (actual host) | actual supported variant |
| 27 | `owned_completion_reply_loss_is_one_lifecycle` | integration / CONTROL Dart (actual host) | actual supported variant |
| 28 | `never_attached_worker_has_zero_control_calls` | integration / CONTROL Dart (actual host) | actual Dart-only (engine-unused variant) |
| 29 | `completion_barrier_orders_late_native_and_finalizer` | integration / CONTROL Dart (actual host) | actual supported variant |
| 30 | `barrier_A_internal_release_without_other_owner` | native / Kotlin | actual supported variant |
| 31 | `barrier_B_retire_requires_original_confirmation_ack` | native / Kotlin | actual supported variant |
| 32 | `barrier_C_fenced_revoking_mismatch_records_db_fence` | native / Kotlin | actual supported variant |
| 33 | `barrier_C_stale_or_same_observation_cannot_rebind` | native / Kotlin | actual supported variant |
| 34 | `barrier_internal_release_requires_permits_effects_zero` | native / Kotlin | actual supported variant |
| 35 | `barrier_origin_spoof_and_unknown_never_auto_confirm` | native / Kotlin | actual supported variant |
| 36 | `barrier_fenced_future_and_last_pending_delay_root_close` | integration / CONTROL Dart (actual host) | actual supported variant |
| 37 | `barrier_original_release_faults_and_supersession_race` | integration / CONTROL Dart (actual host) | actual supported variant |
| 38 | `barrier_process_gone_is_distinct_actual_end` | native / Kotlin | actual supported variant |
| 39 | `db_mismatch_original_sql_scope_notifies_before_end` | integration / CONTROL Dart (actual host) | actual supported variant |
| 40 | `bootstrap_provenance_missing_bound_never_means_fresh` | Dart / CONTROL Dart | actual supported variant |
| 41 | `recovery_only_admission_does_not_wait_for_normal_work` | integration / CONTROL Dart (actual host) | actual supported variant |
| 42 | `corrupt_store_required_safety_preserves_fault_not_fresh` | native / Kotlin | actual supported variant |
| 43 | `corrupt_control_unselected_zero_and_personal_separation` | integration / CONTROL Dart (actual host) | actual supported variant |
| 44 | `barrier_normal_and_db_observed_1000_real_root_closures` | integration / CONTROL Dart (actual host) | actual supported variant |
| 45 | `corrupt_store_close_manifest_crash_cuts_preserve_authority` | native / Kotlin | actual supported variant |
| 46 | `recovery_control_only_source_verified_then_approved` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 47 | `recovery_independent_authority_rejection_matrix` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 48 | `recovery_durable_cutpoints_reenter_same_operation` | native / Kotlin | **DEFERRED_IOS — release blocker** |
| 49 | `recovery_original_auth_pending_continues_without_new_intent` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 50 | `recovery_unknown_reset_target_is_not_dataset_identity` | integration / CONTROL Dart (actual host); step 2 on Android: no original exchange workflow (D274), existing expected values only (E9) | **DEFERRED_IOS — release blocker** |
| 51 | `recovery_only_initial_cold_owner_no_hot_reset` | native / Kotlin | **DEFERRED_IOS — release blocker** |
| 52 | `recovery_remote_unknown_frozen_and_sequence_preserved` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 53 | `recovery_restricted_owner_never_waits_on_normal_admission` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 54 | `recovery_typed_ui_and_personal_unselected_separation` | integration / CONTROL Dart (actual host); "typed_ui" = the typed recovery state, not a screen (E9-4d, see matrix 54) | actual deferred surface + build |
| 55 | `recovery_session_challenge_and_approval_reply_loss` | native / Kotlin | **DEFERRED_IOS — release blocker** |
| 56 | `recovery_source_change_and_approval_crash_revalidate` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 57 | `recovery_unknown_continuity_or_file_inventory_preserves_fault` | native / Kotlin (5 native-read faults); integration / CONTROL Dart (actual host) for the 4 receipt-sourced faults, supplement `case57-receipt-sources` (E9) | **DEFERRED_IOS — release blocker** |
| 58 | `creation_write_ahead_receipt_publish_crash_reentry` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 59 | `creation_legacy_missing_receipt_and_empty_control_classification` | integration / CONTROL Dart (actual host) | **DEFERRED_IOS — release blocker** |
| 60 | `native_internal_stop_checks_actual_affected_callbacks` | native / Kotlin | actual supported variant |
| 61 | `sharing_restart_user_confirmed_quarantine_then_relink` | integration / CONTROL Dart (actual host; relink step needs the local server stack) | **DEFERRED_IOS — release blocker** |

## Selected branch execution / reporting

Case59 steps are materialized as commonSteps + first_binding_exception ONLY. Its
reject_unknown branch is inactive documentation, not runtime input or fallback.
The source runs all D228 guards; exception never applies to unreadable/current-
generation/positive-trace cases. It records policy lineage/local redacted event,
not restored old obligations. Broad ambiguous-legacy denial is overridden only here.
iOS46–53/55–59 have steps=[] and DEFERRED_IOS metadata, so an old runner cannot
pretend they executed. CONTROL Dart upgrades its runtime report to account for
exact deferred IDs separately; iOS release must reject remaining13. Missing or
conflicting selected profile is a hard failure, not a default from platform/order.

Case54 iOS executes healthy→idle / corrupt→deferred(deferred_ios, origin=deferred_ios)
/unselected→native-control0 and personal success; no reconstruction/approval. Other
recovery actions reject Unsupported. Required current iOS evidence includes typed
DTO decoding/plugin behavior and simulator SDK/module compilation, not UI/device.

## Actual source / native evidence boundaries

Native-only cannot fake SharingStatusService, NormalProductAuthority, original Dart
Future join or source proof. Native physical48/51/55/57/60 plus original assignments
use production channel/storage/independent OS lock; a host restart is not process-
lock evidence. Native source notice test injection is kernel evidence only, never
proof of original Dart/OWNER/UPLOAD verification. The actual source runs in integration.
Arguments/actions never contain expected values or product verdict seeds. Matrices
run every reachable variant, preserve per-run facts, and do not report only the last.
Source51 actual process owner; freeze/cleanup under same serial boundary. Real raw
HTTP/SQL/finalizer Future remains with original owner even if native resource Fenced.
First40 provenance checks use actual private source/SQLite, not the removed slice.
Core12 retains100008 controls/11112 actual SQL;14 Android Worker boundary is not JDBC.
Case23 processGone/updated history preserves personal/normal data. Old100k evaluation
soak is not retained auth/write or recovery evidence. Normal1000 roots must leave0.

## New recovery matrices46–61

46 supported auxiliary corruption + original continuity/independent authorities;
47 strict malformed/read/close/UUID/auth/schema/ACK/counter/WAL-only-target rejection;
48 physical probe/copy/close/manifest/rename/fsync/stage/publish/dual-approval crashes;
49 original auth pending/preparation/controller (same op/target/generation);
50 real reset/exchange source; dataset is never a native reset UUID;
51 live OS-owner excludes recovery; screen/engine/TTL never cold reset;
52 original frozen bytes/ACK/receipt/counter, ensureKey/nextSequence/sign/POST0;
53 original program+parent+permit kind+consumer, illegal same-consumer writes/new intent0;
54 unselected main/runPersonal creates local provenance, later sharing; D220 personal use;
   (E9-4d, where each value is measured; names and expected values unchanged) step 2
   `recoveringBeforeChecks`/`recoveredAfterBothCommits` are the recovery STATE read on the actual host
   from the control reply (`recoveryReply.state`; Dart `ControlRecoveryState`, native
   `ControlRecoveryReply.state`), not a screen; `fakeRecoveryButtonCount` is a STATIC measurement: the
   places in `lib/screens` and `lib/widgets` that call the recovery path directly (expected 0). No
   contract sentence asks a screen to show recovering/recovered.
55 issued binding and both applied source notice replies lost, same payload1 effect;
56 A authority/F existing frozen stable while personal unsigned P append continues;
57 established-use unknown continuity/inventory faults, not D228 eligible legacy;
58 all actual creators, background race, pre-open intent/staged D+receipt, no-clobber,
   SQL→external activation→binding and17+3 native observed cuts with same op/D;
59 positive creation/healthy existing no-receipt/legacy first-bind and selected D228
   eligible shapes, every positive trace/unreadable/current-generation exclusion;
60 actual related callback vs proven unrelated state; method name status is not proof;
61 (E9, CREATION-SCOPE F7) user-confirmed sharing restart: offer only on the five proven
   targets, zero writes/moves/fresh before confirmation and in the same process, next cold
   start claim → re-judge → one userRestart quarantine (byte-identical, personal records
   untouched) → one native and one shared genesis, every durable cut resumes the same id,
   status/observe agree, source-mismatch target needs the same re-computed fact on both
   starts, unreadable request record kept, repeated failed starts counted (failedStarts) and shown with
   the D273 second message from the second one (E9-3), takeover relink + server_completed, same report
   new server row0, first upload after relink accepted with the same device key fingerprint (E9-3). Mutations: probe I/O failure as row-unreadable, requested refusal removed,
   re-judge before claim, completeUserRestart branch removed, creation record left at root,
   lineage after shared family, restart counted as transferred-in, unreadable/malformed fact as absent.
61 (E9-5) native supplement case61-native-genesis-record (native_only, actual host): kill at each cut of
   the first native genesis after an applied restart — genesis exactly 1, NONE plan 0, adoption entry 0,
   second genesis 0; after `consumed`, family+pin removed → not fresh. Mutation
   `continuation_without_started_check` must fail the D228 empty-shape adoption test;
   `completeUserRestart_without_consumed_check` must fail the second-genesis test. (E9-7) The closed list
   of interrupted-genesis shapes is fixed (CREATION-SCOPE F7). Native evidence (feat/case48-recovery-cuts
   cc41395d): `RestartControlPortTest.theRestartsFirstGenesisKilledAtEveryWriteEndsInOneGenesis`,
   `constructedPreCommitShapesUnderAStartedGenesisContinueToOneGenesis`,
   `anEmptyShapeWithoutAStartedGenesisIsNotContinued` (the started-check mutation),
   `familyAndPinBothLostAfterTheConsumedGenesisIsNotANewInstall`, `RestartGenesisCutShapesTest` — run in
   one Robolectric process with the on-disk bytes copied at each cut and restored. A run of this supplement
   with actual host-process kills, as its `requires` states, is NOT_RUN. The offer matrix adds the orphan-sidecar quarantine states as targets
   and recovery_pending/archive_orphan/control_family_lost/quarantine_manifest_invalid as no-offer.
50 (E9) step 2: Android has no original exchange workflow (D274); measure the step-1 original's
   reset operation/target unchanged from the actual control row; never run/count case61 here.
57 (E9) the four receipt-sourced faults (SQL meta receipt, OWNER no-backup record) are not
   native inputs; dart_native supplement case57-receipt-sources runs them with the same expected
   values; case57 is COMPLETE only with both executors' evidence.
   (D315) 2.7.6 known defects: `external_receipt_only_restored` and `old_prepared_backup_vs_activated`
   fail on the current pair check (`control_bootstrap_inspection.dart:927-941`). Their requirement and
   expected values are unchanged and they are never removed or skipped; the release gate counts them
   separately as known defects, never as PASS.

Corrected Kotlin f0b9048e literal catalog0 is separate from initial android_metadata-
only business-table0. Runtime.halt is actual process exit, not a power-loss claim.
iOS existing stage+fsync+rename already survives initial unpublished0B/35B; canonical
0B/partial is corruption. Do not copy Android initial-create findings to Swift.

## Ownership / first vertical slice

OWNER exclusively owns CommunityStore actual creator/publish/strict inventory; UPLOAD
extracts pure existing readonly validators (normal loader/migration/discard/cursor0);
CONTROL Dart owns original private source/program/DTO/runner; Kotlin owns candidate/
journal/gates and read-existing key/counter outside ledger lock; FLOW owns factory/UI.
iOS does minimal deferred DTO/build now; its14 (E9: +61) auto-execution obligations stay blockers.
No file is edited simultaneously by two owners. Existing OWNER repair/UPLOAD personal
witness hunks retain serial ownership. Native host fingerprint19cab020 already exists;
verify actual source/schema/compiler/runtime handshake, do not duplicate that work.
First integration is unselected personal DB creation→personal append→later choice
(54/58/59), then existing no-receipt/control-only46, original pending and approval cuts.

Asset validation/generation is not runtime/mutation PASS. Platform/source owners
report their actual assigned cases plus deferred/not-implemented explicitly.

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
verification/mandatory supplement is incomplete,not PASS. Business24/channel12/case60
and old core definitions/examples/first45 objects remain; four actions unchanged. [E9: +case61, see CREATION-SCOPE F7]

## optlink-4.2 source coverage supplement

Q1-source-coverage is the ninth mandatory supplement for existing47/59. For EACH
catalog subsource,seed its actual original table/meta/raw-secure/native artifact
alone,then separately fail its raw read,and remove its reader. Approval must remain0
for positive/unsupported/malformed/error/missing-reader fixtures. Actual retained unsigned scan/capture cursors are positive attempt/history. Only
empty schema/absent cursor controls are neutral; no pre-use row sentinel is proven. Asset reference aggregation is not actual raw-reader PASS. No status/expect
projection may be injected into native to fake these runtime producers.

Expected positive anchors include auth_transition_preparation-only,secure ConsentHistory-
only,old-scope slot/orphan ACK/receipt/tracking,qbatch/superseded/retired signed body,
legacy event_bound/handoff/original proof,and any native key/counter/issuance history.
Coverage audit records actual reader IDs/statuses locally. Missing native/OWNER domain
reader or unsupported remaining artifact is incomplete,not all14 absent. Complete F0
must include all refs+raw secure uncertainty+counter integrity. empty source_queue0
is not F0; coherent remoteUnknown is NONEMPTY. UPLOAD returns serverKeyId and
sequenceScopeHash/signingBytes/P1363;CONTROL private consumer alone performs JWK verify.
Recovery/session-only JWK is never diagnostic;unselected/ensureKey reads0. No recovered=
upload permission, no server-rejection frozen re-sign/new key_id. D22713 stays deferred [E9: 14 with case61].

## optlink-4.3: exclusion6 only

Actual producer-created retained scan/capture cursors/classifications deny D228 even
without signatures or ACK. Empty supported schema/absent row remains neutral. Use
the two original producer-shaped cursor fixtures,not a valid-row=fresh inference.

## optlink-4.4 unassigned-ticket-closing (existing lifetime, both platforms actual)

Read UNASSIGNED-CANCEL.md. Native-only race/binding/tx/cache/root-pin checks and actual
sealed Dart cleanup/collector are both required for this supplement;case60 total stays. [E9: +case61, see CREATION-SCOPE F7]
Kotlin host must add {op:stop_admission} invoking ORIGINAL session.stopAdmission through
that actual session serial. Use issue-ticket response known→worker deadline/onStopped
native stop→Dart cancel/ack→actual collector finish. Raw finishOwnedScope is not a normal
collector failure reproduction. Production Worker tests verify original callbacks;
iOS uses actual engine closing equivalent,no WM addition and NOT D227-deferred.
Do not open closing work stage to create a cancellation handle. Missing action/complete
race is NOT_IMPLEMENTED/NOT_RUN,not fake verdict or skipped PASS. Assigned ticket variant
rejects and source resolves original handle/result cleanup. Same-ticket cancel/ack
losses replay,changed identity rejects,late stage/execute grant0,lane sequence delta0.

## optlink-4.5 limited supplements

closing-issue-requery is actual Android/Dart/Swift existing lifetime:issue commits,
reply lost,actual native stop_admission,exact original args requery IssuedMine,same
ticket cancel/ack. Wrong/no-current queries allocate0;ordinary work stage remains denied.
publication-program-binding checks original persisted sourceCheckId/candidateEpoch,
independent entry epoch,nonnull control binding and real private proof/OS-lock/commit/
fsync/alias checks. OWNER storage sole writer,Kotlin actual typed consumer. L1 remains
UNRESOLVED pending engine-loss scope;do not claim source-lost pin recovery complete. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]
Source coverage adds personal capture_retry raw reader68/neutral exclusion8;known
personal-only frames neutral,unsupported/read failure rejects. See CORRECTION-45.md.

Item4 supplement original-terminal-cleanup-confirmation is existing participant/permit
lifetime actual on Android AND iOS,not D227. Auto Reserved→Ended and Granted→Closed
must remain unconfirmed/pinned through allocation ACK. Original end/finish returns Ended;
original applicable abandon/actualTxnEnd/closeProtected returns Closed,confirming only
same authenticated owner+actual end checks. Then original consume/ACK/no refs allows GC.
30/32/34/19/44 harnesses must not use early-GC Foreign as successful never-run cleanup.
33 unknown/genuinely already-confirmed collected handle remains Foreign. Runtime native
flags plus actual Dart join/replay evidence required;L1 source-loss still unresolved. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

Item5 completion-progress-wakeup:actual Android/Dart and supported iOS native memory
callback (not D227). Host actual production serial hold/release task plus actual event
sink/ACK/drop observation,nonblocking release facade,queue counters from production.
Deferred finish→actual progress→same packet success,without progress/after success/
foreign/duplicate finish retry0. Lost FINAL event/ACK must retain/wake same revision;
finish failure cannot produce revision. Source proof/join and native validation still
required. Callback decoder/build is actual;engine-loss L1 is NOT solved by notification.

Progress producer/lock constraints:submit finally queued drop,releaseCallbackReference,
original handle/unassigned ACK pin drop,ordinary end/permit close,and stopAdmission
are actual candidates. Emit only after commit/ledger unlock,asynchronous outside session
serial/locks;no ledger→session lock/invoke. Delivery/transport ACK bookkeeping does not
enter counted owner-work queue or produce self-progress. Required workerFinish regression:
store fixed value→queued>1 Pending→changed packet rejects/value unchanged→real progress→
same packet succeeds. Keep original source/engine identity;L1 loss remains undecided. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

Actual2d62d88e boundary:control root already closed while workerFinish Pending and
finishReply absent. Test wake delivered then same packet ACK;scopeClosed/root.closed
suppression must fail. Keep memory sink/needed serial until original worker final
ACK/teardown,not merely control closure or never-attached condition. No root reopening.

## optlink-4.6 P1/P2 — existing completion-progress-wakeup supplement

Kotlin+actual Dart integration/iOS existing lifetime each implement original terminal
reply commit exactly-once revision after root closed. Native keeps immutable terminal
result+packet binding independently of ordinary Received;Dart applies exactly once
and returns ResultReceived. Same callback adds optional terminalResult+ACK enum only;
no new endpoint. PureFault/Pending no terminal payload or timed finish/state query.

Required actual serial cuts:baseline before first pending;real decrease pre-arm and
post-arm;pending decision race;r in-flight then r+1/late r ACK;active→idle event. Native
commits reply/result obligation BEFORE RPC response;tx hint only,post-commit serial
outside dispatch. Limit means max5s interval/one logical in-flight,never retry-count
discard;one hanging callback Future must not block retained delivery forever.

Terminal loss test:root closed,first finishReply success,response lost;terminal event
Received while source handoff held;cached RPC responses lost finite1/3/7,then source
handoff release+finite terminal event/ACK losses settle. Original result receipt1/
termination1,new revision from delivery0/business0/grant0/fresh finish0. Hold actual
Dart source delivery task (not fake readiness),read actual cached reply from native.
Also verify wrong packet reject,ordinary Received/Closed cannot clear result pin,
ResultReceived loss duplicate dedup,late RPC error never restores Pending. The same
source/native evidence must kill listed supplement mutations;assets alone NOT_RUN.

## F7 D251 V4 sharing setup

The additional Android executor is defined in [the V4 F7 appendix](SHARING-RESTART-HISTORY-V4.md) and described by `sharing-restart-history-golden.json`.
The existing general evaluator and case 61 retain their original five-target contract.
The sharing setup executor first verifies the extra native evidence and the read-only
all-scope upload obligations. It records the v2 request after explicit confirmation and
uses the existing fenced cold start and quarantine steps. Host checks exercise the
native source classification, the OWNER journal, the setup widget and the Dart runner.
Physical Android update, process death and server relink checks require the corresponding
runtime environment.
