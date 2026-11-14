# optlink-4.1 — normative QA correction

This correction implements Astra RV-DESIGN-OPTLINK-CONTROL-recovery-qa-astra in full.
D227/D228 stay selected. Business24/channel12/case60 stay; protocol2 and old core
wire definitions/examples/case1–45 stay unchanged. Extra execution supplements are
mandatory evidence, not additional numbered cases or runtime PASS from assets.
Consumers of3386e34d must update together: source notice without the new required
sourceEvidence is Invalid, never an implicit old-format acceptance.

## Q1 — sourceEvidence and original intake

Both sourceVerified and pendingResolved require strict sourceEvidence:
- verified_control_only: kind. Native requires its supported original continuity.
- original_creation: kind,creationOperationId,creationScopeId,dbUuid,phase
  (published/activated). Final phase must be activated.
- legacy_empty_exception_D228: kind,legacyIntakeId,adoptionOperationId,
  creationScopeId,dbUuid,phase(eligible_input/activated),intakeReadSet,
  intakeRecordSha256. Final phase must be activated.

D must equal program.dbUuid. Identity kind/op/scope/intake/D is pinned from first
application. Phase advances only with the next issued checkId; fixed checkId replay
must have identical entire payload including evidence. Changed evidence with the
same checkId is rejected. Native replies derive origin from accepted evidence plus
native facts, not program.kind/sourceRevision UUID/receipt absence guesses.

OWNER actually reads its no-backup creation/intake/SQL evidence. CONTROL private source
runs the real strict validators and constructs the private proof. There is no new
native OWNER-journal reader, generic file observation port or cryptographic proof.
Native independently checks its actual session/check/challenge/candidate/OS owner/
original inventory/resource chain/replay; it cannot inspect Dart heap or prove every
private-source claim. Fake checked callbacks must fail actual-source mutation tests.

intakeReadSet is version1, exact14 keys (schema.x-sourceEvidenceRules.readKeys):
canonicalUuid,personalAccountChangePhase,personalAccountChangePending,sharedJournal,
sharedReceipt,sharedContext,sharedAuthAuthority,sharedAccessEvidence,exchangeHistory,
recoveryHistory,creatorReceipt,activationTrace,currentGenerationTrace,nativeValidControlRow.
The statuses mean POSITIVE EXISTING-USE EVIDENCE, not mere file existence:
present / absent(successfully read and no trace) / unreadable / malformed.
Local failed records may hold failed statuses; an approval notice is schema-valid
only with every initial status absent. Missing/extra key,unknown version,any present/
unreadable/malformed gives native approval0. Native cross-checks fields it can see
against its ORIGINAL intake snapshot before its own candidate/adoption side effects.
It does not pretend it reread every OWNER source independently. observe returns
nativeIntake(version1/fixed nativeValidControlRow,creatorReceipt,activationTrace,
currentGenerationTrace) from that immutable native snapshot; null means inspection
not ready and cannot be guessed absent. Source combines OWNER/native observations
conservatively(any positive/read failure blocks), and never invents native facts.
This is native-owned intake metadata, not an OWNER file-reading port.

Persist the original intake identity and initial read vector BEFORE sourceVerified
in the actual local intake journal. The digest is SHA256 of canonical control JSON:
{formatVersion:1,recoveryId,candidateEpoch,legacyIntakeId,adoptionOperationId,
 creationScopeId,dbUuid,intakeReadSet}. Phase/checkId/sourceRevision are excluded:
this is the immutable INITIAL record, not current approval. Native recomputes that
wire digest and pins it plus the record/vector to its RecoveryJournal/candidate
lineage and original native inventory. A digest match proves identity consistency,
not that the source performed I/O. Source must actually durably store it first.

pendingResolved repeats that same initial vector/identity/digest unchanged. Its
actual current source validation allows only the SAME adoption's expected D/receipt/
activation transitions and R4 safe unsigned-personal P appends outside A/F. Do not
require all current values absent after creating D/receipt/activation, and do not
rewrite initial reads to disguise an unexpected positive trace or source replacement.
A new OS process validates the actual retained original intake and expected current
transition, never invents a new intake after a timeout. Missing/corrupt intake is Fault.
Same checkId+same evidence replays original result/next IDs even after challenge moved.

D229 diagnostics: detailed vector/op/scope/record hash belongs ONLY in authoritative
local intake/recovery journals. SR_U2 uses closed policy/origin/stage/outcome/reason
and, if needed, fixed source/status enums. No UUID/path/hash/account/report content/
free JSON/capability/token/nonce/sessionId. A failed read gives private proof0 and a
redacted blocked reason; normal gate remains closed if no approval notice arrives.

## Q2 — journaled no-clobber publication

OWNER alone implements packages/app_file_storage NativeStorage.publishNoReplace and
Dart DatabaseStorage bridge with actual ownership registry/held-owner validation.
Kotlin consumes typed entry and its actual phase writer; no duplicate coordinator
syscall/replace fallback. Its callback writes only its original journal and does
not re-enter ledger/session. Community creator uses its original owner/journal.

Exact same-filesystem regular stage is complete, checkpointed, flushed, actually
closed before publication. Planned records op/stage/target/dev/inode/hash/epoch/
strategy before any target creation. Strategy=link_then_unlink. link creates the
no-clobber target; the whole link/unlink is NOT atomic rename. Target parent fsync
then checked durable target_durable COMMIT precedes stage unlink. Stage parent fsync
then published COMMIT completes. Distinct parents each receive required fsync.
Gate and ALL COMMON OPEN journal checks prevent premature target open/SQL use:
main/runPersonal and other engines must not bypass this with ordinary open.

| durable phase x actual aliases | Only permitted action |
|---|---|
| planned before target_durable + stage only | Verify original op/stage identity/hash/close then link retry. Incomplete unpublished stage only through proven original create recovery. |
| planned/target_durable publication in progress + exact two-name pair | Verify same dev/inode,original op,expected content,only expected aliases;target-dir fsync;commit target_durable;unlink ONLY original stage;stage-dir fsync;commit published. |
| verified target_durable/published + target only | Confirm original target/op and required fsync;confirm published. After ordinary published use, do not reject legitimate changes by old stage hash. |
| planned only + target only | NO inferred completion. Only checked interrupted-journal recovery restoring ACTUAL original target_durable commit may enter prior row;otherwise Conflict/Fault, no delete/recreate. |
| target_durable/published + stage only | Durable target lost/inconsistent;NO re-publication. Preserve/reject. |
| different inode/op,unexpected alias/corruption,both absent | NO choose/overwrite/delete. Only proven planned-before-stage may return to that original creation procedure. |

Both names after already published is not an in-progress pair by default. Same
contents after restore is not the same inode/install/op. EEXIST without exact same-op
proof is conflict; EXDEV/EPERM/unsupported never replace/copy/delete. Owner/path loss
halts. Actual close/lease rules stay; link is not a SQLite-close substitute.

S1 generic hard-link protections remain: sr_storage.c checked_stat(:262),check_leaf
(:407),sr_unlink(:425) reject multiple links. Do NOT relax them globally or call
generic unlink/rename to process the temporary nlink2 pair. Only the NEW ORIGINAL-OWNER
publication primitive recognizes exact expected aliases while that phase is in
progress. After stage unlink, normal target returns to existing single-link rules.
Actual handle/worker close, no-follow roots and existing lease semantics stay unchanged.

## Platform and ownership constraints (Astra §3)

App minSdk24 (flutter.minSdkVersion) differs from control support28. Common personal
creator/bridge can run on24–27; it must not use the control28 guard or raise minSdk.
Os.link API21 availability is not actual FS support proof. Internal same-filesystem
regular files,SELinux/permissions,actual fsync/support need device tests: NOT_RUN here.
Host/Robolectric fake syscalls cannot claim device support. Unsupported preserves
source and returns explicit storage error, never replacement/copy fallback.

Before new-create side effects, choose actual platform capability/backend. iOS/host
existing open must not suddenly throw MissingPluginException because a new helper
was called unconditionally. Actual read-only pending-journal inspection is still
mandatory: no missing plugin => guessed no journal. Implement a platform capability
shim/old existing-open adapter that really establishes no pending publication; if
publication is needed without backend, return typed unsupported before mutation.
App-supported first creation must have its real backend/tests before shipping.
D227 defers iOS automatic CONTROL recovery, not basic common creator correctness.

## Execution split and affected-root scope (Astra §4)

Top-level executionSupplements and schema.x-stepExecutorSupplements override only
case29 STEP executor, not the original object or expected negative. Dart runs1–4 and
sealed API local deny/cache check with NEW native completion call0/rootRecreated0.
Native sends actual sourceA packet via sessionB and checks CompletionMismatch/root0.
No copied case25 PASS. COMPLETE29 requires BOTH evidence sets for this contract and
the pinned Dart/native source+native-host fingerprints; one missing => INCOMPLETE.
Raw MethodChannel/test-public proof bypass is not public Dart integration evidence.

Internal release inspects ALL affected participants/roots, including other roots'
actual related or not-proven-unrelated native effects/pending/callbacks. Creating-root
only is insufficient. Android's conservative all-root wait is safe; exclusion needs
actual refs/performed state/admission proof, not method name status (expire/attach
may mutate). Native pending0 never substitutes for Fenced Dart Future actual join.
iOS other-root repair and34/60/29 native evidence are REQUIRED NOW, NOT among D227's
13 deferred recovery cases. They do not resurrect iOS auto recovery or make Android
recovery depend on complete Swift automatic implementation.

## Existing key identity and frozen signature binding

existingKeyId is LOWERCASE SHA256(UTF8(canonicalV3(existingPublicKeyJwk))), the exact
handshake key_fingerprint domain. It is NOT SPKI SHA and NOT body.key_id. The latter
is IssuedUploadSession's SERVER UUID. Never compare the UUID directly to either
native fingerprint, invent a past UUID→fingerprint map, or replace frozen key_id.
Native sends existingPublicKeyJwk (strict EC/P-256 x/y) along with that fingerprint,
from its actual READ-EXISTING certificate; validate actual EC P-256 parameters,
not merely256-bit field size. No key()/ensureKey/alias creation.
Key absent gives null key+fingerprint; unreadable is failure, not absent.

CONTROL private source consumes UPLOAD pure FrozenSignatureInput:serverKeyId,
sessionScopeHash=v3Hash(session_id),sequence/maxSequence,immutable body/signature/
request digest+row refs. It ACTUALLY verifies every retained F signature with the
native-existing public JWK, ECDSA P-256/SHA256. Current key is not presumed original:
successful verification proves the retained bytes match that public key. Native
key fingerprint is rechecked stable outside ledger lock before final approval.

Exact bytes are production signingBytes('POST','/community-ingest-v3',body): remove
signature;in each event.raw remove BODY ONLY;canonicalize the framed method/route/body
as community-canonical-v3 UTF-8. raw body size and SHA256 are checked INDEPENDENTLY,
because raw.body is excluded from the signature bytes. request digest is SHA256 of
those same signing bytes. Strict unpadded base64url signature is64-byte P1363 r||s,
0<r,s<P256.n; verify via ECSignature or strict DER conversion, not DER-decoding P1363
or hashing the digest twice. Full existing upload structural/scope validation also
applies. Session hash must be the original session's canonical-v3 hash; counter must
be present and>=max retained frozen sequence,never lowered/incremented.

Absent/unreadable/rotated key,invalid signature/fingerprint/raw/digest/scope/counter
=>approval0 and preserve original frozen/pending bytes. No key generation,ensureKey,
nextSequence,sign,POST,network or retry with another/current assumed key. Empty actual
F inventory needs no fabricated original-key proof. This verifies LOCAL signing-key
continuity, not current server authorization,UUID registry mapping or receipt outcome.
Existing handshake checks server UUID/fingerprint at issue time but clears pending;
the stored response does not supply a permanent historical mapping. No new server API.

frozen-key-vectors.json is synthetic signing-domain interoperability evidence, not a
full server-authorized envelope/recovery source or runtime key fallback. Python and
Dart assets verify real ECDSA,canonical bytes and the UUID/JWK/SPKI distinction;
production keystore/source/crash tests remain required. Public keys/fingerprints/
signatures are identifying and NEVER SR_U2 fields.

## Required supplement gates (Astra §5)

The eight supplements bind Q1 per-source missing/present/unreadable/malformed,
wrong record digest/native intake,original replay/own-adoption transition;Q2 every
link/fsync/target_durable/unlink/published cut+phase x aliases,owner/restore/two-open/
actual-close failure and generic nlink guard mutation;platform24/iOS/host capability;
case29 both executors;34/60 cross-root effects;iOS nondeferred repair;and frozen actual
signature verification with no generation/signing/network side effect. Asset PASS is
NOT runtime PASS. Missing mandatory supplement => affected case/group incomplete,
not silently full60 PASS. Android/iOS root-case counts and13 deferred IDs stay unchanged.
