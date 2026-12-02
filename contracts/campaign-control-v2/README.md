> **Current: optlink-4.9.1 FROZEN, corrections E1–E9** (`x-reviewStatus` FROZEN_OPTLINK_4_9_1_TRANSFER_BOUNDARY_D247_D257_E9):
> E1 (after freeze): the CREATION-SCOPE §6 secure-storage readiness sentence now matches the D256 review P1 fix —
> "undecryptable" only on deterministic evidence, otherwise retry-only.
> E2: the user-chosen escape after a persisting not-established failure (re-checked at the moment of the choice; counter in noBackup), and the prefs classification of the F6/D256 call sites.
> E3: the staging-namespace secure-storage files classified symmetrically, and the escape counter's temporary file excluded.
> E4: the escape counter temporary named as app_file_storage writes it (`.file-storage-part`); its lock is an ordinary runtime lock.
> E5 (D268): legacy adoption of a pre-4.9 DB needs only all reads succeeding, zero shared trace (unchanged neutral rules), native never bound by its current state and no F6 transfer/unresolved/quarantine; the D244 fingerprint is no longer a separate acceptance proof (it still feeds only the native `nativeValidControlRow` reading).
> E6: the error enum gains `BootstrapRequired` — native's refusal of ordinary get/status while a never-bound or recovery-pending family waits for approval; not retried, the caller proceeds with recoverControl observe (native behavior since the recovery lane).
> E7 (D270): D228 approval evidence takes `legacyIntakeId` = `adoptionOperationId` (the adoption record's operation) and `creationScopeId` = the record's installation ID from the F2 adoption boundary.
> E8 (D271): the D228 adoption's final source phase is `published` (the PUBLISHED adoption record), not `activated`: native opens ordinary use only after that approval, and the ordinary bootstrap then activates the record and makes the first bind.
> E9 (D274/D303/D305): the user-confirmed sharing restart (CREATION-SCOPE §6 F7) — the only exit for a stopped shared state that phone records cannot recover: five proven target verdicts, zero automatic restarts, an OWNER no-backup confirmation record, a cold-start main() step (claim, then re-judge), one `userRestart` quarantine of the whole lineage, the pin exception to Q3, and app-internal OWNER-channel methods (four new methods) and evidence v3 `userRestart`/`communityRows`, whose envelope fixture is `packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json` (control wire unchanged). New case61; case50 step 2 is marked "no original exchange workflow on Android (D274)" with its expected values unchanged; case57's four receipt-sourced faults run on dart_native (supplement `case57-receipt-sources`), its nine faults and expected values unchanged. Cases 42/45/47/57 keep fresh 0 (no user confirmation).
> E9-2 (follow-up of E9, same review status): evidence v3 `communityRows` adds `creationReceipt` (value envelopes of every `meta.creation_receipt` row, judged by Dart); evidence v3 drops `cRowMismatch` and `personalAccountChange` — Dart computes the T2(b) C row and the T4 rows itself, the OWNER transfer reader supplies only `creationRecordFamily`. T2(b)/T4 meanings are unchanged. The C row (CREATION-SCOPE §6 T2(b)): no receipt → `absent`; a v1 receipt (E9-3), several receipt rows, a v2 receipt without a UUID installation ID, or a failed read of the receipt or the current ID → `unreadable`; current ID Present → receipt ID differs `present`, equal `absent` (the creation record is not read); current ID Absent → creation record family absent `present` (review RV-F6-CROW), record present → identity (`creationOperationId`, `dbUuid`, `logicalStore`, record vs receipt `installationId`) differs `present`, all equal `absent`, record unreadable/malformed, without an installation ID or only `.tmp`/`.bak` → `unreadable` (E9-4; phase/revision/activation are not compared). E9-3: case61 relink also expects the first upload accepted with the same device key fingerprint. The confirmation record gains `failedStarts` (nine keys; native never reads it): from the second failed start, or an unwritable count, the screen shows the D273 second message (`CommunityRestartRepeatedFailure`). Release tags v2.0.0–v2.7.5 write no `creation_receipt` (grep 0). E9-5: native never reads the confirmation record — OWNER `restartRequestPending(context)` judges its whole nine-key format (fixture `packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json`); new closed reasons `not_eligible`: `recovery_pending`, `archive_orphan`, `control_family_lost` (D320), `unreadable`: `quarantine_manifest_invalid`; OWNER `QuarantineManifest` states mapped; one restart, one native genesis through the OWNER genesis record (`started`/`consumed`, no stage publication), an interrupted genesis continues only under `started`; `completeUserRestart` = complete manifest whose genesis record is not `consumed`. E9-7: interrupted-genesis shapes = `android_metadata_only_business_tables_zero`, `zero_bytes`, `literal_catalog_tables_zero`; OWNER names from D274-O5 (`restartGenesisState`, `markRestartGenesisStarted`/`Consumed`, `restartGenesisTarget`, `genesis.json`); the pin uses `RecoveryFileIo.writeAtomicFrom` in `REPLACE` after an in-lock absence check (`REFUSE_EXISTING` needs a hard link, refused on real devices); no probe copy is left to move.
> D247 limits the F6 T2(a) DECISIVE set to non-transferable stores (noBackup, AndroidKeyStore); transferable
> native shared state (`community_native_work`, `attestation_spike`) joins the transferred shared family
> (CREATION-SCOPE §6, catalog `creationScope49.transferBoundary`). D248 also counts the shared catalog
> prefs keys carried by the transferred FlutterSharedPreferences as shared content (keys only; personal keys untouched).
> D249 classifies every app SharedPreferences key by full code scan (`prefs-key-classification.json`,
> `tool/prefs_key_inventory.py`) and reads the shared-use prefs traces in intake; D250 judges gate markers by VALUE
> (CREATION-SCOPE §5.0) so a never-linked setup-screen visit is not a trace; D251 does the same for the native
> work v2.7.5 app start registers, and classifies the user-action keys as shared. D252 also accepts a v2.7.5 user who
> consented but never linked or uploaded, strictly (CREATION-SCOPE §5.0). Everything else is optlink-4.9 as frozen at
> `b70174132653acf6f3789832ae2d5de5af207808`.
> [ENGINE-ORPHAN.md](ENGINE-ORPHAN.md) (Astra re-check 4) and [CREATION-SCOPE.md](CREATION-SCOPE.md)
> (design review re-check 4) are confirmed and normative together with the corrections below.

> **Current Q1 correction: optlink-4.3** — see [INTAKE-COVERAGE.md](INTAKE-COVERAGE.md)
> and RECOVERY-QA.md fixed coverage/aggregation section. Same14/version1 wire fields;
> required67 subsource reads,all scopes/raw secure slots/native key-counter inventory.
> Unsupported/read failure is never absent. CONTROL Dart consumer ACTUALLY verifies
> JWK signatures; UPLOAD supplies pure inputs. Accepted4.1 key/Q2/platform rules stay.

> **Current correction: optlink-4.1.** [RECOVERY-QA.md](RECOVERY-QA.md) is normative
> for required sourceEvidence/intakeReadSet, phase×alias publication, platform24/28,
> case29's split and all-affected-root checks, and exact frozen-key verification.
> Old3386e34d source notice without evidence is rejected; no implicit fallback.

# Frozen optlink-4.1 — current release profile

**D221 Android automatic cold recovery; D228 case59 first-binding exception; D227
iOS execution deferred. Business24 / channel12, old definitions/examples/cases1–45
unchanged. Android61 actual assignments; iOS47 actual +14 DEFERRED_IOS blockers (E9: case61).**
No pending user policy/default exists. schema.x-policyDecisions and golden.policyDecisions
are the same selected source. Implement the frozen inputs, not earlier draft choices.


This bundle supersedes the stopped campaign/proof contract. It reuses the existing
v2 channel, immutable requests, root/lane/producer identity, native sequence fencing,
consumer result handling and ACK. No new protocol version/server API/worker/crawler.
Schema/fixtures are implementation inputs, not a claim that the reduced runtime
already passes. Old feature tables may remain inert; they grant no normal authority.

## Kept and removed

Kept: 24 existing common mutations, observations status/processIncarnation plus
laneSnapshot, and the existing issue/stage/execute/resolve/cancel/consume/ACK framing
(11 retained channel methods including finishOwnedScope; recoverControl below adds
one lifecycle method, **12 total**). Original native resource UUIDs bind to the original consumer.
The four unused common safety helpers listed in x-unexpandedCommonHelpers are not
an excuse to invent new callers; dead wrappers are removed after the caller audit.
The native DB-incarnation/barrier safety checks themselves must not be weakened.

Removed: requestEvaluation, planner/plan/delivery/repair, recordUnitOutcome,
unitRetry and endUnitWithOutcome; campaign result/backoff/demand/scheduler state;
Native body CAS/NotRun RPC; co2/ro2/bd2 and all six-domain observation wire/ABI.
The old resource-observation-port files are deleted, not left as a missing-port
fallback. Native closeActualRoot remains internal. finishOwnedScope is a bounded original-
engine completion notice, not a public closeRoot RPC that trusts bool/closed strings. Native v1 mutation fallback0.

reserveUnit no longer has outcomeRequired. Product descriptors are gone; retained
common auth labels U-M2/U-C.local still name actual shared auth operations. They
are not campaign/challenge execution. Query responses no longer expose campaign
evaluation watermarks. No default zero or success replaces unknown data.

## Codec and request ownership

Canonical bytes: UTF-8 JSON, sorted ASCII field names, compact separators,
no Unicode normalization, exact decimal Int64 integers, no float/exponent. Keep
Unicode and '/', escape quote/backslash and standard control escapes; use lowercase
\\u00xx for other control characters. The existing codec golden is authoritative.

The existing ct2 intent ticket remains lane-bound to protocol, epochs, native root,
producer, intentOrdinal, intentNonce and consumerOwner. Test HMAC key is synthetic,
never a runtime fallback. The request digest is SHA256 of canonical
{ticketCore,seq,command}. No native resource/body/storage HMAC proof is introduced.
Original op-N is a Dart-local label; resource/permit/capability UUID is native-issued.

A native-issued ticket stays with one immutable intent. Identical payloads with
different nonces do not coalesce. Work/settle share one engine root, not one root
per client. status.lanes/laneSnapshot return authoritative acceptedThrough/nextSeq;
producer ordinal is not a shared lane sequence. Native NotPreparedThisIntent plus
unassigned proof permits re-observation and a **first** assignment of that same
intent. Assigned/unknown intent never gets another sequence. Gap/foreign/old-epoch
cannot execute. Execution/result/receipt/cursor commit together. Only a confirmed
rollback is accepted=false; ambiguous commit remains Fault/resolve.

Only the original consumer records reservation/start/suppress/cleanup obligations,
then consumes/ACKs. ACK is not body completion. ACK loss repeats ACK; no grant is
issued from replay. Native keeps a cursor when deleting the confirmed receipt.
All retained auth, protection and cleanup callers migrate to typed v2; the common
_call protocol1 path must not remain as a fallback.

## Actual end and bounded collection

The original private Dart gateway's single start/suppress latch is authoritative.
Native Running does not mean the product body ran. An owned never-started
reservation or prepared skip seals the original latch and joins actual preparation/
children, then uses the ordinary end/finishDriverWithoutPlan. There is no durable
campaign outcome or NotRun command. A started/uncertain body cannot be relabelled
unused. Native cannot independently detect a buggy original broker's false claim;
original-consumer/gateway race tests and existing admission checks are mandatory.

Related raw SQL/HTTP/file continuations and close finalizers stay with that owner's
actual Future/children/cleanup. A timeout wrapper, engine destroy, WM result or
finishWorkerAfterDbClose Void return does not prove end. Read only existing related
storage lease/close confirmation through a narrow adapter. Unrelated roots' HTTP,
independent shared connections and global I/O are not enrolled in a new framework.

Seal the original broker's starts/descendants and native attachment admission,
drain accepted callbacks/native effects, then verify references and delete within
the **same existing dispatcher/owner serial boundary**. New actual finalizer I/O
cannot sneak between final check and GC: register it before starting and join it,
or defer collection. Merely re-reading snapshot0 and deleting later is invalid.
Original manager state/owner version must be stable at closure; no public bool-only
bridge. Actual uncertainty keeps that obligation, not all normal roots forever.

ACK GC removes receipt/head; terminal resource GC requires Ended/Closed/Released,
no unresolved command/result/child/permit/barrier/cleanup reference. Fenced/InUse/
Revoking/Stale are live. Root/producer rows close only after irreversible admission
closure and real join; late callbacks cannot recreate that attachment. Pressure is
current per-operation row/slot/byte delta, never a latch. Keep 20k/16KiB and reserved
settle capacity. Completed count grows cursors, not retained rows or Dart owner maps.

## Sharing and removed work

FLOW SharingStatusService is the only selection source. Read local mayQueryServer
before status/root/intent/native bootstrap. Auth/consent-policy preparation after
the user's choice may use mayQueryServer plus original local owner/DB protection;
normal JSON/shared work and reservations require actual isSharingActive/current
immutable scope. Gating auth-preparation with isSharingActive reintroduces a cycle.
Conversely, allowing all normal withUnit using mayQueryServer is forbidden.
No caller-supplied purpose bool, per-component always-unknown service, or true cache
migration. priorConsentEvidence must be local-only. Recheck auth/DB revisions after
await; the bool does not replace an AuthTicket/SQL fence. Original cleanup remains
permitted even when sharing is denied, without fresh bootstrap/work grants.

Unselected native0 requires lazy attachment, old-task classification before native
get/logs, and personal secure reset separation (OWNER owns secure_storage_migration).
Native campaign/recovery tombstones acknowledge removed work without body/claim/
bootstrap/control rows/app success logs/retry. **All** old campaign tickets now
run0, even valid ones; the previous run-once rule is removed. Ordinary upload/personal
login/notification work stays. No global cancel or rewriting frozen campaign purpose.

## Fixtures, generation and verification

Shared native/Dart/Swift drivers read the same golden-transitions.json. Common
transport cases now use enterOrCoalesceDriver -> Coalesced against a real busy
other root, not evaluation. The adapter receives action/args, never expect. Faults
roll back actual storage; counters come from real state. Unsupported fixture actions
are reported NOT_IMPLEMENTED, never a runtime PASS.

The auth/write soak is 11,112 cycles x 9 mutations = 100,008 controls, with actual
SQL commits11,112. Native transport-only kernel proof and real Dart public-writer
integration are reported separately. Reusing a former evaluation100k does not pass
this soak. Normal1000 roots must leave engineRoots0 on both supported platforms.
Generated Dart schema is deterministic; run tool/generate_control_v2_schema.py
and --check. Consumers with an existing generated file regenerate it after merging
this commit rather than resolving its derived contents by hand.

Validation: tool/validate_campaign_control_v2_contract.py checks all refs/wire
examples/codec/generated parity and negative retired-method examples. Asset tests
are not runtime PASS. Platform owners update old method-count assertions to24
and retired-work expectations to0. No broad observation port is a release fallback.
See PROOF-BOUNDARY.md (narrow source/lifecycle trust) and NORMAL-WRITER.md (§8 API).

## Original completion source / executor addendum (optlink-2)

OWNED-COMPLETION.md fixes the missing production link. Native ready/status issue the
same per-engine memory session; the original private Dart collector joins actual
owned work plus confirmed related manager closes, then finishOwnedScope (one added
v2 lifecycle method, mutation count24 unchanged) binds that completion to the actual
native attachment. Native seals/drains/checks terminal state/refs and caches one
result. Existing community_work.finish only accepts matching typed completion before
worker outcome/engine teardown; unused control makes no v2/get/attach call. No bool/
void-close proof, native body CAS, HMAC resource proof or broad observer returns.

The Android F7 extension is defined in [SHARING-RESTART-HISTORY-V4.md](SHARING-RESTART-HISTORY-V4.md).

Every scenario now declares executor/executionOwner and caseId. EXECUTORS.md lists
all original23 assignments and new lifecycle24–29. Run and report **only the role's
complete assignment**. Dart owns actual Dart/native integration, with Kotlin host
support requested via the orchestrator; native-only cannot fake SharingStatusService,
NormalProductAuthority or Dart gateway decisions with scalar seeds. iOS variants
execute supported engine/policy assertions, not WorkManager. The common Dart driver
requires an explicit executor and checks complete assigned-case execution.

## Barrier/DB integrity correction (optlink-3, normative)

This revision implements Astra RV-DESIGN-OPTLINK-CONTROL-barrier-corrupt §§2–5.
The exact rules are in PROOF-BOUNDARY and OWNED-COMPLETION below; they override
any earlier shorthand that all Released rows are collectible or all grants must
wait for auth recovery. Public wire stays **24 mutations / 11 channel methods**.
No barrier ID response extension, new RPC, timer, scheduler or proof ABI is added.
Origin/actual release confirmation are native storage properties, not caller proof.
`dbResetObserved` is now required from retained original DB-observing scope adapters;
its former unexpanded-helper classification no longer excuses a missing caller.

### Bootstrap provenance: existing wire is sufficient, with stricter source

Every bootstrap (ordinary, migrated, after a failed open, or recovery-only) uses
one original open/verify adapter, with the same strict provenance rules. Native
boundDbUuid=null is **never** evidence of a fresh installation. The adapter reads
actual canonical DB incarnation, local installation/creation evidence, auth phase/
pending operation, existing DB exchange/recovery target and normal frozen request/
sequence/receipt consistency under existing storage ownership. Control status or a
parseable candidate ledger cannot supply this evidence. Missing/ambiguous provenance
is unknown, not fresh. A positively proven first creation may create UUID once;
an existing installation with missing incarnation creates UUID0 and fails closed.
This also applies to a perfectly healthy control file with a missing bound value.

The private source API is `inspectBootstrapProvenance` in the original DB open/
verify adapter, returning sealed local FreshCreation / ExistingVerified /
RecoveryRequired / Unknown evidence bound to the original storage lease, DB and
installation/exchange revision. These are local typed states, **not wire fields**
or caller booleans. OWNER supplies only existing creation/exchange inspection;
CONTROL Dart owns this adapter and use. Evidence is checked again after awaits and
a crash re-enters the same verification, never a cached success. `bootstrapDbVerified`
is sent only from the original capability after actual supported DB verification.
No native independently-reading-Dart-heap claim is made.

The existing bootstrap/read and original protected pending-recovery admissions
remain available under their actual capability/permit/drain checks. They do not
authorize normal upload or a new account intent. Normal work stays0 until canonical
validation AND required original auth pending recovery finish. Existing auth fence/
immutable scope checks in the private gateway enforce that distinction: do not add
a public purpose bool or blanket native admission bypass. Only db_reset protected
recovery may pass an InProgress DB fence, with the existing original target/drain/
permit rules; community_prepare/personal_destructive and normal reserve/enter/write
remain denied by that fence. No recovery may wait for isSharingActive or for the
normal-work admission that it is itself restoring. mayQueryServer is still required.

### Required corruption safety; automatic recovery decision is separate

Unselected phones access/bootstrap/control-file0, even if a corrupt control file
exists. Selected-phone control Fault must not become a global personal login/
collection/notification failure. Preserve the original file family, checked backup/
manifest and pending facts. No open-family move, hot reset, unknown fresh ledger,
new incarnation/sequence, fabricated auth Stable or upload ACK (E9: the CREATION-SCOPE F7
restart is none of these — it moves a closed family under the cold owner only after the user's
confirmation, and opens a new ledger only after a complete quarantine). Unknown reset target,
community/auth damage and unsupported schema remain explained Fault with bytes intact.
Protected destructive/related account work is not permitted without its protection.
Source/close/rename/fsync/manifest failure must preserve uncertainty and original data.
An old receipt/process death does not prove a shared HTTP was never received.

D221 requires verified control-only Android cold recovery in this release. Its
exact lifecycle and selected policies are below. Cases42/45 retain their original
unprovable-continuity/failure preservation assertions; success is tested separately.
Unknown/corrupt states remain fail-closed except the narrowly selected D228 case59
and the user-confirmed restart of CREATION-SCOPE F7 (E9, case61).

Cases30–45 specify the correction. They are executable transition inputs, not runtime
results; missing adapters report NOT_IMPLEMENTED. Each platform executes A/B/C and
its own actual durable/process tests. Dart owns actual DB/gateway/native integration.
See EXECUTORS for assignments and action evidence, including seven required mutations.

## D221 original-source cold recovery (frozen)

One added `recoverControl` lifecycle on the existing v2 channel handles observe,
inspectSequence, sourceVerified and pendingResolved. It is receipt-less recovery
state, not a general work grant. observe returns the actual memory session before
status could Fault; source steps bind native-issued recovery/check/challenge/candidate
IDs and a private original-source RecoveryProgram. No public fresh/verified bool.
Native independently checks OS owner/inode/archive/candidate/phase/queues/refs; it
cannot inspect Dart heap/all SQL. Actual original validators/leases are mandatory.

Control-only requires supported original continuity from a coherent main+committed
WAL snapshot AND independent current D/install/auth pending/exchange/frozen/key/counter
checks. Entire control metadata loss is not fixed by parsing another DB. Preserve
unknown obligations and bytes, never create a target/UUID/key/sequence/ACK default.
Read-only UPLOAD validators are extracted from original semantics, not normal loaders
that migrate/discard/move cursors. Read-existing-key identity never calls ensureKey;
sequence inspection never increments. No native ledger→attestation lock inversion.

Only a new OS-process exclusive owner before ordinary ledger publication may recover.
Preserve original family/manifest; planned durably records stage name/epoch/archive
before create; rebuild only exact unpublished partial stage, not damaged published
candidate. Native candidate stamp then matching approved journal commit precede normal
gate open. Applied source notice caches exact checkId/full payload/result/next IDs;
reply loss replays the result, a new process revalidates current source. Original auth/
reset pending operation/target/frozen body stay unchanged; HTTP may already be received.

R1 all actual CommunityStore.open creators (including main/runPersonal before choice)
use ONE OWNER creator. Unselected local personal-coordinator creation provenance is
allowed; control/recovery source/native-control/206/shared-work journal0. Original
write-ahead creation intent precedes stage; completed schema with same-tx D/meta receipt
is closed/checkpointed and no-clobber published. Existing open/attached/migration never
mints retroactive FreshCreation. SQL activation→external no-backup activation→first
native binding is monotone. Intact never-bound candidate resumes between activation
and binding. Backup/imported meta or stale prepared journal alone never proves fresh.

Stable authority A and existing frozen references F are verified from a consistent
snapshot plus short final check. Personal unsigned draft/witness append P continues
(D212/D220); total DB hash/next_revision/sourceStamp change alone cannot restart or
block personal collection. Existing F mutation/new sign remain blocked. SQL tx closes
before native await. Actual related source ownership/lease remains valid at approval.

RecoveryProgram restricts methods, original parent/resource, permit kind, operation,
target, generation AND consumer. Read-only preparation units cannot beginWrite;
auth_pending uses original community_prepare only under reset Ready; InProgress runs
supported original db_reset first, never community_prepare or bootstrap clearing a
target. Missing original workflow is unsupported_source. Same consumer is not a bypass.

## D228 case59 — selected, limited precedence exception

This paragraph overrides generic ambiguous-legacy-never-fresh language **only here**.
Allow first binding for pre-creator-version legacy intake with no creation receipt,
no valid control row (0B/literal catalog0/business-table0/control row0/supported partial
schema) and ALL required sources readable with NO positive old-use trace: canonical
UUID, personal account-change phase/pending, shared journal/receipt/context/auth/access,
exchange/recovery history. A trace routes to existing verification/recovery/Fault.
Unreadable/malformed is not absence. (optlink-4.9) D244 (CREATION-SCOPE §5/§5.1) is the only
exception to the valid-control-row exclusion, and D246 (§5.2) the only exception to the canonical
UUID trace; both use this same evidence kind. Valid control row, any current-generation or
activation/receipt trace, corrupt/mismatched current receipt, or unknown origin after
a current creator attempt excludes the exception. Receipt absence alone does not
reclassify a current creation: original intake/lineage is checked under the owner.

Record source as LegacyEmptyException, not proven FreshCreation. Preserve originals,
initialize first binding once, persist `legacy_empty_exception_D228` in recovery and
candidate lineage. Old unknown obligations are NOT declared restored: user accepted
the uncertainty. Local SR_U2 fixed policy event stages admitted/approved/blocked contain
only closed event/stage/policy/origin/outcome/reason enums, no account/token/number/UUID/
path/content/hash. No implicit 206 diagnostics. Existing normal D works without receipt.

## D227 iOS B — selected execution/release profile

iOS46–53/55–59/61 are14 exact DEFERRED_IOS, NOT_IMPLEMENTED and iOS release blockers (E9: +61).
They are not PASS/skips/NOT_APPLICABLE. Android PASS is never copied. iOS54 now runs
healthy→idle, corrupt→deferred/deferred_ios, unselected→control0/personal success;
non-observe recovery actions reject Unsupported before candidate/approval. Its DTO/
plugin and simulator SDK/module compile tests are required now. Case60 and original45
remain actual assignments. iOS counts24 native/3 Dart/20 integration=47 executed plus14
deferred; iOS release must reject outstanding blockers. No new scheduler/Integrity.

The existing iOS store already fsyncs stage then renames: owner-only/empty/partial
UNPUBLISHED stage resumes ordinary first creation; canonical0B/partial is corruption
and remains preserved Fault/deferred. Do not claim Android's initial-create regression
also exists on iOS. This profile defers corrupted-store reconstruction, not normal
safe first creation. See EXECUTORS for exact case owners and build evidence.

The implementation assignment report is DESIGN-OPTLINK-CONTROL-barrier-fix-assignments.md:
OWNER creator/strict source; UPLOAD pure read validation; CONTROL Dart source/program/
DTO/runner; Kotlin native storage/key read; FLOW factory/UI; iOS minimal DTO/build now
and14 (E9: +61) execution obligations before iOS release. First vertical path is unselected
personal creation→later choice plus creation crash, then control-only46 and pending.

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

## optlink-4.4 original unassigned cancellation

[UNASSIGNED-CANCEL.md](UNASSIGNED-CANCEL.md) extends ONLY cancelUnaccepted args:
old {handle} unchanged,new {ticket,unassignedPhase:cancel|ack}. Native-known unassigned
only:atomic ordinal retirement/current clear plus bounded unACKed cancellation pin;
same endpoint ack after original consumer registers cancellation clears pin,then
real collector join/finish may close. No sequence/business result/grant/new endpoint.
Native stopAdmission(deadline/onStopped) may precede alive Dart cleanup;ordinary work
stage stays closed. Assigned/result-won uses original handle cleanup/consume/ACK.
Reply loss retries exact ticket/phase;unknown is not local success. Business24/channel12,
original60/key/coverage unchanged. Swift lifetime cleanup is actual,not D227-deferred. [E9: +case61, see CREATION-SCOPE F7]

## optlink-4.5 original terminal cleanup confirmation

Participant AND permit auto Ended/Closed from stop/expiry is not original cleanup
confirmation. Allocation ACK never permits early resource GC. Retain row until actual
original authenticated end/finish→Ended or applicable abandon/actualTxnEnd/closeProtected
→Closed confirmation in execute tx,then original receipt/cleanup refs clear via ACK.
Native-only originalEndConfirmed/originalCloseConfirmed,false/unknown until that event.
Foreign is not successful cleanup. ProcessGone/reset fence and L1 remain separate.
See CORRECTION-45.md item4 and mandatory supplement;wire definitions/case60 unchanged. [E9: +case61, see CREATION-SCOPE F7]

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

## optlink-4.9 engine loss holding the original bootstrap

[ENGINE-ORPHAN.md](ENGINE-ORPHAN.md) is normative. Detach seals admission only; native
BootstrapIoOwner (ReservedNoIo/ActiveIo/IoDrained) binds the capability to the actual
storage lease admitted BEFORE first I/O (optional `controlBootstrap` on existing storage
dbConnect/dbBorrow, first admit proven on the same engine's BinaryMessenger identity).
Native DetachedBootstrapDrained CAS-removes it after real release; B continues in the same
process/epochs and waits through ONE wake-only lifecycle method awaitBootstrapAvailability
(channel 12→13, business24/case60 unchanged [E9: +case61, see CREATION-SCOPE F7]; control wire0 was never the goal). Source-lost
root disposition needs positive bootstrap coverage (rows0 is not sufficient); L1 closes
under it with D240's optional signed ticket `purpose:"bootstrap"` (narrows stage to the
three bootstrap methods; absent=UNKNOWN; old signed bytes unchanged). The waiter carries a
gateway waiterId; a lost reply re-observes the same retained outcome. D221 sources bind
every phase's owner by controlRecoverySource=sourceCheckId before its first I/O (R1 table).
