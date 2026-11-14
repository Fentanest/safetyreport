# Campaign control v2 — shared contract

Normative inputs for Kotlin/Dart/Swift: `schema.json` and `golden-transitions.json`.
These describe the new implementation; they do not claim that v2 currently runs.
The schema is JSON Schema 2020-12. `x-businessMethods` fixes 32 mutating business
methods (31 existing plus `endUnitWithOutcome`), their exact payload/result fields,
lane and sole fresh-grant code. The three existing observations plus laneSnapshot/resourceSnapshot are outside the
receipt protocol. Fifteen channel methods implement observation/transport/closure.
Native-only actions are listed separately; old WM tickets are not old RPCs.

All maps reject unknown fields. Validators must additionally enforce relationships:
requestId = `r2:<rootId>:<w|s>:<seq>`; root/lane/seq match the issued handle;
current attachment and issuer match the messenger/internal caller; all ticket
nonce/consumer/ordinal fields match; an At deadline is later than sampleNowMs;
outcomeId equals the originating child UUID; result grant=true is possible only
for the declared first grant and never for a replay. Int64 overflow is Fault.
`accepted=false` means confirmed rollback only. Ambiguous commit has accepted=null
and requires Fault/resolve, never fresh issuance. No v1 mutation fallback.

## Canonical codec and tickets

Canonical bytes are UTF-8 JSON, ASCII-sorted object field names, no whitespace,
no Unicode normalization, integers in exact base-10 (no float/exponent), booleans
and null literal. Strings keep Unicode and `/`; escape quote/backslash, use
`\b`, `\t`, `\n`, `\f`, `\r` and lowercase `\u00xx` for other controls.
No non-ASCII object field names occur in production payloads. The extra Unicode
codec fixture also fixes scalar field sorting (the existing ASCII names avoid
platform UTF-16/scalar sort differences).

`ticketCore` contains precisely the ordered-by-canonical-key fields in
`x-rules.ticketSigningTuple`, **including lane**. Its HMAC-SHA256 uses a fresh
32-byte process key; the key never leaves native and is not persisted/logged.
`intentTicket = ct2.<unpadded-base64url(canonical(ticketCore))>.<lowercase-HMAC>`.
Issuer capabilities are opaque native credentials bound to that root, producer
and messenger/internal dispatcher; never print them. Constant-time MAC comparison.
The synthetic key in vectors is test-only and must never become a runtime default.
The request digest is SHA256(canonical({ticketCore, seq, command})). It excludes
opaque producerCapability/ticket encodings but binds every semantic owner field.
Stage returns the exact issued handle. Changing nonce, owner, lane or payload
cannot resolve/cancel/consume/ACK another intent. Retired issuer ordinals cannot
be reissued; UnknownDisposition cannot be silently moved to another sequence.

## Consumption and semantic outcome

issueIntentTicket -> stageRequest -> executeRequest -> consumeRequest -> ackRequest.
Only the issuing consumer can consume. Consume synchronously records ownership,
start/suppress and cleanup obligations; it never awaits another RPC or body finish.
An enter replay has grant=false and starts no new body. ACK loss repeats that ACK.
Repair final/pin forbids ACK until completeRepair. A terminal receipt may be GC'd;
watermark plus authenticated issuer ticket reject a delayed request without execute.

`endUnitWithOutcome` has an exact tagged union:

- Ran: original workIdentity, child-bound outcomeId, result and original nowMs.
  Actual End and durable unreported descriptor commit together. Applying retry
  metadata CASes unreported -> applied once. Request cancel is not semantic discard.
- NotRun: original operation/consumer, native admission phase and a private broker
  proof of **business-body latch suppressed**, actual preparation and children
  ended. Native entered does not imply business body started. No retryCount/at
  mutation. Unentered unused reservations use the same explicit disposition.
- Unknown: actual preparation/children ended but body start/result uncertain.
  Actual resource may End; semantic duty stays pinned. Timeout/cancel alone never
  manufactures NotRun. A started/unknown business latch cannot use NotRun.

Body start and suppression must be one CAS owned by the original operation.
Preparing a native unit is a different latch from starting the product body.
Pre-body preparation failures preserve control failure/re-evaluation duties, while
NotRun changes no NoProgress/backoff. Required results survive actual parent End
and restart; normal final plans wait for applied/explicitly_obsolete/not_run.
Only verified scope closure can obsolete an outcome; stop/parent End is not proof.

## Capacity, resources and wake

Rows/head/result have fixed separate slots, never two 16KiB payloads inside root.
20,000 rows/table, 16,384 UTF-8 bytes/row; payload/result <=8192, refs<=2048,
metadata<=4096 and validate the final composed row. Terminal byte budget and
pending-outcome slots are reserved before grants. E includes two fixed native
roots (legacy and scheduler), 2E head/receipt slots and **4E producer ticket slots**
(two producers x two lanes); producer metadata may use two rows holding two fixed
slots each. Four ticket slots do not become four lane heads. No client-created root.

Settle never indirectly allocates plan/delivery. Demand is durable; a fixed native
scheduler and registered periodic recovery work drain it after commit/space/Ready/
restart. WorkManager registration is independent of ledger Ready/bootstrap grants.
Unregistered scheduler blocks new work, never actual close. Demand/scheduled/done
are different watermarks. Swift keeps unsupported background wake explicit.

ActualResourcesEndedProof contains all six domains. failed/unknown in any domain
forbids Closed/GC. Void close wrapper, WM result, engine.destroy or campaign-only
counter do not prove storage/HTTP/inbox quiescence. NotRun is not this whole-worker
proof. Inbox item ACK and control ACK are different operations.

## Golden driver interfaces and test status

Vectors contain concrete wire examples and native-test-only actions/seeds.
`expect` is a projection of actual native/transport state; do not pass it into
an adapter or synthesize state by editing expected JSON. `drop_next_reply` drops
only delivery after the real commit. Fault injection rolls back the actual tx.
20k seed must materialize real rows/reservations. Process restart reopens storage
under a new owner epoch. Old valid tickets must run once under new v2 authority;
old Claimed/obsolete/duplicate tickets run zero additional bodies.

Readers/adapter spines:

- Dart: `test/community/campaign/control/control_v2_contract_assets_test.dart`
  and `test/support/control_v2_golden_driver.dart`.
- Kotlin: `packages/community_attestation/android/src/test/kotlin/com/fentanest/community_attestation/CampaignControlV2ContractTest.kt`.
- Swift: `test/native/ios_campaign/control_v2_contract.swift` (iMac compile/run).
- Host validation: `python3 tool/validate_campaign_control_v2_contract.py`.

The first commit checks schema/codec/asset integrity and provides mandatory runtime
adapter interfaces. It is **not** a PASS of unimplemented B/native state transitions.
Runtime adapters must execute every applicable platform path, including explicit unsupported assertions, without skips once their platform is ready.
One contract owner changes schema/vectors across all three consumers together.
First vertical integration is root+both lanes, issue->stage->execute->consume->ACK,
lost reply, lost ACK and retired replay against the real Kotlin channel. Then move
all other callers; do not spend the entire implementation phase on separate fakes.

## Revision 4: authoritative lane sequence and platform paths

`status.lanes.{work,settle}` and `laneSnapshot(protocol,ledgerEpoch,processEpoch,
rootId,lane)` return `{acceptedThrough,nextSeq,headState,sequenceExhausted}`.
nextSeq is **acceptedThrough+1**, or null on Int64 exhaustion, not a producer's
intentOrdinal. A prepared head still occupies nextSeq; an accepted/pinned result
can block staging although nextSeq has advanced. Snapshot is observation, not a
sequence lease. Native admission is authoritative at stage time.

If the other producer wins after an observation, an originally unassigned intent
receives NotPreparedThisIntent **only with native issuer proof**, intentState=
unassigned and laneState. Re-query laneSnapshot (or status), keep the same ticket,
nonce/consumer/ordinal, and first-stage at the freshly observed nextSeq. Never
rewrite a previously assigned/unknown request. HeadOwnedByOtherIntent alone does
not prove mine was never assigned; resolve first. Neither caller locally increments
the shared lane cursor to recover from a collision. Scenarios 18 and 19 fix the
native seq1 / Dart ordinal1->seq2 trace and observation/stage race.

Each scenario now has `platforms.android` and `platforms.ios`. mode=runtime uses
common steps; overrides provide their own seed/steps. unsupported_assertions and
foreground_only_assertions are **executed assertions**, not exemption/skip tags.
Drivers select and merge the platform seed/path before executing, and never pass
expected projections into the implementation.

Scenarios 10/11 retain Android old WM claim behavior. iOS instead calls its real
repair path: a valid old pending delivery remains Pending, result ScheduleWait
with the fixed unsupportedReason, body/WM registrations0. Old Claimed is
ProcessGone-terminal or collected and old obsolete never runs; empty repair may
return Ready without implying background support. Scenario 15 on iOS asserts no
background launch/ticket/registration after demand+process death, preserves demand
and scheduled/done watermark0. The next supported foreground bootstrap/drain may
create a local durable delivery, but repair remains ScheduleWait; no WM/background
wake is fabricated and scheduled/done do not advance without supported execution.
This matches the existing Swift ledger's repairPendingDeliveries unsupported
policy; schema fixes that exact unsupportedReason too. Native actions test policy
at the actual Swift boundary, never by invoking a fictional iOS WorkManager.

## Revision 5: authoritative proof boundary

Normative PROOF-BOUNDARY.md and resource-observation-port.json define Android/iOS
issuer/consumer/operation registration, native business-body CAS and storage reads.
The 32 business mutations remain; auxiliary decideBusinessBody is a fixed monotonic
per-operation gate (no general execute/receipt bypass). sealResourceScope and
resourceSnapshot expose native scope fencing/observations. Their exact args/replies
are in schema. Total channel methods are now 15; observations include resourceSnapshot.

Allocation/fresh enter replies carry native operationId(UUID)/co2 capability. Local
op-N stays local. NotRun needs native bd2 suppression plus current ro2 operation
observation, not wire bools alone. closeRoot requires a current ro2 root observation;
caller closed/idle strings cannot retire storage/HTTP/native activity. The read-hook
facade on **both** Android/iOS belongs to (나), native consumers to (가)/(다).
The native body start/suppress latch belongs to the native ledger, while the actual
product body gateway/real Future join belongs to the private Dart broker. Missing
coverage is not an acceptable release solution. Golden 20–26 fix suppression/CAS,
forged/stale/foreign proof denial, normal-root collection and local op-N rejection.
finishPlan terminal consumption confirms planner release and skips finally release;
nonterminal release remains pinned through its own ACK.
