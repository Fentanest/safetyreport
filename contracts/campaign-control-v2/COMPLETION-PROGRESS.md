# optlink-4.5 item5 — original completion wakeup

Existing v2 MethodChannel native→Dart callback method completionProgress;new strict
event/transport-ACK definitions only. business24/client→native RPC12 unchanged,+1
NATIVE CALLBACK. Client invoking completionProgress as a native RPC is Unsupported;
it is not an admission/query/finish/proof endpoint. Native event grants NOTHING.

## Binding / subscription

Native session memory owns sessionId/engineId/runId and monotone positive Int64
revision. Dart installs its private callback/listener BEFORE FIRST sendWorkerFinish/
owned completion attempt,including source/native pending collection. This installs
no control DB/root/status request. Native FIRST arming captures the current revision as baseline without an event;
only genuine POST-ARM progress becomes dirty/caught up if pending. Retries never
reset that baseline or discard dirty progress. This prevents historical revision
from causing a no-progress retry.
Worker unused-control still uses memory binding,no native control bootstrap.

Event:{kind:completionProgress,protocol:2,sessionId,engineId,runId:null|UUID,revision}.
Return:{kind:completionProgressAck,same identity+offered revision,
 disposition:Received|Ignored|Closed}. IDs are NEVER source permission/diagnostic fields.
Foreign session/engine/run is ignored without waking original source. Multiple engines
are separate native memory contexts,not old-session transfer to a new engine.

## Real producers only

Advance revision on actual non-finish task queue completion/decrease,actual native
ref/resource decrease,first original ACK mutation,or actual stopAdmission transition.
Real closure dropping native refs can count;cached result retransmission cannot.
Failed finish/retransmission's own task dequeue,duplicate ACK without mutation,stop
already applied,timer elapsed do NOT advance revision. FinishPending/errors themselves
never manufacture progress. Actual Dart raw/source/cleanup completion additionally
uses its private source listener;native progress never proves that Dart Future ended.

## Delivery / last-event loss

Native keeps only latest revision,one in-flight event and last acknowledged revision;
memory only,no persistent history/new worker. Individual IPC notification is best-effort;
the mailbox is level-triggered and retains DIRTY latest revision until actual matching
Received ACK. Lost event/ACK is retried with SAME revision using bounded delivery
backoff250ms→1s→5s cap while original engine/channel is live/available. This is EVENT
DELIVERY retry,not state polling or a finish timer. A timer cannot advance revision,
declare readiness,change packet or grant. Coalesce intervening real progress.

Dart ACKs duplicate already-seen events too,so lost ACK does not repeat finish. Native
accepts ACK only for actual original binding/offered revision;foreign Ignored cannot
clear original mailbox. Closed can disarm only if native's actual terminal condition
also agrees,never because a caller says resources closed. Actual engine/channel
unregistration disables delivery without releasing native resources. Permanent
unavailable transport/engine disappearance belongs to UNRESOLVED L1;no guarantee of
recovering a dead source is invented. With live available transport and transient
loss,the final dirty revision cannot vanish merely because no later event occurs.

Arming/catch-up never creates revision. Baseline revision is not a progress event;an already
seen revision never restarts finish. If an event arrives while an attempt is active,
Dart stores max pending revision and ACKs immediately,then schedules at most one
single-flight re-entry after that attempt settles. Native posts event dispatch and
processes ACK without synchronously waiting under session/ledger locks. Dart handler
MUST NOT await sendWorkerFinish before returning transport ACK (deadlock/busy loop0).

## Original packet / errors / final success

Wake means retry SAME original completion operation. Preserve its candidate and
completionId;once original sealed proof/packet exists,byte-equivalent packet is
fixed. No new nonce/proof/session or bypassed source join. Before proof exists,the
same original collector still must finish actual preparation/SQL/children/cleanup.
Per unseen progress revision,one single-flight retry;no-progress/duplicate/foreign
revision retries0. After actual final finish ACK success,Dart unsubscribes and marks
original operation terminal;late event callbacks ACK/ignore without retransmission.
Native actual ref-drop success may wake a lost closure reply to retrieve the SAME
cached result. Cached replay itself produces no new revision.

Pure Fault/local3-attempt budget exhaustion remains original pending until real
source/native progress;elapsed time is not recovery evidence. If progress triggers
another still-Fault result,wait for the next genuine progress,not endless self retry.
The8min bound/onStopped calls original stopAdmission and can produce real progress;
it is NOT completion,engine teardown,permission or new WM/Dart run. Its old packet/
resources stay original. New engine's pendingWorkerFinish=null is not recovery.
L1 engine-loss/source-lost rundown scope remains pending;this event cannot ACK its
cancel marker or dispose its participants/permits.

## Test facade / actual platforms

Kotlin host needs actual production-serial task hold/release using latches,actual
progress sink+ACK/drop observation. Do not inject queued count,revision,Pending or
completion bool. Release/control facade must be dispatchable without waiting behind
its own held serial task or blocked synchronous stdin RPC;use asynchronous test
scheduling/out-of-band latch release. Arrange real tasks around actual finish so
queued>1 causes genuine Pending,then release actual task and observe actual producer.
Route native events to Dart listener,not a fake verdict;observe dropped event/ACK
and retained mailbox. Production Worker callbacks are separately verified.

completion-progress-wakeup supplement: deferred→real task/ref progress→same packet
success;no event/no new revision→retry0;duplicate/foreign/after success→retry0;lost
last event/ACK eventually wakes original once;finish-failure self-progress0;deadline
not forced complete;handler never awaits native round trip. Actual native mailbox
AND actual Dart listener/collector required;missing adapter evidence is INCOMPLETE.
iOS supported original session lifetime is ACTUAL,not D227's13 auto-recovery cases.
Basic callback decoder/plugin/build support required;no Android WM feature added.
D229 SR_U2 excludes event identities/payload;fixed kind/outcome/revision counts only.

## Producer lock/commit boundary and fixed workerFinish packet

Candidate code sites:NativeCompletionSession.submit finally actual queued decrease;
CampaignControlV2.releaseCallbackReference actual ref decrease;post-commit original
handle ACK/unassigned ACK pin reduction;ordinary end/permit actual close;real stopAdmission.
Inside ledger transaction only record a hint. Offer it AFTER successful commit and
ledger monitor release;dispatch native→Dart asynchronously OUTSIDE session serial/
locks. Do not newly acquire session lock or invoke notification under ledger lock.
Rollback gives no progress. Source callback ACK/delivery retry are small mailbox-only
bookkeeping OUTSIDE counted owner-work queue,not new queued>1 blockers or producers.
Finish attempts/retries/notification housekeeping never recursively generate progress.

Kotlin must test workerFinish stores fixed finish value THEN throws CompletionPending
when queued>1:changed outcome/packet is rejected,stored value unchanged,actual task
progress wakes SAME original packet to success. This is a required regression,not
proved by a generic finish retry. Native+actual Dart listener evidence both required.

## Worker terminal is NOT control-root closed

Actual Kotlin2d62d88e serial test reaches scopeClosed=true/root.closed=true AND
finishPayload stored/finishReply absent with workerFinish STILL Pending. Never stop
progress producers,mailbox/delivery or the serial/sink needed for retry merely on
scopeClosed,root.closed,producer rows0 or never-attached control. Preserve the original
memory session/engine/run after attachment removal without reopening root/DB.

Worker subscription terminates on actual original WORKER finish completion and source
final ACK/engine teardown,not control finishOwnedScope. A Closed transport event ACK
cannot disarm while actual worker finishReply is absent/pending. Foreground waits its
original completion ACK/actual disposal too. Source unsubscribe occurs only after
outer sendWorkerFinish succeeds,not after just control closure. Engine/channel loss
stops delivery but does not synthesize worker completion;L1 remains undecided.

Required saved-finish Pending test explicitly has controlRootAlreadyClosed=true,
workerFinishStillPending=true,then real queued-tail completion must emit wake and
same packet retrieves original finish ACK. Suppressing by scopeClosed must fail it.
