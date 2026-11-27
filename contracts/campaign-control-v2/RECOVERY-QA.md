# optlink-4.1 — normative QA correction

This correction implements Astra RV-DESIGN-OPTLINK-CONTROL-recovery-qa-astra in full.
D227/D228 stay selected. Business24/channel12/case60 stay [E9: +case61, see CREATION-SCOPE F7]; protocol2 and old core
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
  creationScopeId,dbUuid,phase(eligible_input/published),intakeReadSet,
  intakeRecordSha256. Final phase must be published (E8, D271: the PUBLISHED adoption
  record; activation and the first bind follow approval through the ordinary bootstrap).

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
only with every initial status absent (optlink-4.9: a D244 row reports nativeValidControlRow absent
and a D246 incarnation reports canonicalUuid absent, only under CREATION-SCOPE §5.1/§5.2). Missing/extra key,unknown version,any present/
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
strategy before any target creation. Android control uses `owner_locked_rename`.
Under the campaign owner lock and target OS lock, recheck the stage's recorded
device, inode, single link and hash, confirm the target is absent, and rename.
Recheck the target against the PLANNED stage and verify the stage name is gone,
fsync the common parent, then commit TARGET_DURABLE and PUBLISHED in order.
PLANNED with target only can resume when its exact inode and hash match.
TARGET_DURABLE requires the same verified target only. PUBLISHED requires its
original single-link inode. A missing durable target, foreign target, stage
alias or changed identity refuses without writing either name.
Retained personal publication uses `link_then_unlink` and the matrix below.
Gate and ALL COMMON OPEN journal checks prevent premature target open/SQL use:
main/runPersonal and other engines must not bypass this with ordinary open.

| Personal publication phase and aliases | Only permitted action |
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
[E9: full61 — case61 is the CREATION-SCOPE F7 restart, Android61 and14 iOS deferred IDs (46–53/55–59/61).]
[D315: case57 supplement case57-receipt-sources variants `external_receipt_only_restored` and
`old_prepared_backup_vs_activated` are 2.7.6 known defects — requirement and expected values unchanged,
counted separately from the PASS count, never PASS; see EXECUTORS.]
[E9-4d: case54 "typed_ui", `recoveringBeforeChecks`, `recoveredAfterBothCommits` name the typed recovery
state measured from the control reply (`recoveryReply.state`) on the actual host, not screen output;
`fakeRecoveryButtonCount` is a static count of direct recovery-path calls in `lib/screens`/`lib/widgets`.
Names and expected values unchanged; see EXECUTORS matrix 54.]

## optlink-4.2 Q1 — fixed coverage and aggregation (normative)

[INTAKE-COVERAGE.md](INTAKE-COVERAGE.md) contains the fixed14-key location table and
exhaustive67-subsource predicates/references/exclusions; intake-source-coverage.json
is its machine source, bound by schema.x-sourceEvidenceRules.coverage catalog SHA.
No source can be omitted because only current SQL tables/account/scope were checked.
All67 mandatory readers must actually complete. Missing/partial/unsupported reader,
unknown namespace,read failure or malformed input REJECTS; no absent default. Failure
status takes precedence, otherwise any actual use/obligation trace means present;
absent requires every mandatory child successfully neutral/absent. Key/counter or
attempt history excludes D228 but does NOT prove native was ever bound. Empty schema,
initial local_dataset/schema/prefs/default revision are not use history. A retained unsigned cursor/classification from actual shared
scan/capture IS positive attempt/history even without signature/event_bound/ACK. A revocation tombstone IS history even when
the normal current-use API returns none. Unknown is never absence.

Coverage revision1 supplements wire readSet version1: SAME14 fields, no new wire field.
Native reads original native namespace facts (including all sequence-* and alias/
issuance traces even if F0),not OWNER files; nativeIntake4 retains its namespace-only
meaning. activationTrace is the conservative native history/attempt aggregate for
all native control/recovery/attestation/shared-work remnants (E9: a complete CREATION-SCOPE F7
restart's lineage sits under no_backup/transfer-quarantine/<id>/ and is never a root remnant of
the new installation; the new-install rule is F7's freshGenesisAllowed). OWNER's own readings
and native snapshot merge conservatively. Source audits persist coverage revision,
catalog hash,actual reader IDs/statuses linked to the same immutable intake digest
before proof. Native detailed audit stays local; no SR_U2 vector/raw secret output.
A previous incomplete4.1 audit is not upgraded by default: re-audit only a provable
original input under the SAME intake; if unavailable remain Fault, never new intake.
Truth of actual OWNER reads remains original-source trust, not a new cryptographic
native proof. All consumers/native inventory must consume this same correction SHA.

Secure inspection uses raw key reads/enumeration in the configured app storage
namespace across ALL account/project scopes. ConsentHistory prefix,session/login/
callback/connection,attestation pending/upload cache and rejection/wait keys are all
required. Each v3 key is a SINGLE {scope,value} slot,NOT a map of scopes; a different
scope still counts. Normal load deletes scope-mismatch rows and recoverReadErrors
may discard failures,so they are forbidden during inspection. Raw two-slot reads
use private RecoveryFrozenSecureReadSet OUTSIDE SQL tx. Read failure=unreadable,
malformed=invalid→malformed/reject,pending request=NONEMPTY remoteUnknown. Neither
unsupported nor remoteUnknown is empty. Other secure namespaces must also be read;
that two-key hook is not the complete consent/session history audit.

Legacy outbox disposition/handoff/handoff_items/deferred_scan/history/resolution/
scan all matter. Supported empty schema and absent cursor are neutral. Actual retained scan/capture
cursor/classification is positive attempt/history, including unsigned rows without
event_bound/ACK; handoff/ACK/original proof also remains trace. No initialize/migration/index backfill or
normal cleanup occurs just to inspect. Raw all-scope v3 state includes qbatch,
superseded/quarantined original signed bodies,retired campaign signatures and orphan
ACK/receipt/tracking/completion refs. Unsupported retained format blocks, not F0.
F0 requires this COMPLETE SQL/reference+raw secure+counter integrity audit, not an
empty source_queue. Actual complete F0 needs no hypothetical original-key proof while
all other control-only authorities validate. A coherent NONEMPTY remoteUnknown may
proceed only through full retained-signature/key/source validation,never the F0 path.

**CONTROL Dart PRIVATE CONSUMER performs actual JWK signature verification.** UPLOAD
pure hook supplies serverKeyId(server UUID),sequenceScopeHash=v3Hash(session_id),
original signingBytes/P1363 signature/digest/refs. UPLOAD does not verify cryptography
and cannot assume native does it. The old synthetic-vector label sessionScopeHash
has this same hash domain; the production hook name is sequenceScopeHash. No UUID↔
fingerprint map is inferred. The two roles cannot delegate verification to each other.

Existing public JWK is current recovery/session only: unselected read0,ensureKey0,
actual certificate EC/P256 parameter+valid point check,SR_U2/external diagnostics0.
LOCAL recovered never means upload allowed; server rejection does not authorize
rewriting/re-signing the old frozen body or swapping its key_id. Q2/platform/executor/
key/domain/13 deferred rules accepted in4.1 remain unchanged.

Q1-source-coverage supplement requires per-subsource single positive(or rejecting
unsupported artifact),single raw read failure,and reader-removal mutation; actual retained
unsigned scan/capture cursors reject; empty-schema/absent-row controls are neutral. Asset reference
reducer tests completeness/aggregation,NOT production I/O. Runtime producers must
seed the actual cataloged table/meta/secure/native artifact and invoke the actual
reader;status/expect seed injection into native is forbidden. Removing a reader or
using a destructive/filtered loader must fail that real fixture. Missing production
coverage tests keep the group INCOMPLETE,not full60 PASS [E9: +case61, see CREATION-SCOPE F7].

### Fixed14 aggregate → actual required locations

| Read key | Actual required original locations (all old scopes included) |
|---|---|
| `canonicalUuid` | community.meta:db_incarnation |
| `personalAccountChangePhase` | personal.sync_meta:official_account_change_phase_v1; personal.sync_meta:official_account_restart_required |
| `personalAccountChangePending` | personal.sync_meta:official_account_change_pending; community.meta:official_account_change_shared_scope_v1 |
| `sharedJournal` | community.sql:source_journal; community.sql:outbox; community.sql:report_latest; community.sql:report_latest_staging; community.sql:detail_status; community.sql:upload_runs; community.sql:schedule_runs; community.sql:rebuild_jobs; community.sql:rebuild_items; community.sql:upload_control; community.sql:raw_backfill_items; community.sql:raw_backfill_supplements; community.sql:raw_body_blobs; community.v3_client_state:batch:*,qbatch:*,superseded:*,renewal:*,head:* including quarantined/retired signed campaign bodies;ALL scopes; community.v3_source_queue:all rows/scopes; community.v3_source_cursor:all scopes; community.sql:legacy_outbox_disposition;all old scopes; community.sql:legacy_outbox_handoff;all old scopes; community.sql:legacy_outbox_handoff_items;all old scopes; community.sql:legacy_outbox_deferred_scan;all old scopes; community.sql:legacy_outbox_scan;all old scopes; meta:raw_backfill,raw_backfill_retry,raw_login_manual,raw_login_pauses,offline_capture,ingest_status,raw_contract_scope,writer_reconnect_pending_v1,consent_catchup:*,ccm:*,v3_status:*,manifest_scope,fine_estimate_resend_*,rebuild_* |
| `sharedReceipt` | community.sql:legacy_outbox_history;all versions/scopes; community.sql:legacy_outbox_resolution;all versions/scopes; v3_client_state:ack:*,qack:*,late_ack:*,receipt:*,receipt_due:*,tracking:*,completion_ref:*;orphan references also included; community.meta:raw_receipt:*,deletion_pending:* |
| `sharedContext` | community.sql:context(all ids); secure:community_connection_v1 |
| `sharedAuthAuthority` | community.sql:auth_authority; community.sql:auth_transition_preparation |
| `sharedAccessEvidence` | secure:community_consent_history_v1:* (all accounts); secure:community_session_v1; secure:community_pending_login_v1; secure:community_consumed_callback_v1; secure:community_v3_attestation_pending;raw SINGLE {scope,value} slot per key;all namespaces; secure:community_v3_upload_session;raw SINGLE {scope,value} slot per key;all namespaces; secure:community_v3_session_wait_*;raw SINGLE {scope,value} slot per key;all namespaces; secure:community_v3_session_rejected_*;raw SINGLE {scope,value} slot per key;all namespaces; prefs:community_gate_cache_v1,community_processing_identity_v1,community_access_revision_v1,community_server_consent_lock,community_client_account_lock_v1,communityOwnerQuarantined;(D249) sharing_had_valid_consent_v1,setup_progress.last,setup_progress.done,setup_progress.rejected,attestation_issue_v3:*,v3_corr:*,diagnostics_last_attempt:*,diagnostics_retry:*,diagnostics_quota:*,diagnostics_health_pending:*,diagnostics_health_override:* (owner segment ≠ unbound); meta:access_explicit_denial_v1,access_denial_revision_v1,revoke_pending,work_generation,source_generation,sharing_capture_origin_v1; meta:progress_report.last,progress_report.maintenance,progress_report.result,client_notice |
| `exchangeHistory` | personal DB .exchange.json/.tmp,.exchange-good-*,.exchange-recovery*;owner account-change referenced recovery artifacts; community.meta:dataset_history,next_revision;personal sync_meta:pc_import_current:*,legacy_reset,change receipts/witnesses |
| `recoveryHistory` | community.sql:leases; supported old campaign_runs/attempts/attempt_items/attempt_source/campaign_reconcile_rec;old control-feature SQL/state; v3_client_state:ALL keys not assigned batch/head/ACK/receipt/tracking groups;all scopes; whole community SQL catalog/meta + secure community_* remaining keys (OWNER namespaces only) |
| `creatorReceipt` | OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; native control first-creation/publication/recovery lineage markers in native namespace |
| `activationTrace` | native control original family/quarantine manifests/.new/.bak/.complete/intake/recovery journal and stage histories; CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; native original activation/approved candidate/source approval lineage; AndroidKeyStore community_attestation_ec_v1(+supported app storage namespace aliases); noBackup/community_attestation/sequence-* ALL scopes + .bak/.new/.creation.json*/.unacknowledged-*; files/attestation_spike.{config.json,outbox.json,result.json,token,hash};prefs attestation_spike/work_id; community_native_work prefs definition:*/schema:*/result/task rows/diagnostics_last_engine;known community-task WorkManager registrations; work_logs/state.json(+bak/new),YYYY-MM-DD.jsonl:explicit sharing/attestation/task categories only; original control SQLite participant/permit/barrier/operation_receipt/request_head/request_stream/request_producer/intent/delivery/unit_retry/pending_outcome/evaluation_event BEFORE ProcessGone clearing; remaining original native control/attestation/shared-work namespaces; unknown files/aliases/unsupported remnants |
| `currentGenerationTrace` | CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; native original creator/recovery/candidate version/epoch intake markers |
| `nativeValidControlRow` | original control main+committed WAL supported row1(snapshot for iOS) |

## optlink-4.3 — exclusion6 narrowed (only change)

Supported empty schema and an absent cursor are neutral. A retained cursor/sweep/classification row produced by an actual shared scan/capture is positive attempt/history even without signature, event_bound or ACK. A specific initialization-only sentinel may be neutral only when its actual pre-use producer and exact immutable shape are documented; unknown provenance/format rejects. Lack of a bound reference does not prove lack of prior shared use.

The two former valid_unsigned_cursor_only→absent/allow fixtures are replaced by
actual_captureNext_cursor_only and actual_legacy_scan_cursor_only→present/reject.
Their seed shapes follow original producer cursor commits,not a shape-only virgin
claim. supported_empty_schema_cursor_absent→absent/allow remains explicit. No
pre-use initialization-only sentinel has been proven by current code.

## optlink-4.5 publication program/owner binding

CORRECTION-45.md is normative for private entry.programRef {recoveryId,sourceCheckId,
candidateEpoch}:native original authorization/ref is persisted before publish and
never replaced by rotating current IDs. Entry.epoch(Long) is independent of native
candidateEpoch(UUID);immutable original plan/entry mapping is checked. Null cannot
classify a control target as personal. Actual held proof from private storage factory,
checks before phase commits/after fsync and alias recheck under target lock required.
Personal needs original creator/op/receipt/target lock,not isAttached alone. Q2 phase
matrix and PUBLISHED identity-only semantics remain. No control wire definitions change.

## optlink-4.7 — OWNER3 rows / actual namespace correction

owner.creation uses raw meta.creation_receipt(v1 creator/operation/created_at);
control_creation_v1 has NO writer and any such row is unsupported/malformed,not
an alternate receipt. owner.activation/current_generation conservatively DUPLICATE
this same immutable original inventory;no independent activation/generation store.
Any retained supported receipt/publication lineage is present for all3,never proof
of native bound/fresh/activation. All mandatory raw reads must succeed and prove
actual absence before absent. Unlocated namespace/failed read never defaults absent.
Prefs native_config_generation stays configurationRevision,not receipt/native link.

Audited OWNER59077fb8:CommunityStore.open resolves supplied original path or
getDatabasesPath()/community.db(:191–193),checks `<target>.publish-journal`(:243).
PublicationJournal.read(:48–105) supports EXACT format1 fields format/op/stage/target/
dev/ino/hash/epoch/strategy/phase;phases PLANNED,TARGET_DURABLE,PUBLISHED. Writer
PublishNoReplace.kt:151–207 uses journal + `.tmp`;stage name is original record.stage,
NOT a guessed suffix. DatabaseStorage PublishEntry:57 defaults target suffix but
DatabaseBridge:249–269 accepts custom same-parent journal. Thus enumeration of custom
paths is NOT fixed by a suffix-only reader. Raw inspection MUST NOT call common open
which can resume publication,or mutation writer/loader. PUBLISHED is history even
when stage is legitimately absent;accepted Q2 published identity rules stay.

No concrete writer/path for planned no-backup creator scope/activation operation
journal,complete custom-journal registry or new format2 programRef is supplied by
this audited commit. Those mandatory portions are UNSUPPORTED/UNKNOWN until OWNER
fixes exact paths/shape/binding;do not invent names or return empty inventory. Live
PublishOwnerProof wrappers persist no history and do not prove complete enumeration.
Catalog ownerCreatorInventory47 is the exact shared mapping/unresolved list. Native
intake remains independent;no new writer or broad port is requested here.

## optlink-4.9 — D241 creation-scope precedence (scoped; engine4.8 independent)

CREATION-SCOPE.md is normative for §3.6 minimum implementation:reuse native install
ID via NEW strict read-existing;separate OWNER no-backup original write-ahead record
paired with SQL-v2 receipt/fixed publication journal;SQL+external ACTIVATED BEFORE
first native bind,original generation pinned,stale prepared rollback0. No second
creation-scope nonce,no fresh from receipt/install ID alone. This replaces4.7's
custom-journal/format2 unknown where OWNER14f1ff50 actually fixed PublishPaths and
format2. Retain old inventory audit as history only. The no-backup record basename
and native-source lease wiring are NOT fixed by that code and must remain unknown
until implementation. Current raw receipt/lineage remains present and blocks D228.

Historical no-writer source can be successfully absent ONLY when exact compiled
writer/version/current+legacy namespace inventory is fixed and actual reads all
succeed;not a public oldVersion bool or assumption. A/C restored receipt cannot be
stamped with newly minted ID;healthy ExistingVerified continues independently of
missing receipt. D228 actual legacy + all reads + no other traces only. New CS01–13
vertical artifact tests are separate from frozen60,not runtime PASS from fixtures. [E9: +case61, see CREATION-SCOPE F7]
