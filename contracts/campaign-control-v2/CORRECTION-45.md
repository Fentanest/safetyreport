# optlink-4.5 — five scoped corrections

Existing control wire definitions,including args_cancelUnaccepted,stay unchanged.
Add ONLY completionProgressEvent/completionProgressAck definitions for one native
callback. Business24/client-RPC12/numbered60 [E9: +case61, see CREATION-SCOPE F7]/key vectors stay. Source catalog changes
ONLY by the capture
retry reader/exclusion and related hash/count. L1 is UNRESOLVED: engine-loss recovery
scope is a user decision pending; no source-lost pin disposition is defined here. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

## L2 closing original issue re-observation (no wire change)

Actual order:issueIntentTicket native commit→reply lost→worker deadline/onStopped
same-serial stopAdmission→alive Dart lacks ct2 ticket. Its SAME original issue args
must be usable to retrieve the current ticket before4.4 cancel/ack. Normal collector
still does not ignore pending;work stage/fresh issue remain closed.

Read-only guard authenticates actual attachment/session/root/epochs/producer capability.
It passes closing WORK issue only when canonical(native current with ONLY intentTicket
removed)==canonical(COMPLETE original issue args). Inner issue authenticates its
actual caller too and returns original IssuedMine/current ticket. Current absent or
any consumer/nonce/ordinal/capability/root/session difference passes0. Allocation0,
ordinal delta0,grant0. No subset/default matching,no new ticket/current replacement.
Existing settle cleanup allowance is unchanged. Re-observation is not a work stage.

closing-issue-requery supplement: actual issue commit/reply-loss→stop_admission→exact
requery returns SAME ticket→cancel/ack;negative absent/altered fields reject and lane/
ordinal unchanged. Kotlin7ab34e01 guard isCurrentIssueReplay uses exact current-minus-
intentTicket equality under ledger read admission;no fake host verdict. Swift equivalent
existing lifetime is actual,not D227-deferred.

## L3 capture retry is a personal intention,not sharing evidence

Actual code:sync_engine:1687–1690 records capture_pending BEFORE localDraft.hasKnownGrant;
recordCaptureIntent(capture_retry_store:219–231) has no sharing gate. queueRatingRecapture
(sync_engine:1434–1450) follows government rating confirmation(rating_service:248–259)
without sharing gate. photo reason is emitted from maintenance_service:278–292 catch
without sharing gate;refreshFineEstimateFor may return/throw without a prior share-only
condition. Therefore neither photo_backfill_capture_failed nor rating_confirmed_refetch
proves selected sharing. Comments saying 'shared estimate' are not exclusive predicates.

Add required raw reader file.capture_retry→sharedJournal:Documents/community_capture_retry
.json legacy list AND .events-v1/*.json add/ack plus publication remnants. Recognized
personal-only supported frames/reasons capture_pending/photo_backfill_capture_failed/
rating_confirmed_refetch are neutral EVEN NONEMPTY. No native-bound/history assertion
from filename,source_report_id or reason label. Empty/acknowledged personal frames also
neutral. Unknown extra binding/proof fields,unknown reason/format,incomplete publication,
malformed/unreadable rejects;not silently neutral or guessed positive. Read ALL original
records,no active-ID folding hiding unknown ACKs,no add/remove/retire/migration side effect.
Actual _records/addIntent paths can retire ACKed records;do not call mutation loaders.

Existing67 sources/predicates unchanged,ONE new mandatory reader68 and neutral exclusion8;
wire14/version1 unchanged. Raw reader omission/failure rejects;recognized personal retry
is an explicit neutral control. This file alone cannot authorize sharing or publish.

## Q-a programRef / Q-b independent entry epoch

Private publication entry/record.programRef is:
{recoveryId,sourceCheckId,candidateEpoch}. Native private coordinator issues it by
projecting the ACTUAL held RecoveryPlan/publication authorization,not caller strings.
Persist the publication-authorizing ORIGINAL sourceCheckId in plan BEFORE entry/publish.
It never follows the rotating current challenge/checkId after notice application.
Replay/crash re-entry compares that original pinned ref plus op/stage/target/epoch.
CandidateEpoch MUST match native original plan's UUID. Same recoveryId alone is not enough.

Some existing sequencing creates a gated candidate before source semantic validation:
only an actual native plan's explicitly candidate-publication-only authorization may
bind its reserved issued sourceCheckId for that limited physical step. This is NOT
source verification/business grant;normal gate stays0. If the native plan cannot
actually authorize the step yet,it waits;no caller may fabricate authorization or
wait on ordinary business admission. Legacy branch needing source evidence first
keeps that order. Once sourceVerified advances IDs,the ORIGINAL authorization remains
pinned for that SAME publication;revoked/replaced plan does not authorize re-entry.

PublishEntry.epoch is independent original publication-journal Long allocated ONCE by
its original publisher/phase writer under actual ownership before PLANNED. CandidateEpoch
is native UUID. They are NOT equal/hash-derived. Persist immutable mapping(entry op/
epoch/stage/target ↔ held plan/ref/candidateEpoch). Retry cannot issue a new entry epoch.

programRef is nullable ONLY for a positively known original NON-CONTROL personal
coordinator creator. Native/creator knows fixed target scope/namespace,not caller's
null/boolean. Control candidate without matching programRef refuses before mutation.
New private publish journal format2 carries explicit programRef(null personal);old
control record missing binding is preserved/refused,never inferred personal. Old personal
entry is usable only through original verified creator/op/receipt/target-lock path.
This is storage journal/typed-port correction,NOT an added control wire field.

## Owner proof③: conditional agreement,actual checks required

HeldStateLock.check wrapper is compatible ONLY from app_file_storage's private factory
wrapping the original actual held object. No public no-op implementation/verified bool/
owner string as authority. ownerId is display lineage only. Existing Exchange token,
when present,is checked against actual registry/original owner and correct target.

Check the owner at entry, immediately before the namespace change, before each
durable phase commit, and after directory fsync. For Android control, hold the
campaign and target OS locks while checking the exact PLANNED stage and that the
target is absent, renaming, verifying the target's device, inode and hash, and
syncing the directory. A matching target with its stage gone can resume a
PLANNED control entry. Personal publication retains the link/unlink checks.
At PUBLISHED, require the original single-link target identity and allow changes
to content from ordinary use.
Callbacks only write their original journal,no ledger/session re-entry.

Personal creator without Exchange needs actual PRIVATE original creator+journal op/
receipt lineage+real target OS lock+live captured channel registry. isAttached/engine
alive alone is NOT storage rundown/ownership proof. Detach must serialize with actual
queued IO/rundown;losing owner halts/preserves rather than completing by boolean. Scope
selection is native/creator-owned. These conditions strengthen OWNER's proposed③;
its engine-only reading is not accepted.

publication-program-binding supplement covers missing/wrong control ref,original vs
rotating checkId,candidate mismatch,null personal spoof,no-op proof,owner loss at commit/
fsync,alias replacement and correct original reentry. Personal creator tests actual;
iOS auto-control remains D227 deferred. OWNER alone edits app_file_storage;Kotlin consumes
actual typed proof/entry/phase writer. No recovery-program authority is minted by JSON.

## Item4 — terminal state versus original cleanup confirmation

SAME rule for participant AND permit. Native ending a reservation/closing a Granted
permit on stop/revoke/expiry is not original source cleanup acknowledgment. Allocation
receipt consume/ACK collects transport history only;it cannot erase that resource's
original cleanup obligation. Foreign is NEVER a cleanup-success interpretation.

participant.originalEndConfirmed startsfalse. Native Reserved→Ended(never_entered)
keepsfalse. Only authenticated original ordinary end/finishDriverWithoutPlan,with
applicable actual preparation/latch/children/native checks,sets true in SAME execute+
result transaction. If already native-Ended and original checks pass,return Ended and
record confirmation. GC requires terminal+confirmed+all refs gone,not mere allocation ACK.

permit.originalCloseConfirmed startsfalse. Native Granted→Closed on stop/revoke or
protected expiry keepsfalse. Original applicable abandonWrite(granted/never-entered),
actualTxnEnd(actual entered SQL ended),or closeProtected(original protected source
suppressed/joined or actually closed)returns Closed and records true in SAME execute+
result transaction even if already native-Closed. Entry observing Closed is not that
cleanup call. Existing kind/owner/state checks and actual-source termination remain;
no boolean/native-state assumption can fake completed SQL. InUse remains live until
actual end. Other session/root/producer/consumer cannot confirm.

Before original confirmation the terminal row remains. After confirmed response,its
head/receipt/result/cleanup references still pin through original consume/ACK;reply/
ACK loss resolves SAME intent and cannot create a new cleanup identity. Native-only
flags are never public caller proof fields. Old absent flags stay unknown/unconfirmed.
ProcessGone is a separate actual OS-termination startup basis;TTL/detach/WM success is
not. DB reset fence/bound/target stay unchanged. L1 source-lost internal same-process
recovery remains UNRESOLVED;this item does not invent it. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

| Existing case/harness path | Correct contract expectation / needed runtime change |
|---|---|
| 30/32 Reserved driver rejected under Held stop | Before confirmation row retained;original ordinary end/finish returns Ended,then ACK+no refs allows0. Foreign is NOT never-entered cleanup proof. |
| 34 Granted business auto-Closed by stop | Keep permit until original abandonWrite→Closed confirmation+ACK. No allocation/stop ACK immediate GC. |
| 34 protected Granted expiry | Same row retention;original closeProtected→Closed after source suppress/join. |
| 19/44 raw lifetime/root soak | Keep actual SQL/children until end;all original cleanup confirms/ACKs before final0. |
| 33 genuinely unknown handle / already-original-confirmed and collected old handle | Existing Foreign/terminal observation remains valid ONLY after required cleanup,not a substitute for it. |

Numbered60 objects stay unchanged. Required supplement original-terminal-cleanup-
confirmation adds these exact pre/post flags,wrong-owner,reply/ACK-loss predicates.
Harness assertions using Foreign immediately after AUTOMATIC terminal GC must change
to retained row+original Ended/Closed,not weaken product ownership. iOS existing
resource-lifetime behavior is actual,not D227-deferred. Kotlin48394ea7 participant
repair matches;Granted permit observation needs the same principle and subsequent
implementation/tests. This contract item is not a claim that permit product repair
or real future integration already passed.

## Item5 — completionProgress native→Dart wakeup

COMPLETION-PROGRESS.md is normative. Existing v2 channel native callback1,strict memory
session/engine/run+monotone revision;client RPC12/business24 unchanged,new definitions2.
Real progress only,no finish failure/retransmission self-progress. Dirty latest mailbox
+callback ACK+bounded SAME-event delivery retry prevents transient last-event loss;
this never polls state or retries finish by time. Original private Dart listener is
installed before first attempt,single-flight per new revision,same packet,success
unsubscribe,foreign/late/duplicate retry0. PureFault stays pending until real progress.
Actual serial hold/release host facade required,no fake queue/Pending/completion bool.
8min/onStopped is real stop progress,not finish;L1 engine loss stays unresolved. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)] iOS
existing lifetime actual,not D227-deferred. New event needs Astra fixed-commit review.

### Item4 row-kind adjudication (Kotlin handoff18 rows)

| Row kind | Contract disposition / original call |
|---|---|
| participant Reserved | Native suppression Ended,false-confirm retained;original end/finish→Ended then cleanup ACK permits GC. |
| participant Running covered | Fenced/Revoking is not end;actual permits/children close then original end. |
| participant Running uncovered | Running+revokeRequested retains actual owner;ordinary actual end only. |
| participant Fenced/Revoking | No automatic Ended/GC;original authenticated end after checks→Ended/Busy. |
| participant Ended | Auto false retained;original true plus no refs allows GC;allocation ACK alone0. |
| business permit Granted | Stop/revoke/entry-denial Closed stays unconfirmed;original abandonWrite→Closed. |
| protected permit Granted | Expiry/entry-denial Closed stays unconfirmed;original closeProtected→Closed after source join. |
| permit InUse | Native stop/timeout never closes;actualTxnEnd/closeProtected only,abandon while InUse InvalidTransition. |
| permit Closed | Distinguish automatic vs original confirm;unconfirmed retain until original applicable cleanup+ACK. |
| ordinary barrier Held/Stale | TTL/takeover not confirmation;original releaseStop→Released confirms,refs/ACK then GC. |
| native_db_reset barrier | Existing strict native-origin quiescence tx may confirm own release;reset fence/actual participant join remain. |
| request_head | Native execute/assigned cancellation atomically moves to outcome receipt;not participant/permit confirmation. |
| operation_receipt | Original consume/ACK disposes that transport history only;resource original cleanup remains separate. |
| producer.current unassigned | 4.4 cancel retires/clears with pending marker;not actual unrelated work end. |
| pendingCancel/acked cache | Original ACK releases pin,bounded cache next issue/root close;L1 source-lost disposal unresolved. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)] |
| root stream/producer | Original source actual join and native rows/heads/receipts/current/pendingCancel0 under closure boundary;late closed ordinary Foreign legitimate. |
| bootstrap capability | Original verified/ActualEnd capability+consumer cleanup;engineId/helper/destroy not proof. |
| retired campaign tables | No live producer/cleanup grant;old data stays native intake history,not a new Foreign-as-success path. |

Specific runtime expectations to correct:CampaignBarrierRegressionTest.kt:38 Reserved
null must become retained Ended/false then original end=Ended+ACK→null. Port T03 Held
stop→original end Foreign becomes Ended (not a cleanup success cast). Actual recovery
stage producer can reach its cut after original Ended. Auto-Closed permit probes must
retain row until original Closed. Golden scenarios contain only case33 missingHandleError:
Foreign,which is a genuinely unknown/collected handle path;none fixes early-auto-GC
Foreign as successful cleanup,so numbered60 need NOT change and remain unchanged. [E9: +case61, see CREATION-SCOPE F7]

### item5 subsequent correction4.6 (P1/P2 only)

COMPLETION-PROGRESS.md now governs:terminal first commit counts once;Received alone
never confirms final result. Direct cached terminalResult+ResultReceived on the same
callback closes final-result loss without fresh finish/state polling. This overrides
4.5 item5 statements that describe every event as wake-only or Received as sufficient
to stop delivery. Items1–4 and L1 unresolved are unchanged. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]
