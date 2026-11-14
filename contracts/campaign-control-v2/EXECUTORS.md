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
