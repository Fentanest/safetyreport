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
The five unused common safety helpers listed in x-unexpandedCommonHelpers are not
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
