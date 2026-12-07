# optlink-4.9 — creation scope minimum implementation (D241; 4.9.1 D247–D252)

This is the scoped replacement for auto-recovery design §3.6/4.7's unresolved
creator inventory. No second creation-scope-v1 nonce. Three requirements remain:
existing installation identity+original no-backup creation write-ahead+monotone
activation. A receipt being present only denies D228;it does not prove fresh creation.
No product implementation or physical namespace completion is claimed by this asset.

## 1. Audited facts and exact namespaces

OWNER14f1ff50e4eac4b60182518d7433e685493e916d:
- CommunityStore.open resolves original supplied path or getDatabasesPath()/community.db.
  community_creation.dart:94–109 currently writes SQL meta.creation_receipt v1 with [E9-4: true at this
  audit commit only — an unreleased build; no release tag v2.0.0–v2.7.5 writes creation_receipt, and the
  current genesis writes v2]
  creator/operation/created_at. operation is a descriptive label,NOT a UUID operation.
- database_storage.dart:129–142 PublishPaths fixes journalFor(T)=T.publish-journal,
  journalTmpFor(T)=T.publish-journal.tmp,stageFor(T)=T.publish-stage,lockFor(T)=
  T.publish-lock. No caller-chosen sibling journal. Inventory ALL these original
  managed target paths,including retained legacy forms/remnants. Strict original
  path identity,not string matching alone,binds them to the same logical store.
- PublishNoReplace.kt:184–266 writes format2 (reads1/2). Base fields format/op/stage/
  target/dev/ino/hash/epoch/strategy/phase,plus REQUIRED programRef in2 (null only
  positively original personal publication). programRef contains recoveryId,the
  ORIGINAL sourceCheckId,candidateEpoch;not rotated checkId. PLANNED/TARGET_DURABLE/
  PUBLISHED remain publication phases,not activation phases. Entry epoch:Long is
  independent of native generation UUID. Existing original proof+alias/fsync rules stay.

Kotlin audited HEAD is pinned in catalog.creationScope49.nativeAudit.commit:
NativeInstallation.kt:10–20 uses noBackupFilesDir/community_install.id under
community_install.lock. Raw supported legacy value is UUID UTF8;id() allocates when
absent and MUST NOT be used for inspection. NativeStorage.kt:89–104 uses checked
state installation role. CheckedAtomicState.read can repair/rename/acknowledge;
it is NOT the strict read-existing implementation.
FirstCreationEvidence.kt supports marker .creation.json/.new/.bak and
.unacknowledged-* for installation/sequence,format_version1,writer checked-return-v1,
role/file/operation_id/phase(preparing|publish_started). These attest native file
creation only,NOT SQL DB provenance,HTTP outcome or source activation. Keep them.

## 2. Native strict read-existing / creation boundary

Native owner provides private typed InstallationIdentityPort.inspectExisting()
(proposed port,not an existing RPC): Present(canonical UUID,original identity
snapshot),Absent(complete supported namespace read),Unreadable,UnsupportedOrConflict.
Read original base,AtomicFile .bak/.new,creation marker family and unacknowledged
remnants without generating UUID/ensure/id(),promoting/quarantining/deleting/repairing
files or changing witness phases. Authenticate original managed storage/lock scope.
A transient OS lock is synchronization,not a new identity or completion proof.
Ambiguous/partial/replaced/symlink/unsupported/corrupt evidence rejects;never choose
an older plausible UUID to hide unreadable current state. Supported intact historical
UUID without a marker may be Present;absence of the later marker alone is not failure.

(F1, optlink-4.9 correction) Existing allocators (AttestationRuntime.kt:208,
NativeWorkLogStore.kt:46, the creator) may allocate under community_install.lock.
Allocation or presence of an ID is never provenance and is neutral for D228/B (catalog
exclusion). Inspection never allocates. Provenance = the OWNER record + SQL-v2 written
at genesis with the ID Present at that time; any receipt/record whose installationId ≠
the strictly-read current ID is Fresh0, regardless of when the current ID was minted.
Present ID is reused. Identity initialization/repair needed for an independently
verified old installation is not a fresh-creation shortcut. Original install creation
crash recovery follows its checked native evidence only.
(F2, R2) D228 order: strict intake reads (the install read is recorded in the read
vector) → at the original adoption boundary, under community_install.lock, the
installation ID is allocated if absent and reused if present, whoever allocated it
(F1: work logs/attestation may have minted it at any time) → persist the immutable
intake record whose creationScopeId is that ID → first sourceVerified. A crash between
the boundary and intake persist re-reads the same Present ID and reuses it; neither
its presence nor who minted it is prior-install history or provenance. This is not inspection-time creation or permission to stamp
a current/restored receipt. Preserve LegacyEmptyException origin rather than
relabeling it FreshCreation.

The read port is supplied by native installation owner to OWNER's private creator/
inspection adapter;no caller strings/verified bool. Native storage cannot depend
back on community_attestation:wire the private implementation at plugin composition.
OWNER exposes a private actual-source record/snapshot,not installation data as public
proof. CONTROL trusts original source checks within this binding;it does not claim
to inspect Dart heap. Install UUID/digest/DB identity never go to SR_U2/external logs.

## 3. Chosen storage: separate OWNER no-backup creation record v1

ONE record slot per original managed logical DB in an OWNER-only child namespace
under Android context.noBackupFilesDir. The exact fixed relative basename/resolver
and temporary/backup suffixes are NOT in audited code:OWNER MUST FIX them before
runtime approval. No arbitrary caller path,per-retry new filename,per-op escape or
empty-list default. A private resolver returns fixed record family+original target
mapping. No new installation nonce. Record absence is not proven before that physical
namespace/version inventory is fixed and fully read. Slot retains activated/history
through successor operations;cannot start a new op by ignoring its previous record.
(F10) A successor op may start a new PREPARED on an existing slot only under a
native-authorized recovery plan (programRef) or a verified B; prior op history is
retained (remainingGates: successor-op admission).

Choose this SEPARATE record rather than extend/move the existing publication journal:
its checked original target-sibling format2 cannot represent pre-open intent or
activation,and is not a no-backup root. Relocating it would change fixed common-open/
no-clobber semantics. Keep that original journal as publication evidence;pair it
with the no-backup record. The new record is genesis/activation provenance only,
not a duplicate control ledger/session/outbox/recovery plan.

Proposed supported storage format1 (implementation,not existing writer):
- formatVersion=1,original native installationId(UUID),creationOperationId(UUID),
  logicalStore identity+original canonical managed target/stage paths,dbUuid(UUID),
  creator/operation labels;native-generated stable operation ID is NOT operation label.
- preOpenInventory commitment:original actual target/stage/journal/record absence
  and supported source inventory/version under original lock. No public fresh bool.
- monotone recordRevision,phase PREPARED→SQL_PREPARED→PUBLISHED→ACTIVATING→ACTIVATED;
  managed stage/target dev:ino(or platform identity) once created,publication op,
  independent publicationEpoch and exact journal binding;no full target hash for
  later provenance after legitimate personal appends.
- activation binding null before ACTIVATING. (F4) Persisted activation binding =
  native candidateEpoch/ledgerEpoch UUID (+recoveryId and original
  publication-authorizing sourceCheckId for recovery) + creationOperationId + D.
  Capability, sessionId, current checkId and BootstrapIoOwner are per-attempt admission
  leases, NEVER persisted in the record. After process death or 4.8
  DetachedBootstrapDrained, a new capability/check for the SAME candidate continues the
  SAME record forward; it never rewrites the binding.
  This is NOT OWNER Long epoch or guessed integer generation. Original native
  coordinator fixes/validates the binding from its actual held plan or original
  healthy never-bound ledger. No synthetic candidate ID from Dart.
- exact record serialization/check/physical-file transition rules must be fixed
  by OWNER with its namespace. Unknown/extra/unsupported/partial forms reject;
  highest retained activation cannot roll back by selecting a prepared backup.

SQL meta.creation_receipt NEW writes version2:retain descriptive creator/operation/
created_at and add creationOperationId,installationId,dbUuid,logicalStore,phase and
activation binding/monotone revision. Exact matching field parser belongs to OWNER;
no account/token/report body. UUID D and receipt commit in SAME original genesis
SQL transaction. Existing v1 is preserved/read as history;never silently attach v2
or external record on ordinary open/import/migration. Meta JSON format changes,
not a new SQLite table/schema migration or change to control wire $defs.

Original creator checks absent target and all supported remnants under actual target
OS lock BEFORE open can create it. Persist/fsync PREPARED no-backup record+directory
BEFORE first managed stage/database file or schema. Use original fixed stage and
original op/D;write SQL genesis in that stage,join actual SQL/children,then checked
same-op no-clobber publish to original target. Existing live file is never adopted
as first creation just because receipt is absent. Actual first-open path must be
refactored:current direct open/_migrate is not proof this sequence is implemented.
A pre-publication crash never permits overwriting unknown bytes or a different op.
No orphan/timeout deletion. File identity/SQL D+op and original record must agree.
Every creator/import/publish must honor the same persistent record under target
lock:PREPARED reserves the original fixed stage exclusively across restart. The
only allowed unrecorded-inode continuation is that reserved stage with supported
empty/header/no-genesis SQL or matching same-op SQL-v2 genesis;an importer/other
creator cannot write it while PREPARED exists. Verify actual bytes/SQLite state and
record identity forward before further mutation;foreign/unsupported content rejects.
This exact invariant,not a remembered Future or caller boolean,closes create-file
then crash before file-identity-recording. OWNER must prove every writer covers it.

## 4. Activation and first native binding

All common creation callers include main/runPersonal BEFORE sharing selection.
They may record local creation provenance/install-file identity through personal
storage adapter;unselected control ledger/bootstrap/recoverControl/206/shared journal
issuance remain0. This does not use NativeInstallation.id() for inspecting an old DB.
Do not gate personal creator storage bridge by Android control API28 (app min24).

Only after actual selection,CONTROL obtains original native candidate/never-bound
continuity,while ordinary sharing grants remain0. Under OWNER original target/source
guard,pin ACTIVATING with that exact native binding BEFORE SQL phase changes;no
ownership/IO admission depends on the ordinary sharing gate it is preparing.
Commit SQL receipt.phase=activated then persist/fsync/read-back external ACTIVATED;
only AFTER BOTH agree may native first bootstrapDbVerified bind D or recovery final
approval/pendingResolved accept activated (E8, D271: for a D228 adoption the recovery final approval
takes the PUBLISHED adoption record instead; its activation and first bind follow that approval through the
ordinary bootstrap above). Public sourceEvidence phase is a summary,
NOT authority to bypass the actual original record. creationScopeId in existing
original_creation/D228 evidence = the existing installation UUID;no second nonce.

CONTROL native holds original authenticated source/activation lease,read outside
ledger lock through OWNER port,then checks same lease/epoch/capability/D in its
original execute transaction before first binding. Freeze original source enrollment/
record updates across this final check/commit;release afterward. No ledger lock→
blocking storage IO inversion. An immutable private verified binding is produced
only by the actual OWNER record/guard adapter,not caller bool/string/DTO. Existing
wire capability/D/session identifies the operation;native consults private original
lease. No new public proof RPC is needed. Lease/native consumption API wiring is
an explicit implementation gate,not a claim the current code already provides it.
The source/activation lease IS the 4.8 §3.2 bound record lease (controlBootstrap or
controlRecoverySource) of the same candidate; the freeze is a gate-leaf state checked
at storage admission (storage lock→gate), never a storage lock taken under the ledger
lock. Engine loss while frozen follows 4.8 §3.3/§4/§7 (seal→drain→same candidate
continues per F4).

ACTIVATED is sticky. Losing approval response or candidate after activation does NOT
permit prepare/reissue/change D/op. Re-enter with same record/native binding and
reobserve original result. Native bound D/newer generation blocks fresh resume.
If original candidate/continuity is lost/corrupt,go to verified control recovery or
Fault;do not assert never-bound. Receipt absence alone never blocks independently
valid control/UUID/source continuation (ExistingVerified).

## 5. Crash / restore decisions

| Cut/input | Required observation and continuation |
|---|---|
| Before durable PREPARED | No file creation permitted yet. Read complete actual inventory again;never infer from a missing pending Future. |
| PREPARED,stage absent or first create interrupted (zero/header/schema0) | Same install/op,D,exclusive originally-empty fixed stage and full original inventory are required. Original creator may continue same genesis only when no foreign/prior content exists. If stage identity was not yet recorded,only original registered exclusive creation protocol can establish its origin;otherwise Unknown,not adopt arbitrary file. OWNER must test this interval,no permanent first-create regression. |
| SQL genesis commit before SQL_PREPARED/external update | Strict-read same SQL v2 op/install/D+managed stage identity under original guard;reconcile same record forward. Unknown/foreign/partial non-genesis content preserved/rejected. |
| Publication PLANNED/TARGET_DURABLE/PUBLISHED crash | Existing Q2 exact alias/phase/identity rules;same op/entry epoch/programRef. Do not rerun as new creation. A damaged published candidate is not an unpublished partial stage. |
| ACTIVATING before SQL activated | Same native binding+record resumes original SQL step. Other target/generation/logical store/candidate/op owner (not engine/capability) rejects. |
| SQL activated before external ACTIVATED | Never roll SQL back. Original ACTIVATING record+same candidate/SQL identity proves intended forward step;persist original external activation. If either side unknown,grant0. |
| External ACTIVATED before first native bind | Both sources/native original never-bound candidate match→same first binding. Candidate lost/newer bound→verified recovery/Fault,never prepared. |
| Native bind commit,response lost | Reobserve same original native operation/result;do not mint scope/op,D or set phase backward. |
| A: SQL receipt-only backup restored on same phone | Missing original external pair/install/file/op identity→Fresh0. New install ID or recreated record cannot stamp it local. (F5) ExistingVerified only when the native ledger is ALREADY bound to this exact D/incarnation (continuity). A never-bound ledger never makes a v2-receipt DB without its local paired record ExistingVerified; its first binding requires §4's local record path. Otherwise verified recovery/Fault. |
| C: other-phone DB or external receipt copied | Installation identity+managed target/file/op mismatch→Fresh0. Even SQL/external copied together must not replace local install identity or be auto-enrolled. |
| B: actual app-data deletion/reinstall,new DB | (F6/T-b) Files quarantined by T3 with a manifest are not retained history; T3's own new genesis is a separate route and is not judged by this row. Only genuinely new full namespace+no retained secure/exchange/history allows original creator to allocate/reuse current install ID and NEW genesis record. Restored SQL is A/C,not B. No recommendation to clear user data. OS/keychain survival needs real-device check. |
| Legacy v1/no receipt, native ledger ALREADY bound to this exact D/incarnation (R1) | ExistingVerified without backfilling creation provenance. v1 present blocks D228,fresh proof absent. A healthy but never-bound control row is NOT this row. (4.9.1, S20 measured) A v2.7.5 first start whose bootstrap succeeded leaves a Ready, bound row whose bound D equals community.db `meta.db_incarnation`, even with no login and no link: **bound ≠ linked/uploaded**. Those users take THIS row; D244/D246 cover only rows that v2.7.5's bootstrap did not bind. (D257, R9-1) A bound row whose user signed in with Kakao and consented but never linked stays on this row; nothing classifies it at runtime — with no stored connection its first link runs through the actual flow, and no connection is inferred from the binding. |
| Actual legacy D228 input | Only original legacy identity+ALL required reads success+no other history/current receipt/artifact. No current-v2/record loss,unreadable or restored receipt waiver. Keep original intake before own adoption changes. |
| (F3, R1) Pre-4.9 DB (no receipt, no OWNER record), EMPTY control file (D228 input), first selection | Via D228 adoption (or existing verification/recovery when any trace exists). The adoption creates the FIRST record slot for that logical store with origin=legacy_empty_exception, creationOperationId=adoptionOperationId, bound to the intake digest instead of preOpenInventory, then ACTIVATING→SQL v2 adoption receipt(phase activated)→external ACTIVATED→first bind. This is not FreshCreation and not a retroactive creation receipt; ordinary open/migration still attaches nothing. |
| (R1, D244) Pre-4.9 DB (no receipt, no OWNER record), VALID never-bound control row left by v2.7.5 app start, first selection | ACCEPTED as D228 adoption input ONLY when ALL of (E5, D268 — replaces the earlier fingerprint-proof conditions): (1) every required intake read succeeds; (2) zero shared trace: the OWNER 10 keys and native 4 keys under their UNCHANGED catalog neutral rules, with no unexplained residue other than that row itself; (3) native reports the ledger never bound from its CURRENT state (no `boundDbUuid`, no `bootstrapVerified`, no `resetTargetUuid`, `barrierGeneration=0`): before adoption approval native refuses ordinary use of such a family and reports the retained plan through recoverControl observe, and that native answer is the observation; "no record" alone is never inferred as never-bound; (4) F6 reports no transfer, no unresolved transfer evidence and no quarantine in progress (the original managed family on this device). No separate fingerprint proof is required: the §5.1 `legacyRowFingerprint` and status `legacyRow` are not acceptance preconditions. The fingerprint still feeds only the unchanged native `nativeValidControlRow` reading (catalog `native.control_valid_row` neutral rule; native measures it at the first current open), so a row that rule does not make neutral stays a trace under (2). Then adoption runs ON the original row (never deleted or overwritten): first record slot (origin per (D1) below) → ACTIVATING → SQL v2 adoption receipt (phase activated) → external ACTIVATED → first bind (ordinary bootstrap on this ledger). Any judgment failure, read failure, current binding, or any single trace rejects (default 0). (D1) For an accepted row the intake reports `nativeValidControlRow=absent` (catalog `native.control_valid_row` D244 neutral rule) and the source notice uses the existing kind `legacy_empty_exception_D228` — wire unchanged; the D244 distinction lives only in the OWNER record origin (E5: the label follows native's own control-family observation — `legacy_never_bound_row_D244` when native reports a legacy row, i.e. status `legacyRow=v275_never_bound` or, before approval, the observe plan at `awaiting_source` with origin `legacy_empty_exception_D228`; `legacy_empty_exception` for an empty control file (plan origin `none`); D246 when an incarnation is kept. The label never changes the judgment). |
| (D246) Same as the D244 row, but v2.7.5's bootstrap already wrote `meta.db_incarnation` before failing | ACCEPTED under §5.2 only (E5, D268: the four D244-row conditions above; no fingerprint proof required); the incarnation is then reported `canonicalUuid=absent` (catalog `sql.uuid` D246 neutral rule) and is never taken as an existing binding; adoption keeps that incarnation as D (no new UUID). Same wire kind; OWNER record origin `legacy_never_bound_incarnation_D246`. Any other trace or origin doubt rejects. |
| (R1) DB with a v1 receipt (test builds only; v2.7.5 has no receipt writer) | Not D228. Existing verification/recovery only; otherwise Fault. |

### Android D370 — readable sharing history on the original DB

When the current, verified Kakao member is the existing personal DB owner,
a supported original never-bound Android source may contain sharing history.
The current native binding/phase, creation identity, original-D comparison, F6,
pending account-change checks and mandatory read failures remain decisive. R1
same-D binding stays on its original path. Neither a stored grant nor a server
connection is minted by adoption; the sharing flow uses the server's current
consent.

The Android D370 source uses intakeReadSet version 2 with the actual successful
OWNER/native statuses, not an all-absent substitution. Both personal transition
keys must be absent. The immutable OWNER record format 2 carries the hashed raw
intake used for that decision. Replays use that record with its original op/D.
Version 1 continues to accept only its historical all-absent approval.

### Android D370 alias recovery

The original native pin remains at `native_origin_audit_v1.json`. Format 1
pins retain their bytes and continue to supply ordinary observations. A new
installation writes format 2 with the original audit, reader revision and the
producer work-log read from the same capture. The Android producer call reads
that frozen producer projection for the verified OWNER path.

The D419 live first-bind path can open an unbound control ledger when the
original alias pin qualifies against the current read set, or the original
producer read resolves a retained work-log gap and every producer source is
readable. This path requires an absent control family and lineage and no
completed user restart. The existing OWNER proof and first-bind checks still
apply. A completed user restart uses its own genesis permission.

The separate `android_d370_alias_recheck_v1` source uses the writer catalog
fixture in `d370-alias-origin-pins.json`. Every historically malformed source
must be a supported alias candidate with a currently validated artifact in its
own OS role. The separate evaluation reports each candidate as present. Both
the original native reads and the evaluation are bound to the sealed receipt.
Native obtains the F6 startup observation and the active engine's ownership
leases from their original channels.

The proposal is read-only. Seal reads the native evidence again under the same
authority and persists one bounded receipt before the OWNER creates its slot.
The OWNER's `legacy-adoption-intake-v3` envelope includes the receipt digest.
Recovery approval compares the durable receipt against the actual PUBLISHED
slot. The first native bind checks the ACTIVATED slot and the exact sealed op
and D. A replay reuses the sealed op/D and rechecks current installation,
DB identities, F6 and OWNER authority. This source and its calls are Android
only. The catalog used to project the original audit retains its digest.

### 5.0 D250 — gate markers are judged by VALUE (applies to D228, D244 and D246 trace reads)

A v2.7.5 user who only reached the required-setup screen (no Kakao login, no consent, no link) gets
gate markers that say "sharing was never used". By value, ONLY these are neutral (catalog
`creationScope49.intakeValueRules`, every value cited from v2.7.5 code):
- prefs `community_gate_cache_v1` = JSON with exactly {state, owner, last_success_at, verified_at},
  state ∈ {mode_unselected, kakao_required, demo_mode}, owner null, last_success_at null, verified_at an integer;
- community.db meta `access_explicit_denial_v1` = `kakao_required`, with its pair `access_denial_revision_v1` =
  a decimal integer ≥ 1, and prefs `community_access_revision_v1` = the same decimal integer;
- community.db `context` = the single id=1 row, state inactive, every identity column NULL (contributor_fingerprint,
  connection_id, writer_epoch, dataset_key, consent_grant_id, policy_version, consent_text_sha256, source_app,
  source_mode, verified_at), inactive_reason ∈ {mode_unselected, demo_mode, gate:kakao_required}.
  (Q1) No context row is a TRACE, never absent/neutral: v2.7.5 consent-revoke `complete` deletes the row
  (soft_reset.dart:282) while writing a neutral-shaped gate cache, so row absence is the revoke signal.
Any other value (consent/selection/link/upload/revoke/logout/owner/last success), an unknown value, an extra JSON
key, a mismatched revision pair or a read failure is a TRACE (reject). This changes only which values count as
traces; it never makes a read optional. Separately (D248) the same prefs keys, when transferred, are still
quarantined and reset: "is it a trace" and "is it quarantined on transfer" are two independent axes
(`prefs-key-classification.json`).

(Q3) The D228/D244/D246 initial intake snapshot is taken at the first selection BEFORE this installation's
own server query, Kakao login, consent and gate writes. Those later own writes (gate ok, context activation,
processing identity, setup_progress, sharing_had_valid_consent_v1) are the SAME adoption's expected
transitions, never re-read as traces against the immutable initial vector.
(E9, D274) Exception: a completed user-confirmed sharing restart (§6 F7) is a new installation unit
of the shared side. Its pin (`native_origin_audit_v1.json`, the durably pinned initial vector) is
quarantined with the control lineage, and the first open/observe after the restart measures again;
the old vector is never input of the new installation.

(D251) The same value rule applies to native shared work state (`native.shared_work`, read by the Kotlin
native inventory). v2.7.5 app start, with no login, registers exactly three CommunityBackgroundWorker tasks
(status check `main.dart:137`; diagnostics periodic and one-off `work_log.dart:173·184` via `main.dart:262`).
Neutral ONLY (catalog `intakeValueRules.nativeWork`):
- `community_native_work` prefs: `definition:community-status-check-v3` = `fixed-entry-v1|community-status-check-v3|900000|0|false`,
  `definition:community-diagnostics-periodic-v1` = `fixed-entry-v1|community-diagnostics-v1|900000|0|false`,
  `schema:<those three unique names>` = 1, `diagnostics_retry_chain_retired_v2` true/false, `diagnostics_last_engine` an
  integer ≥ 0 (diagnostics run admission happens with no account), and `last:community-status-check-v3` /
  `last:community-diagnostics-v1` = JSON {task, run_id, outcome, at_ms} whose outcome means the run did nothing shared:
  started, deferred, not_eligible, bootstrap_required, bootstrap_failed, interrupted, or the registration-failure row;
- workdb: WorkSpec/WorkName/WorkTag rows of those three unique names, plus (S2, S20 measured) the diagnostics
  admission one-offs `community-diagnostics-next-v2:<decimal ms>` that v2.7.5 enqueues with no account whenever a
  diagnostics run is rate-limited (`CommunityBackgroundWorker.kt:64`; finished rows accumulate) — worker
  CommunityBackgroundWorker, tags `community-task:<task>` and the worker class only;
- native work logs (S2, S20 measured): `schedule/schedule` rows whose result is started, not_eligible, deferred,
  bootstrap_failed or interrupted (the status task's own run record, `background_login_check.dart:326-338`); a
  `completed` or `request_failed` schedule row is a trace;
- community.db meta `last_status_work_at` = an ISO-8601 UTC timestamp (written by a v2.7.5 status run that got past
  the app-mode check, before its gate result, `background_login_check.dart:403`; a fresh install with no app mode
  returns not_eligible first, :389-393, and never writes it).
- (S2, orchestrator decision) secure `community_pending_login_v1` present: pressing "connect Kakao" creates it
  even when the Kakao login never finishes (S20 measured); it means no consent or link.
D251 stage 1 additionally recognizes the exact personal startup producers (catalog
`intakeValueRules.nativeWork.personalStartupWork`):
- Each notification job (`notification-processing`, `notification-processing-recovery`) has
  the `com.fentanest.mysafetyreport.NotificationWork` class, that class as its sole tag,
  and the serialized empty WorkManager Data in `WorkSpec.input`.
- `standalone-daily-login-check` has the `com.fentanest.community_attestation.CommunityBackgroundWorker`
  class, exactly the class tag and `community-task:standaloneDailyLoginCheck`, and the
  serialized WorkManager Data containing only `task: standaloneDailyLoginCheck`.
  Each personal WorkSpec must have exactly one name and a present, valid, exact input BLOB.
- The personal login definition is `fixed-entry-v1|standaloneDailyLoginCheck|86400000|21600000|true`
  with a schema marker of integer 1. Its last-result object has exactly `task`, `run_id`,
  `outcome`, and `at_ms`. It requires the matching task, a nonempty run ID, a nonnegative
  integer time, and one of the neutral outcomes above or `executed`.
  A registration failure requires `run_id: registration`.
- The personal login check stays outside the shared schedule work log. Shared schedule
  `completed`, `request_failed`, and unbound retention gaps still block fresh genesis.
- D519 stores current registration and last result in
  `<noBackupFilesDir>/personal-login-work-v1.json` with a single atomic publication.
  A complete registration from either the legacy XML or the current file must match its
  own WorkSpec before it can serve as verified producer evidence. Parts from two files
  cannot form a registration. The legacy XML is read in place. Its shared and unknown
  entries still participate in history checks, even when the current personal state is valid.
  For a verified personal XML family with a backup, work status and CONTROL use only
  the backup as the committed legacy generation. They cannot borrow a last result or
  registration fields from the uncommitted base.

An `executed` outcome for the shared status or diagnostics task, any other unique name/task
(upload, campaign, attestation, retry chains), an unknown definition/outcome or a read failure is a TRACE. Without these neutral values a bootstrap-failure user
(the D244/D246 population) would still be rejected by its own app start.

(D252, user decision) A v2.7.5 user who signed in with Kakao and accepted the sharing consent but never
registered a connection and never uploaded is ALSO accepted, strictly: the values below are neutral ONLY while
every link, upload and revoke trace reads absent (catalog `intakeValueRules.consentedNotLinked`, v2.7.5 file:line).
- Neutral: secure `community_session_v1`, `community_pending_login_v1`, `community_consumed_callback_v1` (present,
  valid JSON); secure `community_consent_history_v1:<account>` whose key set is within {result, consent_state,
  grant_id, local_revoke, suspended, catchup_grant, catchup_lineage_changed, accepted_explicitly, transitions, status},
  plus `last_g1` {at, member, dataset, session} and `last_success_at`, with local_revoke false, suspended false,
  catchup_grant null or equal to grant_id, consent_state not `revoked`, result and every transition state among the
  not-linked gate states below or `ok`, and status.contributor.status `none` or `active` when present (the server
  creates the contributor at consent, registry.sql:245, so the gate can pass with no connection); prefs `setup_progress.last` / `setup_progress.rejected.sig` (R8-5) whose value is exactly the four-item array [stage, reason, mode, client] (setup_progress_reporter.dart:161-166, stored only on a 200 answer) with reason null, mode `standalone`, client null — `setup_progress.rejected` exactly {sig, at} with that array as sig; any other shape (client mode, an official_login_failed reason code, demo/unselected mode) is a trace, not measured — and whose stage is one of
  kakao_ok, consent_ok, client_server_checked, official_login_started, official_login_failed, official_login_ok;
  gate cache states extended to {kakao_required, kakao_reauth_required, session_unreadable, consent_required,
  verification_required, config_invalid, update_required, mode_unselected, demo_mode} with owner and last_success_at
  null, or `ok` with owner = the consented account and an integer last_success_at (v2.7.5 applies gate ok and marks
  G1 even when the writer connection then fails, community_gate.dart:1752-1882); denial values (after an optional `gate:`/`status:` prefix) extended to {kakao_required,
  kakao_reauth_required, auth_required, login_required, kakao_missing, reauth_required, consent_required,
  consent_outdated, update_required, client_upgrade_required, needs_foreground, logout} with the same revision pair;
  context inactive reasons extended to {login, logout}, `gate:<those denials>` and `writer:<code>` for the
  registration failures that create no connection (official_account_required, kakao_required, consent_required,
  consent_outdated, client_upgrade_required) (identity columns still NULL, context never activated);
  per-account `diagnostics_*:<that account>` keys.
- Still TRACES: link — secure `community_connection_v1`, `setup_progress.done` or a
  `connection_registered` stage, a context row that is active or has any identity column, `community_processing_identity_v1`
  (written only after the connection, AccessEvidence.confirm), a consent history with `g1_seeded` or
  `reset_completed_at`, any other `writer:` code (writer_conflict, connection_<status>, official_account_*); upload — every sharedJournal/sharedReceipt source, v3 queue/state, `v3_corr:*`,
  `attestation_issue_v3:*`, native attestation key/sequence/issuance; revoke — no context row, `consent_revoked`,
  `revoke_pending`, a blocked outbox, local_revoke/suspended or a `revoked` consent state; any other value, unknown key
  or read failure.
- (S1) A v2.7.5 install whose server registration succeeded but whose local write never happened (the server
  holds an active connection, the phone holds no link trace) is accepted under D252 like any other. Its first
  registration in the new version gets writer_conflict (community-auth official_account_binding.sql:102-109) and
  continues only through an explicit user action on this device — the writer_conflict confirmation
  (community_gate.dart:2669-2680, 2784 `takeover: true`) or the claim set when the user completes Kakao login or
  consent on this device (`claimForThisDevice` :269, set at :371, sent as `takeover: claim` :2591, @30ad44d6) —
  never by app start or a periodic check; either supersedes that server-only connection. No upload was possible
  through it (its connection secret never reached the phone), so nothing is lost or duplicated.
- Server relation (206, from code reading only; no server change is part of this contract):
  After Kakao login + consent the server holds the auth user/identity/session, one contributor profile and ONE active
  consent grant per user (community-auth registry.sql:57-58, 245-264); no connection and no official-account binding
  (official_account_binding.sql:56-120). The new phone's first `connections` registration neither reads nor writes the
  grant (official_account_binding.sql:74-120); when consent proof is required it checks the common consent judgment
  (community-map v3 consent_status.sql:128-142), so an outdated grant returns consent_outdated and the app's existing
  re-consent creates the successor grant in the same lineage (registry.sql:247-264). No duplicate grant, no overwrite,
  no device/installation identity bound to the grant (granted_session_id is stored, never compared). writer_conflict
  needs an active connection (none here); rebind needs an existing connection (not this path); takeover is a no-op
  without an active writer. The first registered dataset_key binds permanently (official_account_binding.sql:97-101),
  so adoption registers the user's own official dataset key under the existing official-account checks. No server
  change is part of this contract; production policy values decide whether a re-consent screen appears.

(D257, orchestrator decision; S20 measured) D252 is not limited to the never-bound rows. v2.7.5 binds the native
ledger at its first successful bootstrap, before any login (S20: bound, bootstrapVerified, health Ready from the
first start; the consented user then fails only at the connection step, `writer:official_account_required`
because v2.7.5 never stored the official account id, community_gate.dart:2532-2534). A native
boundDbUuid/bootstrapVerified ALONE is therefore never a link trace (R1: bound ≠ linked); link traces are only the
actual connection/upload/revoke evidence. The bound row keeps the R1 decision (ExistingVerified). (R9-1) On a bound
row nothing classifies at runtime: there is no new reader and no stored or passed classification, and the path
follows the stored connection alone — present (`community_connection_v1`, community_gate.dart:411) → the existing
stored-connection/verification path a linked v2.7.5 user gets today; absent → the actual first-link flow with the
gate's own checks (consent when the server grant is not active, official account login when its id is missing,
then a fresh `connections` registration, `_ensureWriterConnection` :2522 / :2642 @30ad44d6), whatever other values
exist (Kakao login + consent with no link, a revoke that deleted the connection, a processing identity left alone,
an unknown value); the FLOW consented-but-blocked notice (sharing_recovery.dart :30, consent evidence
sharing_assembly.dart:114 @5ecf73a9) may offer to start sharing under an active consent. No connection is reused or
inferred from the binding; the binding stays. The consentedNotLinked value rules are not consulted on a bound row;
they apply to never-bound intake only. No new user-facing text. CS11 asserts this on the actual adapter (catalog
`boundRow.test`). Effect in this release: no runtime reader consults consentedNotLinked (bound rows follow R1 + the
stored connection, never-bound D252 is NOT_RUN); D252 is served by R1 + the existing gate flow + the FLOW notice. D244/D246 keep never-bound as their row condition (§5.1
fingerprint), which is not a trace rule. Strictness is unchanged: acceptance needs every
listed link/upload/revoke trace read absent.

(S2 round 2, S20 measured after Kakao login + an existing server consent, no connection, four natural cycles) The
values v2.7.5 writes at that point are recorded as exact shapes in `consentedNotLinked.loginResidue` (v2.7.5
file:line): neutral ONLY under the D252 condition and with the paired evidence named there. They were measured on a
bound row, where they are not consulted (R9-1); they stand for never-bound intake, where D252 is NOT_RUN, so no
admission in this release depends on them:
- `auth_authority`: the single row with phase stable and last_completed `login` (paired with a present
  `community_session_v1`); `auth_transition_preparation`: the single row with that generation and descriptor.
  logout/reauth/modeClear shapes and any pending/transitioning phase stay traces (not measured);
- meta `ingest_status`: exactly the cached status shape (consent {state, grant_id, policy_version}, ingest
  {contracts, raw_policy_version}, optional ownership_block_version 1), consent not revoked, its grant equal to the
  local consent history's grant — the gate stores every status answer (community_gate.dart:1571), no job or reference;
- meta `ownership_upload:<hex64>`, `:snapshot`, `:snapshot_meta` (catalog `meta.access`): only the initial allowed,
  revision "0", empty exclusions/reuploads, control "0" values for that account's key (admission.dart:9);
- native `community-diagnostics-retry-v2` (workdb one-off + `schema:` key) together with that account's
  `diagnostics_last_attempt:<account>` (diagnostics_delivery.dart:163-180); `schedule/schedule` work-log rows whose
  owner is that account with the neutral results (completed stays a trace);
- (R8-1) on a BOUND ledger only: control `barrier`/`permit`/operation-receipt rows either absent — v2.7.5 deletes
  participant/permit/barrier/operation_receipt/evaluation_event at every process start (CampaignLedger.kt:66), so
  after one restart the login residue is gone while barrierGeneration stays — or only the login residue (barrier
  Released, permit `community_prepare` Closed, their receipts); barrierGeneration ≥ the barrier row count. Every
  barrier/permit method requires a Ready ledger (ready(), CampaignLedger.kt:369): a never-bound v2.7.5 row starts
  Recovering at each start, so acquireStop (:425) is refused there and barrierGeneration stays 0 (the fingerprint).
Classified (not D252-specific): `community_consumed_callback_v1` present (a one-time callback replay guard written
when the callback is consumed, community_auth_service.dart:531, while `community_pending_login_v1` is deleted, :532);
the runtime lock files `community_auth_session.lock`, `community_ownership_publication.lock`,
`work_logs/send-<owner>.lock` (ordinary lock exclusion); an EMPTY `community_attestation/` directory is an absent
sequence inventory. Measured confirmations: with no app mode every status run ends `not_eligible`, so no `executed`,
no `community-upload-wake-v3` and no `last_status_work_at` appear even after login and consent.
(R8-4b) D252 values on a never-bound (D244/D246) row are NOT_RUN: v2.7.5 cannot finish the login auth transition
there (ready() :369), so its residue differs from the measured bound shape; any such residue stays a trace until
measured — those users are currently not accepted.
NOT_RUN and NOT included: a consent submitted on THIS phone. v2.7.5 then first builds a consent proof
(community_onboarding_screen.dart:313 → app_runtime.dart:631 prove(consent)): the `v3-attestation` lease, the
AndroidKeyStore attestation key, `community_attestation/sequence-*`, attestation work logs and the in-flight
attestation pending slot — all upload traces that cannot be told apart from an upload proof without a
measurement. Those users stay rejected (default 0) until measured (`consentedNotLinked.firstConsentOnThisPhone`).
Admission rules fixed now (never-bound only; the third measurement was stopped because bound rows never consult
these rules and never-bound D252 is NOT_RUN — values stay empty): (1) value by value — presence alone is never neutral
(count, state, kind, purpose fixed from the measurement); (2) only when a stored value tells a consent proof from an
upload proof — without such a field nothing is added (no upload trace is never taken as proof of consent-only use);
(3) paired — `consent_ok`, the consent-history grant and `ingest_status.consent.grant_id` agree, with every
link/upload/revoke trace absent; (4) failure paths (`attestation_issue_v3:<account>`, server refusal, an
interrupted pending slot) are measured and classified separately, unmeasured shapes are traces; (5) bound and
never-bound are separate — a future measurement must be on a never-bound row.

### 5.1 D244 legacy row fingerprint (native, immutable)

The first open of a schemaVersion-1 control row by the current native records, in the SAME
transaction that upgrades it, `legacyRowFingerprint = {fromSchema:1, shape, neverBoundAtFirstOpen,
businessRowsAtFirstOpen}` where `shape=v275_app_start_shape` only if the row's key set is exactly
the v2.7.5 creation shape (schemaVersion, ledgerEpoch, nextSeq, barrierGeneration, evaluationReqSeq,
evaluationDoneSeq, controlRetryCount, resetState, processEpoch, health, lastRecovery) with no
bound/verified/target keys; otherwise `shape=other`. (D2) The shape is evaluated after removing the
v2.7.5 process-life keys {bootstrap, activeDriver, planner} exactly as v2.7.5 init removes them on its
next open (v2.7.5 CampaignLedger.kt:58–59); bound/verified/target keys still make shape=other. This
lowers no protection: v2.7.5 writes `boundDbUuid` and `bootstrapVerified` together in the same save
(v2.7.5 CampaignLedger.kt:366) and never removes `boundDbUuid`, so "no bound key" is a positive
never-bound judgment from the writer's semantics, not an inference from absence. Later opens never rewrite it (the existing
`previousSchema` is overwritten on every open and is NOT evidence). (E5, D268) The fingerprint is not an adoption precondition. It feeds only the native
`nativeValidControlRow` reading and the status `legacyRow` field (catalog `native.control_valid_row`), for
which §5.1 conditions (1)–(2) are, unchanged (moved here from the D244 row): (1) the row carries the
immutable fingerprint written by the FIRST current-native open in the same transaction as its schema
upgrade and it says `v275_app_start_shape`; (2) native positively proves never-bound from it: no
`boundDbUuid`, no `bootstrapVerified`, no `resetTargetUuid`, `resetState=Ready`, `barrierGeneration=0`,
v2.7.5 business tables intent/delivery/unit_retry 0 at first open, and no current binding/activation/
candidate/recovery stamp since. A row these do not hold for reads `nativeValidControlRow` as the catalog
says (a trace), which rejects under the D244-row condition (2). The native fact reaches the
original bootstrap provenance adapter only as a native-computed observation (one additive status
field `legacyRow: "v275_never_bound" | null`, set only while conditions (1)–(2) still hold); it is
never a Dart-supplied bool, and native rechecks the same fingerprint at the first bind.
(E6) While a never-bound or recovery-pending control family waits for adoption approval, native refuses
ordinary `get`/`status` with the error code `BootstrapRequired` (`accepted:false`, `retryable:false`): not a
failure and not retried — the caller proceeds with recoverControl observe.
(E7, D270) For the `legacy_empty_exception_D228` source evidence, `legacyIntakeId` = `adoptionOperationId` =
the adoption record's `creationOperationId` (one identity per adoption; the record slot is its durable store, so
a resumed adoption sends the same value), and `creationScopeId` = the record's `installationId`, taken at the
F2 adoption boundary (allocated if absent, reused if present; any other installation read refuses the adoption).
(E8, D271) The D228 adoption order is: OWNER's adoption record PUBLISHED → recoverControl
sourceVerified(`eligible_input`) → pendingResolved(`published`) → native approves and opens ordinary use → the
ordinary bootstrap activates the record (ACTIVATING → SQL activated → external ACTIVATED) and makes the first
bind. Native refuses ordinary get until that approval, so `activated` is never claimed before it happens.

### 5.2 D246 — incarnation written by v2.7.5's own failed bootstrap

v2.7.5's bootstrap writes exactly one shared-identity value before its verify step: community.db
`meta.db_incarnation` via `ensureDbIncarnation` (v2.7.5 slice_wiring.dart:51–58, called at
auth_product_adapters.dart:509 only when native `boundDbUuid` is null, and from the second v2.7.5
path `runBootstrapOnly` at slice_wiring.dart:278). Other meta rows
(schema_version, local_dataset_id, next_revision, dataset_history) come from ordinary store
open/migration and are already catalog-neutral. EXCLUDED from the D228 traces under D246: only that
`db_incarnation` value. Everything else stays a trace.
An incarnation counts as written by THIS device's v2.7.5 bootstrap only when ALL hold:
(1) native reports the ledger never bound from its current state (E5, D268: the D244-row condition (3); the §5.1 fingerprint is not required);
(2) T2 is false (no transfer evidence; the community family is this device's original managed file);
(3) the incarnation appears in NO other lineage: not equal to any native boundDbUuid/bootstrapVerified/
recovery/archive/candidate value, not present in exchange/recovery history, creator receipt,
activation/current-generation traces, personal account-change rows or any backup/quarantine manifest;
(4) zero upload/consent/link traces: every sharedJournal, sharedReceipt, sharedContext,
sharedAuthAuthority, sharedAccessEvidence read is absent (consent history, source journal/queue/
cursor, client state, receipts, access evidence), and every required read succeeded.
Residual limit (stated, not hidden): v2.7.5 recorded nothing that ties the incarnation value to a
device, so an untouched never-linked v2.7.5 community.db copied onto another never-linked v2.7.5
phone in a way that leaves no transfer evidence is indistinguishable; under (3)–(4) such a value was
never bound or uploaded anywhere, so accepting it creates no false binding.

## 6. Supported-old-writer absence / backup boundary

Support registry is compiled writer-version→exact path/format inventory,not a public
"oldVersion" flag or file mtime. For pre-scope audited writers,v1 SQL + publication
format1/2 had NO no-backup owner genesis writer. The new strict reader still enumerates
EVERY registered current+legacy namespace/family,alias/tmp/stage and native inventory.
Only actual absence after those reads and known non-writing historical producer
coverage may count that source absent. No infinite hypothetical future filenames;
no path-unfixed/incomplete read can count absent. Current receipt/record/marker
present stays positive even when an older writer lacked the namespace. D228 also
requires absence of ALL other independent positive evidence. Unknown producer/version
or unknown reserved-namespace remnant rejects. 4.7's unknown placeholders are replaced
ONLY where exact supported producer/path/format coverage is actually implemented.

External OWNER record family,install file/witnesses and publication control metadata
are excluded from DB backup/restore/import/export/platform transfer by explicit
allowlist/denylist+raw inventory tests. SQL receipt may travel,never enrolls local
external provenance. Restore preserves local external activated/history and records
normal restore/exchange evidence;never merges incoming external record or rewinds
local slot. Detect/reject a package trying to import it;no silent reinterpretation.
Native install identity is read-existing,not restored from incoming package. Existing
independent supported recovery remains possible;this is not a personal-use gate.
Android noBackupFilesDir is the chosen managed root;allowBackup=false alone is NOT
a proof of every OEM/OS/device-transfer path. Exclusion/restore/other-phone OS behavior
is REAL-DEVICE_NOT_RUN until tested. iOS no-backup root/strict existing installation
identity mapping is NOT established by these Android sources:Swift/OWNER must fix
it without copying Android PASS. D227's auto-recovery execution deferral stays;
shared creator/receipt DTO/unsupported build handling remains explicit,not presumed.
(F9) iOS release-blocking (same standing as D227 DEFERRED_IOS, but NOT the D227
deferral itself): iOS first binding is unavailable until the Swift identity/record/
activation path passes CS01–13 on iOS.
(F6, D245) **Transferred-in shared files = new install; server restore is the NEXT release.**
Android D2D (targetSdk≥31) ignores allowBackup=false, and source-side rules never bind transfers
from older app versions, so this release decides at RUNTIME (T2–T4). The personal DB and ordinary
prefs keep transferring as today (no contract change).
- T1 Transfer policy (newer sources): Android `dataExtractionRules` `<device-transfer>` excludes the
  shared family generated from intake-source-coverage (community.db + every registered sibling
  incl. -wal/-shm/-journal and PublishPaths journal/journal.tmp/stage/lock, registered shared files,
  and (D247) the transferable native shared state) and the secure-storage file; noBackup stays OS-excluded. The exclusion list is generated from the
  catalog, not hand-written.
- T2 TRANSFERRED_IN (positive evidence only): after strict intake, the shared family has content
  AND either (a) the DECISIVE set — native control family (campaign_control_v1.db + WAL/journal +
  quarantine manifests), OWNER creation record family, attestation sequence family and shared native
  work state — was all successfully read Absent, or (b) the C row holds (installation/managed
  target/op identity mismatch) and the native ledger is never-bound (a successfully-read absent
  ledger counts as never-bound) with no pending/in-flight operation. (E9-2, who reads; the meaning above
  is unchanged) Dart judges the C row from the transferred store's `creationReceipt` (evidence v3
  `communityRows`) with its existing receipt/record/installation-ID readers; native/OWNER sends no C-row
  value. (E9-2, review RV-F6-CROW; branches restated by E9-4c) Dart judges in this order. (0) `communityRows.state`: `absent`
  (no community.db) → `absent`; `unreadable` → `unreadable`. (1) Receipt:
  no `creation_receipt` row → `absent` (pre-4.9 DB, the D244 boundary below); more than one row, an empty
  or unparseable value, a v1 receipt (below) or a v2 receipt whose `installationId` is null or not a UUID
  → `unreadable`. (2) Current installation ID, strictly read: unreadable, or unavailable (corrupt, lock
  unavailable, unsupported, conflict, an empty ID, a failed channel) → `unreadable`; neither branch
  applies. (3a) ID Present — two reads only (the receipt and the current ID); the creation record is NOT
  read: receipt ID ≠ current ID → `present` (F1); equal → `absent` (with or without a local record — a
  same-phone receipt-only restore is refused by the §5 table row A as Fresh0, not by T2). Requiring a
  record read here would turn an answer proven by the two values into `unreadable`. (3b) ID read Absent —
  three reads (the receipt, the current ID read successfully as Absent, the OWNER creation record of the
  same store): the record family (record, `.tmp`, `.bak`) read absent → `present` — a v2 receipt exists
  on a phone only together with the ID and the record (F1: "SQL-v2 written at genesis with the ID Present
  at that time"; both are noBackup and never move with a transfer), so such a receipt cannot come from
  this installation; the record or its family unreadable or malformed, or a `.tmp`/`.bak` without the
  main record → `unreadable` (never Absent); the main record `<key>.creation-record.json` strictly
  decoded (`CreationScopeRecord.decode`) → (E9-4, decision on review RV-CROW-CHOICE1) `present` when the
  receipt's `creationOperationId`, `dbUuid` or `logicalStore` differs from the record's, or the record's
  `installationId` differs from the receipt's; `absent` when all these identity values are equal (the same
  installation whose ID file alone is gone); `unreadable` when the record is unreadable or malformed — a
  record without an installation ID included (it is not the format-1 record, §3). Only identity is
  compared: `phase`, `revision` and `activation` are NOT compared (record ACTIVATING with receipt
  PREPARED is the normal interrupted window and, identity being equal, is `absent`). Genesis must secure
  (allocate or reuse) the ID before it writes the record and must write that same ID to the record and the
  receipt (§2 F1, §5 row B), so this branch arises only when the ID store vanished abnormally.
  (E9-3) A v1 (legacy)
  receipt — no `creationOperationId`, no installation ID — is `unreadable` (reason
  `creation_receipt_legacy`): no mismatch can be proven from it; Dart's reader already refuses it
  (`creation_identity_reader.dart:150-151`, `legacy_adoption_store.dart:430-431`); §5 row (R1) keeps a
  v1-receipt DB off D228 (verification/recovery only, otherwise Fault); `absent` would let a transferred
  phone use another installation's shared data. v1 receipts exist only in test builds; v2.7.5 has no
  receipt writer (§5 row (R1)); verified: the release tags v2.0.0–v2.7.5 (29 tags) contain no code that
  writes `creation_receipt` (grep 0 in every tag), so no released phone is held by a v1 receipt.
  (D247, optlink-4.9.1) The DECISIVE
  set holds ONLY stores a device transfer never moves (noBackup, AndroidKeyStore); its shared native work
  state is the noBackup part alone (androidx.work.workdb community-task registrations). Transferable
  native shared state — `community_native_work` prefs and `attestation_spike` files/prefs — belongs to the
  transferred shared family: T1 excludes it, T3 quarantines its raw values then resets it, and it never
  defeats (a) nor is it decisive. (D248, optlink-4.9.1) `FlutterSharedPreferences` moves whole with the
  personal prefs, so "the shared family has content" ALSO holds when, with the decisive set all read
  Absent, only the shared catalog prefs keys are present (catalog `transferBoundary.sharedPrefsKeys`,
  generated from the `prefs:` sources); personal prefs keys are never counted, quarantined or reset.
  (T-a) Catalog-neutral no-backup
  entries (community_install.id, generic work logs, lock files) never defeat (a); a new phone may
  create them on its first start. An empty (0B/literal) control file is PRESENT (D228 input), not
  Absent. T2 runs at the original creator/open boundary of the first start, before the copied shared
  family is opened or used as input. An unreadable/partial read is never Absent and follows the
  existing Fault/recovery rows. T2 is evaluated before D228/F3/D244/D246. (E9) A complete
  `userRestart` manifest (F7) makes (a) false: the restart is this installation's own history.
- D519 keeps `shared_prefs/community_native_work.xml` in the candidate family and in both
  Android backup exclusions. Ordinary T2 and its new T3 manifest exclude a stable single
  base, a lone `.bak`, or a stable base and `.bak` if each present XML independently contains
  only exact D251 personal definition (D), XML int schema 1 (S), and/or last result (L) in
  D, L, DS, DL or DSL. A registration failure requires the exact pair `registration` and
  `schedule_registration_failed`. A valid empty map has no content and qualifies on its own.
  A single shared or unclassified base retains all its bytes for ordinary transfer. In a
  backup family, any shared, unclassified or damaged generation stops the read. Staging,
  links and unstable reads also stop it. Every path's presence, byte length and SHA are
  bound to the classification and rechecked before publication or opening. The reader
  changes no files and invokes no platform prefs loader. The new noBackup personal file
  stays outside transfer. An open quarantine owning the XML refuses all progress with
  active companions. User-confirmed restart cannot capture, confirm, publish or resume
  a legacy XML family with companions because it cannot represent that family.
- Before a shared Worker records a result or creates an engine, its admission reserves
  a slot and checks disk for unfinished or unreadable quarantine manifests. The foreground
  waits for approved Workers, their child registrations and failure commits, and their native
  tail before taking the fence. Independent shared registration and cancellation require
  a confirmed sharing opening. Android commits `community_schedule_failure` in that same
  admission. A refusal to admit writes no failure key. A changed decision input requires a
  fresh read before ordinary publication or opening. The no-transfer path compares the
  presence of shared keys. Paths that archive shared prefs also compare their values.
  Startup can reobserve after a refusal before publication or movement. A cold shared
  Worker can still run before the first foreground read when there is no open manifest.
- A cold personal login worker cannot request a shared upload wake before foreground
  sharing opens. The attempted wake is recorded in diagnostics and the pending upload
  remains durable for the scheduled shared worker to pick up.
- T3 Outcome: move the shared family byte-for-byte into a no-backup quarantine namespace with a
  manifest (paths, sizes, sha256, reason); never delete, never read back as input, never upload;
  (T-c) write the raw values of the shared prefs/meta/secure catalog keys (and, D247, the transferable
  native shared prefs) into the quarantine (no values in logs/SR_U2), then reset those keys;
  (review F6 observation 3, corrects "an unreadable secure value is recorded as unreadable") the
  Android secure store is readable only as a whole (flutter_secure_storage 11 `readAll` fails when any
  one value cannot be decrypted) and the app's secure-storage readiness gate reads it whole BEFORE T2.
  So T3 never meets a permanently undecryptable value: a store with an undecryptable value stops at
  that gate, which offers the user-confirmed secure-storage reset and only after it T2/T3 run. A
  secure read failure inside T3 is a transient fault: T3 stays open and resumes on the next start
  (never recorded as a value, never Absent);
  (secure-storage readiness, Android; correction E1, D256 review P1) "undecryptable" only on deterministic
  evidence: permanent inspection reasons; missingKeyMaterial with the KeyStore read and no key; values failing
  after the plugin initialized — otherwise retry-only (nothing deleted, AuthStorageWait unchanged); (correction E2)
  after the same not-established failure persisted across two app starts (counted in the no-backup file
  `secure_storage_unreadable_starts`, which never transfers; cleared by a ready read) and a failed recheck — the
  two starts are the filter that matters, the recheck has no time bound — the user may
  explicitly choose to delete the plugin's own files of this namespace (never automatic, never the report DB or
  app settings); at the moment of that choice the store is re-checked — readable now → nothing deleted;
  deterministic evidence established then → only the D256 minimum; the plugin already initialized → nothing
  deleted; Android only. After
  explicit user confirmation the reset deletes only that scope (the plugin's own files of its storage
  namespace, or the failing keys by name) — never the report DB, app prefs or other stores. An
  undecryptable community session can be neither used nor logged out on this phone: deleting it is
  not a logout and claims nothing about the server connection (re-linking follows the server-only
  connection rule). A readable remaining session keeps `secure_reset_session_remaining`. Secure
  storage is not T2 input, so this reset never changes the T2 decision;
  (review F6 P3-3) a secure catalog value is never written as plaintext to a file: it is copied inside the
  secure storage under the quarantine-scoped key `sr_transfer_quarantine_v1:<quarantine id>:<key>` (copy read
  back and compared before the record is written) and the quarantine record names that key, never the value;
  (review F6 P3-C) those secure copies are part of the quarantine and follow its retention: never deleted and
  never read back as input, like the quarantined files — the record names them, so deleting one would leave the
  record pointing at nothing. They stay Keystore-protected, are bounded (one set per quarantine, one quarantine
  per transfer), never move again (T1 excludes the secure-storage files) and go only with the app's data. The keys
  record is format 2 only (prefs values + secure copy names); native refuses any other format, so a record that
  carries a secure value can never be written;
  with no shared file present (D248) T3 quarantines and resets only those shared catalog keys; then start a new
  installation genesis (existing allocators only, NEW genesis record, never-bound ledger) and the
  map-tab link flow. **Quarantined files are not "retained secure/exchange/history" or residue for
  the new installation.** No Fault, no auto-link, no ExistingVerified, no enrollment of copied
  receipts/records (C row unchanged). The quarantine I/O is a 4.8 §7 coverage row under the record
  owner's lease; a crash resumes the same quarantine (manifest first), never a second genesis.
  (T-b) T3's new genesis is its own route (original_creation after quarantine); it is NOT evaluated
  against row B's no-retained-history condition. (E9) The F7 user-confirmed restart reuses this
  quarantine with its own route `userRestart` and reason `user_confirmed_restart` under the same
  `no_backup/transfer-quarantine/<id>/` namespace; its allowed `no_backup/` names are only those of F7.
  Transferred personal DB/prefs rows (which move per
  D245) are governed only by T4.
- T4 Personal account-change catalog rows (official_account_change_phase/restart/pending,
  .exchange*) present at T2 are never silently reset; OWNER-defined explained state. Personal reports
  are never quarantined. (E9-2, who reads; meaning unchanged) Dart reads these rows with its existing
  personal readers (inspection `personalPending`/`personalRestart`/`personalPhase`/`fileExchange`);
  evidence v3 carries no `personalAccountChange` value.
- D244 boundary: a same-phone upgrade user holds the native control row in no-backup (never moved
  by D2D) with its first-open `legacyRowFingerprint`; that is never T2(a), and a pre-4.9 local DB
  without receipt is never the C row of T2(b). Such input stays on the D244/D246/D228/§5 rows. Only
  positive transfer evidence routes to T. Same-phone users without any v2.7.5 control family (e.g.
  API<28, or no plugin) route to T; this is accepted (no shared state was possible for them).
- T5 Server restore (D243, originally the NEXT release (D245), now implemented via
  `contracts/community-restore-v1/` with D545, D547) — `contracts/community-restore-v1/` only.
  A server restore never creates, opens, writes or rotates the shared family. A first-install
  restore keeps `community.db` absent when it was absent (`exists == false`, zero shared writes).
  If the app start already created the neutral initial `community.db`, the restore inspects it
  read-only and leaves it as-is: zero shared writes, zero shared rotation, and the neutral file is
  not proof of shared use. Restored
  rows are personal DB rows only (`standalone_reports.db` schema 19) and include every
  ownership state the server backs up for this account: the four completed states plus
  withdrawn, processing, transferred, supplement and other non-final states with their
  rating and photo-capture times (D545). A first-install restore exchanges only the personal
  database (`exchange.json` journal + SHA-256, `community.db`-absent branch or a neutral
  `community.db` kept unchanged). On an existing
  phone the two D547 modes write only the personal DB: "fill missing reports" inserts the
  IDs the personal DB lacks and keeps watchlist, overrides, duplicate decisions and unsent
  reports; "overwrite all" writes `.before_import.<ms>.bak` and rotates the personal dataset
  only when `community.db` already exists. Neither mode adds `source_journal`, `outbox`,
  `v3_source_queue` or `v3_client_state` rows. The map-tab link (takeover → D206) is still
  the only way a restored install starts sharing.
- Release-blocking real-device item: whether a v2.7.5 user who never linked has app-created
  no-backup entries (bounds T2(a) misclassification; include an API<28 device), and the D2D simulation on S20 (old-source with
  all files, new-source with rules) → T → quarantine → new install → map-tab link. (4.9.1) S20 (API 33) DONE for a
  never-logged-in first start and the required-setup screen: no_backup holds a bound control row, workdb community tasks
  and the install-id creation marker, so a same-phone upgrade is not T2(a). STILL NOT RUN (release-blocking): API<28,
  a user who logged in on an older version without the setup screen and then updated to 2.7.5, the v2.7.5
  bootstrap-failure path, and the D2D simulation itself.
- (F7, correction E9 — D274/D303/D305/D306) **User-confirmed sharing restart (Android).** The only
  route that ends a stopped shared state that phone-local records can never recover. It is a new
  installation unit of the SHARED side only; the personal DB, personal prefs/keys and personal creation
  records are never touched (D220/D245). Source: the D274 restart design v4.3 (§1–§2, interface I0-1..I0-5);
  the names and values below are fixed and change only by a new correction.
  - **Automatic restart is zero.** Nothing is offered, written or moved unless the user taps the restart
    button and then confirms. Cases 42/45/47/57 keep their fresh-ledger-0 expectations: they measure the
    state WITHOUT user confirmation; case 61 measures the confirmed route. No case's expected value is
    changed to pass this route.
  - **Targets — proven from the original sources only** (native verdict port `transferRestartEligibility`,
    read-only; Dart adds its own conditions; judged twice: when offered and again at the next cold start):

    | verdict (wire) | source condition |
    |---|---|
    | `reset_without_workflow` | control row read OK, `resetState=InProgress`, no `resetTargetUuid`; no retained plan, or an approved journal with no family damage. Android has no original exchange workflow to finish it. |
    | `unbound_damage` | probe `CONTROL_ONLY` whose continuity has no bound, or a retained CONTROL plan whose `continuity.bound` is null. |
    | `damaged_after_recovery` (D303) | an approved journal (origin `verified_control_only` or `legacy_empty_exception_D228`) AND the family probe is `CONTROL_ONLY`/`NEEDS_SOURCE`, or `FAULT` with `readFailure` `row_invalid`/`main_absent_with_sidecars`. The second damage is never auto-recovered and no publish-journal history name exists for it. |
    | `control_row_unreadable` (D305) | no retained plan, probe `FAULT` with `readFailure` `row_invalid` or `main_absent_with_sidecars`. |
    | `source_mismatch_during_recovery` | the retained plan's journal phase is `awaiting_source` AND one of four facts RE-COMPUTED FROM FILES holds (`sourceReason`): `source_community_absent` (community DB file absent), `source_uuid_absent` (community meta `db_incarnation` row absent, read OK and well-formed), `auth_scope_inconsistent` (auth authority `dbUuid` ≠ `db_incarnation`), `bound_incarnation_mismatch` (plan `continuity.bound` ≠ `db_incarnation`). Never derived from a refusal reason string (`source_malformed`, `unsupported_source`). Native never produces this verdict alone: it reports `not_eligible:recovery_in_progress` with `planPhase`/`planBound`; Dart combines its fact reads taken at the same time. Applied only when the next cold start re-computes the SAME `sourceReason`. |

    probe `readFailure` (only with `FAULT`; `kind`/`reason` unchanged): `row_invalid` (more than one row,
    wrong row count/ID, row JSON/required key/UUID violation, copy-verified `SQLiteDatabaseCorruptException`),
    `main_absent_with_sidecars`, `io_failed` (copy name exists, copy failure incl. no space, cannot-open/
    disk-I/O/full), `changed_while_reading`, `unexpected`. Only the first two can make a target.

    (E9-5, R1 blanks decision A) States with NO plan yet (closed): probe `CONTROL_ONLY` with a bound →
    `not_eligible:recovery_pending` (no `planPhase`/`planBound`; once the first observe writes a plan,
    `recovery_in_progress` takes over); `NEEDS_SOURCE` with the family file present (empty shape) →
    `not_eligible:legacy_adoption_in_progress`; `HEALTHY` with `v275_never_bound` →
    `not_eligible:legacy_adoption_in_progress`; family absent ∧ journal absent ∧ history present →
    `not_eligible:control_family_lost` (D320; no offer, the bug report stays the exit). A Dart adoption
    refused for a deterministic reason does not change these values (D320). `recovery_in_progress` always
    carries a non-null `planPhase` (only when a journal phase exists).

    (E9-5, decision D) OWNER `QuarantineManifest` (control DB archive move) states map as:
    `blocked_orphan_sidecars` → the same as probe `main_absent_with_sidecars` (approved journal →
    `damaged_after_recovery`, otherwise `control_row_unreadable`); `needs_recovery`/
    `needs_manifest_recovery` with no journal or an approved journal → `not_eligible:archive_orphan` (an
    owner-less archive move, defect side, error diagnostic; with a plan, `recovery_in_progress` comes
    first); `blocked_manifest` → `unreadable:quarantine_manifest_invalid` (the manifest could not be read or
    parsed — not a hash mismatch); an unfinished `userRestart` manifest (`controlOpenAllowed` false) →
    `not_eligible:quarantine_unfinished`.
  - **Never offered** (`not_eligible:<reason>` or `unreadable:<reason>`, error diagnostic): reasons
    `healthy`, `recovery_in_progress` (journal phases `planned`/`archived`/`candidate`/`awaiting_source`/
    `awaiting_pending`/`approving` and their progress errors `pending_inconsistent`/`sequence_unknown`/
    `source_changed`/`CompletionPending`, except the four facts above), `archive_or_candidate_mismatch`,
    `quarantine_unfinished`, `unsupported_schema`, `legacy_adoption_in_progress`, (E9-5) `recovery_pending`,
    `archive_orphan`, `control_family_lost`; unreadable reasons
    `journal_unreadable`, `probe_io_failed`, `probe_changed_while_reading`, `probe_unexpected`,
    `lineage_unclassified`, `port_missing`, `port_threw`, (E9-5) `quarantine_manifest_invalid`. Any unreadable or malformed source-fact read is
    no offer (never "fact absent"). Dart conditions (closed list): `transfer_unresolved`,
    `transfer_in_progress`, `personal_account_change` (T4 rows are never silently reset),
    `deletion_pending` (finish the existing deletion re-request first, then offer), `shared_store_unreadable`,
    `official_scope_pending`, `kakao_unlinked` (D298 check runs BEFORE quarantine; "unknown" is retried once),
    `not_android` (D227); Dart also sets `port_reply_malformed` (port reply unreadable) and, at the
    re-judge, `source_reason_changed`. Space shortage or a concurrent write is never turned into "record unreadable".
  - **Verdict port rules:** runs inside the `CampaignControl` monitor. If this process holds an open
    ledger instance it judges from that row only (no copy; only `reset_without_workflow` or `healthy`) —
    (E9-5, decision B) unless that instance is a gated recovery candidate (`recoveryInstance`): then it
    reads the journal read-only and answers `not_eligible:recovery_in_progress` with the phase and
    `planBound` (a journal read failure → `unreadable:journal_unreadable`); once approved and handed over
    to ordinary use the first rule applies.
    Otherwise it reads OWNER `controlOpenAllowed`, the recovery journal (read only) and a probe copy made
    under `cacheDir/restart-probe/` (left-over copies there are deleted when the port starts; the copy is
    deleted after use). It never opens the original family. Writes zero to the original family, journal,
    pin, plans, archives and OWNER manifests; it may take `campaign_owner.lock` (not lineage). One verdict
    table (`ControlFamilyVerdict`) serves `get()`, observe and the port.
  - **Confirmation record** (OWNER no-backup, outside `creation-scope/`):
    `<noBackupFilesDir>/sharing-restart/request.json`, written with `PrivateFiles.writeText` (atomic) right
    after the confirmation, in the same process; nothing else is moved then. Exactly nine keys (E9-3):
    `formatVersion`=1, `restartId` (lower-case UUID v4), `state` ∈ {`requested`,`applied`,`not_applied`},
    `eligibility` ∈ the five verdicts, `sourceReason` (string from the four facts only when
    `eligibility`=`source_mismatch_during_recovery`, otherwise null), `requestedAtSec` (UTC integer),
    `quarantineId` (`restartId` or null), `outcome` (null while `requested`; `applied`; for `not_applied`
    `now_healthy` or any closed reason wire of this section — native not-eligible/unreadable reasons, Dart
    condition reasons, `port_reply_malformed`, `source_reason_changed`), `failedStarts` (integer ≥ 0: 0 at
    the confirmation, +1 each time the next-start step does not finish — claim refused or any other failure
    — while `state` stays `requested`). No account, token, report content or path. A write
    failure is a typed failure, never "confirmed". (E9-5) Native (community_attestation) never reads this
    record directly: it asks OWNER `restartRequestPending(context)` (below), and OWNER judges the whole
    nine-key format (a format violation → pending). For that query: absent =
    none; unreadable/invalid JSON/unknown state/any format violation is handled as `requested`. The app never deletes or
    overwrites an unreadable record (it is not "absent"): sharing stays fenced, personal use continues,
    the D273 second message and the bug report are the exit. (E9-3) Screen after a failed start: the
    first failed start keeps the D306 text 4 ("reopen"); from `failedStarts` ≥ 2, or when the count could
    not be written, the typed state `CommunityRestartRepeatedFailure` shows the D273 second message
    instead, so "reopen" is never repeated as a broken promise; the record stays `requested` and the next
    start retries.
  - **Same process after confirmation: zero moves, zero fresh ledgers;** an open instance is returned as
    before (case 51). While the record is `requested` or unreadable, `get()`/status and `recover()` refuse
    with the existing non-sticky `StorageWait` (`get()`: after the instance/recovery checks and before the
    owner lock, outside the sticky-failure block; `recover()`: first statement inside its monitor). The
    same non-sticky `StorageWait` applies while an unfinished `userRestart` manifest exists (OWNER
    `controlOpenAllowed`, asked first in the verdict table). (E9-5, I0-2) `get()`/`recover()` learn the
    record state ONLY through the OWNER query `TransferQuarantine.restartRequestPending(context): Boolean`, next to
    `controlOpenAllowed`: the file read successfully as absent → false; `state=requested` → true; a read
    failure or a format violation → true; `applied`/`not_applied` → false. A format violation is anything
    the R2 reader of the nine keys above (`SharingRestartRecord.fromWire`/`_validate`) rejects — an old
    eight-key record included. (E9-6) That rule also fixes: `formatVersion` is the JSON integer 1 only
    (`1.0`, `1e0` are format violations); a leading UTF-8 BOM and bytes that do not decode as UTF-8 are
    format violations; a link at the record's folder or file place, or anything but a regular file there,
    is a read failure and is never followed (both → pending). The shared fixture is
    `packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json` (exact file content per
    case — `text`, or `bytesBase64` for non-UTF-8 bytes; a leading BOM is invalid — `record` valid/invalid
    as R2 reads it, `state`, `pending`); both the Kotlin OWNER tests and the Dart reader tests read it. The verdict port (`eligibility`) does not use this query.
  - **Next cold start** (inside `TransferIntakeRunner.run()`, right after the fence, before T2):
    (1) read the record; none/`applied`/`not_applied` → unchanged flow; unreadable → fence kept, typed
    `sharing_restart_request_unreadable`. (2) `requested` → claim the cold owner FIRST
    (`transferRestartClaim`; refused only when the monitor's `owner` is already set — a defect signal, the
    record stays `requested` and `failedStarts` +1). (3) under that owner: an unfinished manifest of this id resumes without
    re-judging; a complete one goes to (6); with no manifest re-judge (port reusing the claimed owner +
    Dart conditions); not a target → `not_applied` with the reason (`now_healthy` shows no stop message and
    sharing runs normally), nothing moved. (4) `transferRestartBegin`. (5) move → record keys → reset
    shared keys → complete (T3 order). (6) record → `applied`, `quarantineId`=`restartId`. (7) release the
    fence; T2 runs and yields `NotTransferred`. Re-judge before claim is a defect (the port would take the
    owner and the claim would always refuse).
  - **Quarantine — one manifest, one id (`restartId`)**, OWNER `TransferQuarantine`, manifest key set
    unchanged, route `userRestart`, reason `user_confirmed_restart`, under
    `no_backup/transfer-quarantine/<restartId>/` (a namespace native inventory already classifies; a
    `campaign_control`-prefixed directory at the root is not allowed). Move order = `files` order: control
    lineage → pin → creation records → shared family. `no_backup/` paths are allowed ONLY in a `userRestart`
    manifest and ONLY these names: `campaign_control_v1.db` and `-wal`/`-shm`/`-journal`;
    `campaign_control_recovery_v1.json` and `.new`/`.bak`; `campaign_control_v1.db*.corrupt.<op>`; every
    name containing `.manifest.json` of the control quarantine (`campaign_control_v1.db.quarantine-<op>.manifest.json`);
    `campaign_control_v1.db.stage-*`; `campaign_control_v1.db.publish-stage`/`.publish-journal`/
    `.publish-journal.tmp`/`.publish-lock`; `native_d370_alias_transition_v1.json` (the seal paired with the original pin);
    `native_d370_alias_transition_v1.json` (the seal paired with the original pin);
    `native_origin_audit_v1.json` (the pin);
    `campaign_control_probe-*` (an allowed name, but (E9-7) none is there to move: the first owner of the
    process — here the claim, before the move — deletes dead processes' probe copies (K1-FIX2
    `sweepDeadProcessCopies`); the original family itself always moves); `creation-scope/<communityKey>.creation-record.json` (+`.tmp`/`.bak`, its
    `origin` is the D228 adoption mark and moves with it) and `creation-scope/<communityKey>.control-recovery-program.json`;
    then the shared family and shared catalog keys (raw values recorded, then reset, T-c). An unknown
    `campaign_control*` name refuses begin. Never moved: `campaign_owner.lock`,
    `community_attestation/sequence-*` and `runtime.lock` (counters only increase), `work_logs/`,
    `androidx.work.workdb*`, every other `creation-scope/` key (the personal DB creation record stays
    byte-identical), `sharing-restart/request.json`. Bytes are moved, never rewritten (an SQLite-unreadable
    family included); each file's size and sha256 are in the manifest before the commit rename; a cut
    resumes the same id.
  - **Completion = the `userRestart` manifest is `complete`** and lists the control family
    (`completeUserRestart`; E9-5: and that id's OWNER genesis record is not `consumed` — see below).
    New-install rule shared by `get()`, observe and the port:
    `freshGenesisAllowed` = family absent ∧ journal/.new/.bak absent ∧ no root lineage name ∧ (pin absent
    or all pin sources absent, or `completeUserRestart`). "Family absent + journal absent + pin history"
    without a complete restart is NOT a fresh genesis on either entry point. The first `get()` after a
    complete restart opens one new ledger; Dart's first open makes one new PREPARED creation record and one
    new D (never the old D). No second genesis on resume.
  - **(E9-5, R1 blanks decision C v2) One restart, one native genesis — the OWNER genesis record.** OWNER
    keeps a genesis record inside the quarantine id folder `no_backup/transfer-quarantine/<restartId>/`
    with two states: `started` (written right before native starts the first genesis after the restart)
    and `consumed` (written after the family is durable and the pin is stored). Only OWNER functions read
    or write it — (E9-7, D274-O5) `TransferQuarantine.restartGenesisState(context, id): RestartGenesis`
    (`NONE`/`STARTED`/`CONSUMED`), `markRestartGenesisStarted(context, id)`,
    `markRestartGenesisConsumed(context, id)`, `restartGenesisTarget(context): String?` (the permitted
    restart's id or null); native never reads its format. The record is
    `no_backup/transfer-quarantine/<restartId>/genesis.json` = exactly {`formatVersion`:1, `quarantineId`,
    `state` ∈ {`started`,`consumed`}}; it exists only for a `userRestart` manifest that is complete and
    lists the control family (any other id is refused); "absent" only when the folder listing lacks the
    name; rewriting the same state is a no-op. (E9-6) A read failure or a format
    violation of the genesis record throws — it is never folded into "absent"; writes are atomic
    replacements; `started` moves only to `consumed` (never back, never skipped from absent to
    `consumed`). `completeUserRestart(context)` now
    means: a complete `userRestart` manifest exists AND its id's genesis record is not `consumed`; two or
    more complete non-`consumed` `userRestart` manifests are a read failure (it throws). (E9-6) Two
    different meanings, two OWNER answers: `completeUserRestart` is the
    GENESIS PERMISSION (complete manifest ∧ genesis record not `consumed`); "a restart happened", which T2
    and evidence v3 `userRestart` read, is HISTORY (a complete `userRestart` manifest — still true after
    `consumed`). (E9-7, D274-O5) Permission = `TransferQuarantine.completeUserRestart(context): Boolean`
    (with `restartGenesisTarget`); history = evidence wire v3 `userRestart` (from the manifest alone,
    unaffected by the genesis record) — no further function split. The pin is stored with
    `RecoveryFileIo.writeAtomicFrom(staging, target, bytes, place, step, points)` in place `REPLACE`
    (write a part in `no_backup/control-recovery-tmp`, fsync, rename, directory sync) after a check
    under the shared origin metadata lock that no pin
    exists (first write wins); `REFUSE_EXISTING` relies on a hard link, which a normal app cannot create
    on real devices (`EACCES`, S20 Android 13), so it is not an available mode. Staging leftovers
    (`atomic-*.part`) are removed by `RecoveryFileIo.sweepAtomicStaging()`, called inside the monitor. Order: `started` →
    the genesis in place, as today (no stage publication: the existing no-clobber publication would leave a
    `publish-journal` that blocks the next control publication, needs a recovery `programRef` and reads as
    a recovery-candidate trace) → pin stored → `consumed`. **An interrupted genesis continues only under
    `started`**, when ALL hold: the genesis record is `started` (its manifest complete, not `consumed`) ∧
    journal/`.new`/`.bak` absent ∧ no root lineage name besides the family ∧ no stored pin ∧ the family has
    a shape an interrupted genesis can leave — (E9-7) the closed list is `android_metadata_only_business_tables_zero`
    (measured: the actual genesis cut at every write), `zero_bytes` and `literal_catalog_tables_zero` (both
    constructed, not cut: `openOrCreateDatabase` has no seam — a 0-byte main / an empty-catalog 4096-byte
    main); native `ControlFamilyVerdict.INTERRUPTED_GENESIS_SHAPES`, each proven by native tests to re-run
    to the uninterrupted end state; any other shape does not continue. Then the
    judgement is "continue the genesis", never a NONE plan or adoption: the genesis is re-run on that shape
    in place only where it is proven to reach the same end state as an uninterrupted genesis (same schema,
    one control row, same initial values); a shape where that cannot be proven stays out of the
    continuation as an open item, never deleted or overwritten. Other shapes do not continue: `HEALTHY` → the opener stores
    the pin and writes `consumed` (cut after genesis, before the pin); anything else follows the ordinary
    verdict table. Next start per cut: before `started` → as right after the restart; after `started`,
    between genesis writes → continuation to the same end state; after the genesis, before the pin →
    pin stored, then `consumed`; after the pin, before `consumed` → `consumed`. Each cut: exactly one
    genesis, zero NONE plans, zero adoption entries, zero second genesis. (E9-6) Mutations and the test
    that must catch each: removing the `started` check from the continuation (so an empty-shape family
    unrelated to a restart also continues) must fail the D228 empty-shape adoption test; removing the
    `consumed` check from `completeUserRestart` must fail the second-genesis test. A manifest whose genesis record is
    `consumed` is history: if the family and the pin later vanish, it is NOT a fresh genesis. Both entry
    points judge from the stored pin, or a capture when none is stored; the restart branch counts only
    when no pin is stored, and an observe that judged fresh through it does not store a pin.
  - **T2 after a restart:** a complete `userRestart` manifest is this installation's own history, so T2(a)
    is false (`NotTransferred`), also before the new shared genesis.
  - **OWNER channel** (`com.fentanest.app_file_storage/files`, app-internal; exactly four new methods
    `transferRestartEligibility`, `transferRestartClaim`, `transferRestartBegin`,
    `transferSweepTemporaryCopies`, plus evidence version 2; NOT the control wire —
    `args_recoverControl`/`recoveryReply`/business24 are unchanged): `transferRestartEligibility` () →
    exactly {`verdict`, `reason`, `planPhase`, `planBound`}; `verdict` ∈ the four native targets
    (`reset_without_workflow`, `unbound_damage`, `damaged_after_recovery`, `control_row_unreadable`),
    `not_eligible`, `unreadable`; `reason` only with the last two; `planPhase` (journal phase wire) and
    `planBound` (UUID or null) only with `recovery_in_progress`. `transferRestartBegin`
    {`id`, `communityKey` (64 lower-case hex), `sharedFiles`} (native prepends lineage, pin and the
    `communityKey` records; the existing `transferQuarantineBegin` is unchanged). `transferRestartClaim` ()
    → null, or the typed error code `RESTART_CLAIM_REFUSED` with details = reason (`control_already_open`).
    Android `transferEvidence` keeps wire version 3 and its existing fields, and adds
    `userRestart` = {`state` ∈ {`none`,`inProgress`,`complete`}, `id` (UUID or null)}; `quarantine` still
    counts every manifest. The same reply carries `communityRows` = {`state` (its OWN reading, not a copy of
    `sharedDbIncarnation.state`: `absent` = the original community.db is absent; `unreadable` = the copy,
    the before/after sha256 check, open, quick_check or a row query failed; otherwise `present`),
    `authorityTable` (bool), `authority` (every
    row of `SELECT * FROM auth_authority WHERE id=1`, possibly zero or several, column names as SQLite gives
    them; empty when the table is absent), `deletionPending` (every `{key, value}` of
    `SELECT key, value FROM meta WHERE substr(key,1,17)='deletion_pending:'`), `creationReceipt` (E9-2: the
    `value` envelope of every row of `SELECT value FROM meta WHERE key='creation_receipt'`; row count and
    format are judged by Dart, never by Kotlin)}, the last four null unless `present`. They are read from the SAME cache copy and connection as `sharedDbIncarnation`; every value
    is a typed envelope `{"t","v"}` with `t` ∈ {`int`,`text`,`null`,`real`,`blob`} from `Cursor.getType`
    (blob `v` = standard base64 with padding). Native neither judges nor filters them; Dart decodes each
    envelope to the type sqflite would return and interprets ONLY with the same pure functions its direct
    reader uses (`authorityFromRows`, `deletionPendingFromMeta`, and its existing creation-receipt reader
    for `creationReceipt`); the official-account-change pending is
    the same authority row (`phase=transitioning`, `transition_kind=officialScope`). If the list, sizes or
    sha256 of the original `community.db`, `-wal`, `-journal` differ before and after the copy, BOTH
    `sharedDbIncarnation` and `communityRows` are `unreadable` (size alone is not enough). Envelope parity
    fixture, read by both the Kotlin and the Dart tests:
    `packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json` (fake rows only; Kotlin must
    produce each `expected`, Dart's direct sqflite read must equal the decoded envelopes; `deletionPending`
    order is not part of the contract). Raw rows never
    reach diagnostics, logs or reports. Left-over `cacheDir/transfer-incarnation-*` copies are deleted when
    the incarnation read starts and by the argument-less `transferSweepTemporaryCopies` (called by the
    local data wipe). The community copy is never a source, quarantine or upload input. (The v4.4 snapshot
    channels `transferRestartCommunitySnapshot`/`…Release` were withdrawn and do not exist.)
    (E9-2) Evidence version 2 has NO `cRowMismatch` and NO `personalAccountChange` key: native/OWNER
    never computes them (no value from a wrong source that a later reader overwrites). Dart computes the
    T2(b) C row from `creationReceipt` and the T4 rows from its existing personal readers (§6 T2, T4). The
    OWNER transfer reader supplies one value only, `creationRecordFamily` (the decisive OWNER creation
    record family: present/absent/unreadable, same names and listing rule as Dart `CreationScopeRecord`).
  - **Relink:** the quarantined connection/session keys force the first registration after a restart to
    be a takeover (`takeover=true`, server `superseded_previous=true`). The device signing key
    (AndroidKeyStore) is not moved, so the first upload after relink is signed with the SAME key
    fingerprint and the server accepts it (keys are bound to user + fingerprint, connection registration
    does not check the key, sequences are unique per session only; the `sequence-*` counters keep
    increasing). The server's uploaded list becomes
    `server_completed`, and the same report never makes a new server row. The phone owner record is not a
    shared key and stays.
  - **Open (contract owner choice, not decided here):** the control-wire form of the `recover()` refusal
    while `requested` (design §7 Q9).

## 7. Ownership / first vertical evidence / no new control wire

| Owner | Exclusive work and first integration |
|---|---|
| Kotlin native | NativeInstallation strict raw existing port+actual family version inspection;(F1) installation-ID/record pair check (no allocation restriction),original candidate/ledger activation lease check on bind. Preserve FirstCreationEvidence,never call mutating id/read for inspection. |
| OWNER | common CommunityStore creator/receipt-v2/new fixed no-backup record+strict snapshot/PublishPaths+backup/import boundary, and app_file_storage publication branch/PublishNoReplace. Fix record resolver/serialization and original stage-create cut FIRST. (F8) app_file_storage is shared by hunk per D238; see the hunk table below. |
| CONTROL Dart | Consume private OWNER source,existing wire scope/install mapping,ACTIVATING→SQL/external activated→native first bind ordering. Native/Dart owner lease handoff;do not substitute caller bool or a public summary. |
| Kotlin/OWNER/control integration | Real create→kill→restart at pre-open,stage creation,SQL commit,publish,SQL activated,external fsync,native bind/response. Same op/D or truthful Fault;grants before both activated0. Actual stored files,not scalar seed. |
| Swift/OWNER | Fix actual iOS identity/provenance root/exclusion/capability implementation support;no new nonce;until fixed no original_creation success from absence. |

(F8) app_file_storage hunk ownership (orchestrator confirms in the ownership table):
(a) `CheckedAtomicState`/`FirstCreationEvidence` write-free read functions (installation
ID strict read) = the Kotlin native owner (currently Muse b4f5db4a); rules are not
duplicated into NativeInstallation. (b) the record step before open in
`database_storage.dart` open = the D238 Opus open/lease hunk owner, calling ONE port the
OWNER exposes. (c) `NativeStorage.checkedState` allowed paths/lock list = the record
owner (OWNER). `DatabaseBridge.kt` dbConnect/dbBorrow/release notification and
`database_storage.dart` open/lease/helper scope = Opus (D238).

First tests: CS01 new personal creation before selection (control/RPC/206/shared
issuance0);CS02 PREPARED first stage cut zero/header/schema0;CS03 actual SQL commit/
publish cuts;CS04 SQL-only restore A;CS05 other-install C;CS06 reinstall B with and
without secure remnants;CS07 ACTIVATING/SQL/external/native-bind cuts;CS08 stale
prepared restore after activated;CS09 original reply loss;CS10 legacy successful
absence vs unknown/read failure/current receipt;CS11 healthy ExistingVerified without
receipt;CS12 no key/id creation in strict inspection;CS13 explicit import exclusion;
CS14 work log allocated the ID first, then A(v2 receipt restore)→Fresh0 and B→normal
genesis (F1);CS15 D228 crash between the adoption boundary and intake persist, and an ID minted by
another allocator between intake reads and the boundary → reused, not history (F2/R2);
CS16 pre-4.9 upgrade in three inputs: empty control file → first link succeeds and every
cut resumes the same adoption; valid never-bound v2.7.5 row → D244 path (CS21–CS24); v1
receipt → not D228 (F3/R1);CS25 old-source D2D (all files copied, no-backup empty) → T: quarantine+new genesis, no Fault (D247 variant: copied `community_native_work`/`attestation_spike` → still T, quarantined then reset);
CS26 new-source D2D (shared excluded by T1) → new genesis, file quarantine 0, shared catalog prefs keys quarantined then reset (D248: the earlier expectation "no quarantine" was wrong — it let the old phone's `community_processing_identity_v1` and other shared prefs become input of the new installation);CS27 C + bound ledger or
in-flight op → existing rows, not T;CS28 native/no-backup read failure → not T (Fault/recovery);
CS29 crash before manifest / mid-move / after move → same quarantine resumes, no double genesis;
CS30 same-phone D244 upgrade row → not T (D244 path);CS25 variant: the new phone first created
community_install.id/work logs itself → still T, first selection links;CS21 variants: a `bootstrap`
key left by v2.7.5's last process → accepted, and the native approval notice actually passes;
CS31 D246 accepted (v2.7.5-written incarnation, zero traces) → the actual first selection, Kakao login, consent and first link keep that D (Q3) (D250/D251 variant: only the §5.0 gate markers and app-start native work present → still accepted; D252 variant: Kakao login + consent record only, link/upload 0 → accepted);CS32 one
upload/consent/link trace → rejected (D250/D251 variants: one consent/selection gate value, an unknown gate value, a revision pair mismatch, one executed run, an unknown task, the post-revoke state with no context row (Q1); D252 variants: one link trace, one upload trace, a consent record with g1_seeded/reset_completed_at/local_revoke, an unknown consent-history key → rejected; S1 variant: server-only active connection → accepted, first link via user-confirmed takeover only);CS33 other-origin incarnation (lineage elsewhere, manifest,
transfer evidence, no D244 fingerprint) → rejected;CS34 any required read failure → rejected;CS21 D244 accepted: v2.7.5-shape never-bound row + zero traces → the actual first selection, Kakao login, consent and
first link (own writes are expected transitions, Q3) on the original row, row not deleted/overwritten (D250/D251 variant: only the §5.0 gate markers and app-start native work present → still accepted; D252 variant: Kakao login + consent record only, link/upload 0 → accepted);CS22 one trace (any single OWNER/
native/shared trace) → rejected;CS23 any required read failure → rejected;CS24 bound trace
(boundDbUuid/bootstrapVerified/reset/candidate stamp, or fingerprint missing/shape other) →
rejected;
CS17 never-bound new ledger + moved v2 DB → first bind0 (F5);CS18 plugin-only detach
after ACTIVATING/SQL activated → B resumes the SAME record with a new capability (F4,
4.8 cross);CS19 recovery source rotated S1→S2 → activation still checks S1 (4.8 cross);
CS20 successor op on an existing ACTIVATED slot only with programRef/verified B (F10).

creation-scope-fixtures.json lists required actual artifact tests/executors and
reference invariants ONLY,not a production reader or runtime verdict. Main60 (61 after E9:
case61 is the F7 restart; CS fixtures unchanged)/scalar schema remain unchanged. Kill inspection-calls-id,receipt-only-fresh,install-ID-only-
authority,missing-writer-default-absent,record-after-open,activate-after-bind,prepared-
rollback,restore-external-enrollment and new-op-on-retry. Every missing physical
adapter/cut is INCOMPLETE,not PASS. (F9) Each remainingGates item and each CS case not
executed on the actual adapter is INCOMPLETE and **release-blocking** for the platform
concerned; it is never closed as a known limitation, timeout, or neutral default. Path/record-format finalization and original
source/native lease composition are finite required implementation gates below.

Unfixed by audited code:OWNER no-backup record basename/family/resolver+exact encoding;
private native-port composition/activation lease registration/release;exact SQL-v2
parser/genesis write path;first-stage create→recorded file-identity interval;complete
backup/import exclusion entry points;iOS identity/root/transfer support. Fix in their
exclusive implementation files before claiming coverage. No new public $defs/RPC,
key generation, source nonce, or server protocol is needed. E9 F7 adds case61 and OWNER channel methods.

### Retained writer history and same-owner intake

Use the shared writer grammar for retained SQL and secure evidence. Ordinary
intake treats readable sharing history as positive. D370 retains readable history
when the Android owner is independently verified. Malformed rows, failed reads,
and unresolved transitions still block admission. The adoption transaction
rechecks the recorded writers in the current SQL snapshot. The existing unlink
and registration paths remain responsible for interpreting those secure records.

Prior catalog replay substitutes only a previously supported catalog digest
when comparing the original canonical read set. Always apply current ownership
and safety checks. Native origin pins and sealed observations keep their
original bytes.
