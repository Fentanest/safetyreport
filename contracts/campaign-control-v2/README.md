# Retained control v2 — Optional Link contract

This bundle supersedes the stopped campaign/proof contract. It reuses the existing
v2 channel, immutable requests, root/lane/producer identity, native sequence fencing,
consumer result handling and ACK. No new protocol version/server API/worker/crawler.
Schema/fixtures are implementation inputs, not a claim that the reduced runtime
already passes. Old feature tables may remain inert; they grant no normal authority.

## Kept and removed

Kept: 24 existing common mutations, observations status/processIncarnation plus
laneSnapshot, and the existing issue/stage/execute/resolve/cancel/consume/ACK framing
(11 channel methods, including the owned lifecycle notice). Original native resource UUIDs bind to the original consumer.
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
are not B runtime PASS. Platform owners update old method-count assertions to24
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
new incarnation/sequence, fabricated auth Stable or upload ACK. Unknown reset target,
community/auth damage and unsupported schema remain explained Fault with bytes intact.
Protected destructive/related account work is not permitted without its protection.
Source/close/rename/fsync/manifest failure must preserve uncertainty and original data.
An old receipt/process death does not prove a shared HTTP was never received.

**USER DECISION PENDING — NOT IMPLEMENTED:** full automatic cold-start reconstruction
of a verifiably control-only corrupt store. Do not enable Android's corrupt-open→
unvalidated-fresh behavior or promise restart fixes sharing. Until a decision,
corrupt stores remain preserved Fault; individual safe, already supported checked
backup recovery is not a new automatic reconstruction license. The required safety
cases pass by explained Fault with preservation; no case requires implementing this
optional reconstruction. A future approved design must prove real ProcessGone +
exclusive ownership + every independent authority/target/frozen request, use Recovering,
allow original recovery-only admission, and test each durable crash cut. Unknown
obligations stay blocked. A restart is a possible recovery entry, never evidence of
completed recovery. Do not show a recovery action that has no real implementation.

Cases30–45 specify the correction. They are executable transition inputs, not runtime
results; missing adapters report NOT_IMPLEMENTED. Each platform executes A/B/C and
its own actual durable/process tests. Dart owns actual DB/gateway/native integration.
See EXECUTORS for assignments and action evidence, including seven required mutations.
