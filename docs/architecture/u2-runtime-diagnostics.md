# U2 runtime diagnostics

`runtime_diagnostics.dart` emits one bounded JSON record per observed checkpoint.
The payload tag is **`SR_U2 `**, including the trailing space. Android's stdout
logcat tag remains `flutter`; `-s SR_U2` is therefore not the filter. On the approved
U2 device/PID, use the existing collection rules (no logcat clear):

```sh
adb -s "$DEVICE" logcat --pid="$APP_PID" -v threadtime | grep -F 'SR_U2 '
```

This is a collection example, not permission to connect to a device. A new PID
needs a new PID filter after process death. The records are emitted through
stdout in release as well as debug, with no `kDebugMode`/assert gate, new platform
method, file, timer, retry, network call or awaited logger. Logs are best effort;
missing/truncated records are not evidence of successful work or native End.
The implementation does not pause at a checkpoint. Observing `T_begin` and then
killing a PID cannot by itself prove that the effect/finish did not already run;
correlate the later records and the approved consistent snapshot/state evidence.

## Common fields and privacy

| Field | Meaning |
|---|---|
| `v` | Schema version 1 |
| `pid`, `source`, `seq` | OS PID, hashed isolate marker, monotonically increasing isolate-local sequence. Order by this pair within a PID; do not infer total order across isolates/processes |
| `event`, `stage` | Closed enums below. `T_begin` has that exact spelling |
| `call`, `channel`, `method` | Local invocation ID and fixed channel/method labels. Join call→reply/error using `(pid, source, call)`; concurrent replies may finish in a different order |
| `code`, `target`, `phase`, `unit` | Exact allowlist members. Unknown strings become `other` plus `<field>_ref` |
| `op_ref`, `db_ref`, `handle_ref`, `parent_ref`, `request_ref`, `ledger_ref`, `process_ref`, `engine_ref` | `h:` plus the first **16 lowercase hex** characters of SHA-256 over the complete UTF-8 identifier. Stable across runs for comparison, not original identifiers or authority |
| `generation` | Observed canonical auth generation; never used for a decision |
| `grant`, `replayed` | The client's validated reply values, not permission created by logging |
| `participants`, `permits`, `barriers` | Nonnegative integer counts from native `lastRecovery`; absent/untyped is omitted rather than reported as zero |
| `error` | Fixed category `sqlite/platform/missing_plugin/state/argument/format/other`. The failure location event also classifies type errors. |

A failureLocation event adds the original error type, a process-local run
number, and the basename and line of the first recognized app package frame.
The stage identifies the unit body, actual child join, driver finalizer, unit
cleanup, upload, or upload preflight. A unit and its enclosing upload use the
same run number. Other stack formats can leave the location absent. Exception
messages, full paths, frames, and business identifiers stay out of the record.

There is no arbitrary message or JSON payload field. Accounts, credentials,
sessions, descriptors and DB paths are not emitted. Identifier inputs are always
hashed, including short fixture identifiers. Response codes/methods/unit names
are allowlisted rather than accepted through a permissive regex. Unknown wire
codes retain their actual business meaning/exception; only their log rendering
is normalized. Sink/encoding/output failures are swallowed within the observer.
`enabled=false` and the synchronous test sink affect observation only. The
production default is enabled and writes stdout; no settings/feature flag is
added to the product UI.

## Checkpoints for B1–B6

| Event / stages | Boundary and useful fields |
|---|---|
| `authTransition.start` | Controller acquired admission and is about to seek protection; `op_ref/db_ref/target` |
| `authTransition.T_begin` | `_begin` transaction actually committed a fresh pending generation, before effect; `generation`, `phase=transitioning` |
| `authTransition.observed` | Existing pending/completed operation was observed; **not another T_begin or effect**; `code` is the existing transition status |
| `authTransition.effectStart/effectDone` | Core controller's whole effect callback entered/returned. This includes preparation; external credential effect is the separate event below |
| `authPreparation.effectStart/effectDone/sessionVerified` | Product credential effect entered/returned and external session matched target; same `op_ref/generation` |
| `authPreparation.receiptCommitted` | Product preparation receipt SQL actually committed after session verification. Receipt contents/credential bytes are never logged |
| `authTransition.finishCommitted` | Completion CAS transaction committed, including observed-pending recovery. `phase` is target-specific (`stable`, `logged_out`, etc.), not an assumed stable result |
| `authTransition.error` | Original effect/controller failure is propagated unchanged; classification only. Protection cleanup still follows original finally blocks |
| `authInstall.start/result/observed/error` | Actual new install, installed/already-installed/unavailable, join of original install, or failure. Original untyped cause is classified **before** startup normalizes it to Wait. `installed` includes `db_ref` |
| `authRecovery.start/result/error` | Actual `recoverAtStartup` observation/result (`none/pending/completed`) or original failure. Missing producer also emits `unavailable`. Result has the observed row generation/op/phase; successful recovery reports completed phase. No effect replay is added |
| `nativeState.observed` | Validated `status` reply's native health, bound `db_ref`, ledger/process/engine refs and `lastRecovery` counts. This is a **snapshot read**, not Dart claiming to execute native process recovery |
| `bootstrap.start/observed/result/error` | Dedicated bootstrap path; `db_local_verified` only after actual open/verify I/O ends, then native verification reply with the same `db_ref`, then result (`BootstrapReady`, etc.). Observer/no-grant paths have no local DB verification event |
| `unit.entered` | Fresh native Running callback reached for U-M2/U-N/U-R/U-C.recv/U-C.local/U-G; same `parent_ref` joins a driver. All units may be entered/prepared before the first body starts |
| `unit.bodyStart/bodyResult` | Actual body started/returned; `code` is `UnitResultKind` (`progress/yieldProgress/noProgress/waitExternal/blocked`). Does not assert HTTP/SQL effects or actual child End |
| `unit.skipped/observed/error/cleanupPending` | Gate/backoff/unknown lower bound, no fresh grant, body failure or uncertain cleanup. Skip is distinct from executing a body |
| `owner.ended/cleanupPending` | Broker entered closedOwned or retained unresolved cleanup. Unit/write/protected handles join confirmed resource cleanup; a bootstrap scope can close locally without a native unit End. `code` identifies resource kind for ended; refs join owner to the unit/driver. Confirmed cleanup retries emit owner.ended only when actually confirmed |
| `unit.ended` | Runner's original unit Future returned after executor joined children and confirmed actual native End; result or `skipped`. A thrown body can still have owner.ended without a normal runner return |
| `channel.call/reply/error` | `campaign_control_v1` maps to `com.fentanest.mysafetyreport/campaign_control_v1`; transport calls from the control client. Local pre-admission refusals may have no call record, and a local request-validation error can have an error record without a preceding call. `community_work` maps to `com.fentanest.mysafetyreport/community_work`; Worker ready/finish. Errors preserve allowlisted native codes. A successful void finish reply carries its fixed outcome; bootstrap StorageWait remains the existing error acknowledgement path |

Unit names, Running callbacks and body results demonstrate runner reachability.
They do **not** certify domain GC deletion, ACK/receipt provenance, server effects,
credential byte equality, native ledger row contents or a successful release.
B6 effects still need the corresponding approved product/server evidence. This
change does not activate scheduling or alter any unit producer. It does not add
fault injection, consistent-snapshot/export tools, or a new U2 approval surface.
