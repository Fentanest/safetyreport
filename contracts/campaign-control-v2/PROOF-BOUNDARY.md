# Native proof boundary — normative revision 5

This file and resource-observation-port.json close the operation/body/storage
interface. There is no product path that trusts a closeRoot caller's six strings
or NotRun's bools as physical I/O completion. Missing bridge is an implementation
blocker, not permission to report all roots idle or to ship permanent CleanupOnly.

## Operation identity and producer/consumer

The native resource allocation transaction assigns operationId, an immutable
UUID, and operationCapability (co2 token). operationId may equal that allocation's
resource/capability UUID so registration stays in the existing resource row.
The registry binds epoch/root/generation/producer/consumerOwner/resource/kind and
parentOperationId. Results of beginBootstrap, enterOrCoalesceDriver, reserveUnit,
beginWrite and beginProtected include the pair. Native claim registers the same
binding before an engine starts. consumeRequest confirms that exact pair against
the issued allocation/enter result; it cannot register arbitrary UUIDs/owners.

Dart's existing op-N is **only a local label**. OperationRecord gains nativeOperationId
and nativeOperationCapability, populated from the native result, never generated
by converting op-N to UUID. Proof encoders require the native fields. Requests
for one owned resource reuse its original consumerOwner across work/settle.
A parent cannot synthesize a child's proof; semantic outcome application has its
separate persisted-lineage authority. Missing/foreign/GC'd operation never causes
registration or resource creation on lookup.

A native-created claimed driver is explicitly delegable to this attachment's
Dart consumer. The **first fresh enterUnit transaction**, never an observer/replay,
performs native-only bindClaimConsumer once and returns the native operation pair.
Raw claim knowledge is not reservation ownership. The native Worker keeps only its
original retained lifetime finalizer authority, not a second business-start grant.
The finalizer can end actual owned resources after its original completion proof;
it cannot re-enter or mint a fresh Dart consumer. iOS old ticket claim is unsupported.

co2 MAC claims: protocol, ledgerEpoch, processEpoch, rootId, generation,
producer, consumerOwner, operationId, resourceId, kind. It is a native process-key
capability spanning the resource's permitted work/settle operations; intent tickets
remain lane-bound. bd2 additionally binds lane, decision, decisionNonce and revision.
ro2 additionally binds scopeKind/operationId, scopeRevision and domainDigest.
All tokens use the ct2 canonical/base64url/HMAC codec with their own domain prefix.
No keys/capabilities go to diagnostics. Invalid owner binding is never repaired by
looking up an arbitrary UUID or returning somebody else's result.

## Native business-body CAS; preparation is different

Dart keeps the actual product-body latch in PreparedAuthUnit immediately before
UnitAuthSession.run's business body call, separate from the existing unit/native
admission latch. Native stores a **second, authoritative decision latch** in the
operation row: neverStarted -> started OR suppressed. It never infers this from
native Running/InUse/unit grant.

New auxiliary channel method decideBusinessBody receives operation pair,
consumerOwner, decisionNonce, lane and decision=start|suppress. start uses work,
suppress uses settle. The original operation owns at most one immutable start
attempt and one suppress attempt. This is a monotonic per-operation CAS, not a
new general RPC/receipt escape: it allocates no participant/permit/delivery or
operation_receipt, and its fixed winner nonce/revision/result is reserved in the
operation row. Repeats do not grow history. Same nonce changed payload is Invalid.

The first start CAS returns BodyStarted/grant=true/replayed=false. The original
Dart body gateway also wins its own start CAS before invoking the body. A replay
is grant=false; other start attempts are AlreadyStarted. A winning suppression
returns BodySuppressed/grant=false plus bd2 receipt; starts then return
AlreadySuppressed/grant=false. If start wins, suppress returns AlreadyStarted and
NotRun is rejected, even if a caller sends businessBodyLatch=suppressed.
Native serializes both decisions with end/revoke/root closure. A receipt does not
mean the business body physically ran: a lost start reply runs no body and must
retain Unknown/outcome duty when suppression cannot be proved, not invent NotRun
or issue another start. Running/prepared alone remains eligible for suppression.

For NotRun the native verifier requires: exact original operation/consumer,
current native latch=suppressed, matching bd2 suppression receipt, a sealed and
currently valid **operation-scope ro2 observation receipt**, and the private Dart
broker's actual preparation/children join proof. Wire booleans are redundant
assertions that must agree; they are insufficient by themselves. A pending
preparation activity or failed native storage close denies proof. A child-body
start/cancel race never produces both a body grant and NotRun. unused reservation
uses the same suppression and observation path. Backoff mutations are zero.

## What is trusted, and what native verifies

| Evidence | Authority / trust boundary |
|---|---|
| Pure Dart Future/child ownership, local start/suppress CAS, captured auth generation | Trusted only from the library-private broker/gateway and original authenticated producer/consumer. Native cannot inspect the Dart heap. These attest orchestration semantics, not physical storage/HTTP completion. |
| Native operation registration, native decision latch, permit/participant state, queue/repair and root generation | Native ledger/retained lifetime owns and checks them independently. Caller fields cannot register/overwrite these states. |
| Personal/community connections, leases, borrowed activity, pending close, private-file/raw-worker activity | app_file_storage manager read hooks are authoritative. Campaign counter, _db=null, close wrapper return or engine.destroy are not evidence. |
| HTTP underlying Future/response stream/cancel | The actual managed HTTP owner (a separate private scope facade) registers before raw I/O and completes its native activity token only after the underlying Future/stream/cancel settles. Native does not claim to independently inspect a Dart socket; it independently retains/verifies that **owner's** activity token, coverage, revision and admission fence. closeRoot caller has no completion capability. A timeout wrapper/client.close alone cannot retire it. |
| Inbox callback/claim | Native inbox owner + actual fetch/save scope. Item ACK and control ACK are separate. WorkManager result is no evidence. |

Observation-owner capabilities are issued by the native plugin/manager attachment,
not by a producer asking to mark itself closed. Completion capabilities belong to
the actual resource facade/host, never the campaign closeRoot DTO. The facade's
private raw-Future wrapper must register before invocation, including synchronous
reentry, and run endActivity only in the actual underlying completion/confirmed
cancel path. Coverage of every physical entry is a required bridge/integration
test. No public endActivity(domain,count=0) or caller-supplied aggregate counts.

## Scope seal/snapshot and verification API

sealResourceScope(identity, scope, brokerDisposition) first fences new activity in
root or operation scope and gives a native generation/scopeRevision. The broker
can attest actual_futures_settled or never_started, but this never clears activities.
Scope=operation requires the native operation capability. root uses the original
attachment; no new roots may be opened from a request's arbitrary rootId.

resourceSnapshot(identity,scope) asks the authoritative registry/read hooks for all
six domain observations (source, coverage, state, revision, activeActivities,
ownedConnections, borrowedActivities, pendingClose). Only a covered sealed scope
with no applicable outstanding effect can receive ro2 nativeObservationReceipt.
Shared DB handles may stay open in their **independent manager owner**, but this
scope must have released its own connections/borrowed activities and all future
access to the sealed scope is denied. A failed/unacknowledged close is unknown/failed,
never a root ownership transfer or an implicit lease release.

Manager read hooks run outside ledger transactions. Owners enroll before acquiring
physical resources. Seal denies new enrollment; while active/pendingClose !=0 no
ready receipt is issued. Snapshot gathers owner revisions without lock inversion.
Final end/close uses the registry's sealed-generation/revision guard and a short
ledger transaction, not manager calls under a SQLite lock. Owner callbacks must
never call ledger while holding storage-manager/registry locks. A changed revision
is ProofStale and requires a new observation, not an assumed zero.

endUnitWithOutcome NotRun and closeRoot re-verify the receipt MAC/scope/generation/
revision and current authoritative registry under that guard. Caller domain strings
must agree but grant no authority. Syntactically valid forged/no-authority receipts
are ProofUnavailable, other-consumer capability is IntentOwnerMismatch, stale
receipt is ProofStale, started decision used for NotRun is BodyDecisionConflict.
Missing required fields fail schema Invalid before this semantic verification.

## Platform implementations and ownership

**(나) Dart/storage owner** implements the new facade/bridge and read-only hooks on
both platforms; **(가) Kotlin and (다) Swift consume** the port. This avoids two
agents editing app_file_storage. Files/API are in resource-observation-port.json.
Android public facade is com.fentanest.app_file_storage.ControlResourceObservationPort:
bindRoot/bindOperation/beginActivity/endActivity/seal/snapshot/verifyCurrent.
Read hooks expose DatabaseBridge.holders(owner), coordinator reservations/borrow,
PrivateFiles/ManagedFiles activity and raw-worker completion as summaries; no paths,
lease secrets or changed release semantics. Kotlin can inject a denied/missing-port
implementation during compilation only; it is not an acceptable release backend.

On iOS the same owner adds ControlResourceObservationPort.h/.m with
sr_control_resource_observe / sr_control_resource_seal and the shared scope functions,
reading S1's live leases/borrow/connection ownership, Darwin actual worker exit/
completion and private-file activities. Swift consumes those functions and verifies
its native body latch/capabilities. This adds local observation, not scheduling or
background wake. Unsupported inbox/background features are neverOpened **only when
the native policy forbids their activity**, never because a caller omitted a counter.
Supported storage/HTTP still requires real observation coverage.

Before first operation grants, bindRoot verifies required observation coverage is
ready. Registration must precede actual storage/HTTP starts at the entry, not be
added after an error. Absent/uninstrumented activities yield not_ready/unknown and
block new grants; existing uncertain resources stay CleanupOnly until actual owner
confirmation or ProcessGone. Such a build is incomplete, not a normal permanent
wait solution. With complete ports, normal owner completions yield new ro2 receipts,
terminal resources/root GC, and **1000 supported normal roots must leave 0 engine
roots/unresolved normal roots**, on Android and iOS. The fixed native owners remain
bounded. Observed unfinished I/O is legitimate safe waiting, not silently reclaimed.
