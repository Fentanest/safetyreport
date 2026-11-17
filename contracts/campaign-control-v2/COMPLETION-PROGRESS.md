# optlink-4.6 — original completion progress and terminal-result delivery

This P1/P2 correction supersedes item5 delivery/termination wording in4.5 only.
Business24/client→native RPC12/native callback1 unchanged. Existing callback method
completionProgress gains optional terminalResult;its ACK gains ResultReceived.
All other old definitions/numbered60/key vectors/catalog68 remain unchanged. [E9: +case61, see CREATION-SCOPE F7]
L1 engine/source-loss disposition remains UNRESOLVED;no new orphan recovery. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

## Binding / first arming / ownership of scheduling

Native memory owns original sessionId/engineId/runId and positive monotone revision.
Dart installs its private listener BEFORE FIRST original completion attempt. Native
serializes first baseline arming BEFORE FIRST pending decision in the same ordered
boundary. Progress before baseline is seen by that first attempt;progress after
baseline is dirty,including between arming and pending. Never set baseline after
observing Pending or reset baseline on retry. Listener registration creates no DB/root.

Ordinary event:{kind:completionProgress,protocol:2,sessionId,engineId,
runId:null|UUID,revision}. ACK:{kind:completionProgressAck,same original identity+
offered revision,disposition:Received|Ignored|Closed|ResultReceived}.
Native source binding,not caller IDs,owns this mailbox. Foreign event never wakes
original completion. Dart atomically records pending max revision AND acquires
reentry scheduling responsibility BEFORE Received. During active→idle it transfers
pending to scheduled work atomically;seen+ACK+drop-because-busy is forbidden.
Handler never awaits sendWorkerFinish or another native round trip before ACK.

## P1: exactly one genuine terminal progress transition

Actual non-finish queue completion/decrease,native ref/resource decrease,first
original handle/unassigned ACK mutation,ordinary resource close or real stopAdmission
may advance revision. Duplicate ACK/cached replay/repeated stop/timer do not.

The first successful original workerFinish transition storing finishReply (and the
corresponding foreground final completion transition) is genuine terminal progress
exactly once,even when no control root/reference remains. Publish its revision after
the transition;a cached retry,failed finish or its task dequeue never produces
another revision. finishPayload stored with finishReply absent is NOT this success.
Worker inner finishOwnedScope is NOT final worker completion;only workerFinish's
first finishReply qualifies as that worker's terminal result. Foreground uses its
actual final closureReply. Existing source joins/native checks still decide success.

Inside ledger tx record hints only;rollback discards them. After successful commit
and ledger monitor release,update original memory mailbox and dispatch asynchronously
OUTSIDE session serial/locks. No ledger→session lock/callback. Native terminal
reply+original packet binding+result-delivery obligation must be recorded atomically
with its terminal transition,before the RPC result may escape. Callback/ACK/delivery
bookkeeping is outside counted owner-work queue and cannot cause queued>1/self-progress.

## Ordinary delivery / revision ordering

One latest coalesced revision and one logical in-flight event. Received acknowledges
DELIVERY AND SCHEDULING RESPONSIBILITY ONLY,not finish-result receipt. ackThrough(r)
never clears latest r+1 when r+1 arrived while r was in flight. Duplicate ordinary
event ACKs again without another finish call;unseen revision schedules at most one
single-flight original operation replay with SAME fixed packet/nonce/proof.

Dirty event uses SAME revision with delivery intervals250ms→1s→5s maximum. Bounded
means maximum interval+one logical in-flight,NOT attempt limit:never discard dirty
after N losses. A lost callback/ACK or permanently pending invocation Future may
expire that DELIVERY ATTEMPT only;generation fencing ignores stale completions,
reoffers same immutable event and retains original responsibility. No finish/state
query/revision/grant comes from this timer. Transport retry cannot become owner work.

## P2 chosen mechanism: direct immutable cached terminal-result delivery

Use the SAME callback with optional terminalResult:
{completionKind:worker|foreground,packetDigest:SHA256(UTF8 canonical ORIGINAL
workerFinishArgs|args_finishOwnedScope),reply:EXACT cached workerFinishReply|
ownedScopeCompletionReply}. Worker runId is UUID;foreground runId is null. No
terminalResult until that ORIGINAL result is actually committed. It carries no
new proof/grant and authorizes no operation. No public cache setter/lookup endpoint.

Native terminal transition binds terminal revision,original immutable packet digest,
reply and original session/engine/run BEFORE returning its RPC result. It pins this
resultDeliveryPending independently of ordinary event ackThrough. First terminal
event and every delivery retry carry the SAME terminalResult/revision;do not turn
an already offered ordinary revision into a different payload. Later genuine progress
may advance ordinary latest without overwriting the pending terminal result binding.
Maintain its separate memory slot under the same one-logical-in-flight dispatcher:
send the pinned terminal result until confirmed,then latest ordinary dirty if relevant.

Dart private original source checks kind/session/engine/run,canonical packet digest,
completionId and exact reply semantics against its own fixed packet;never constructs
a new packet or assumes receipt from callback identity alone. Before Received it
owns the scheduled terminal-result handoff. The handler enqueues that result to the
original completion source WITHOUT invoking sendWorkerFinish;application runs after
handler returns/active attempt settles. Busy cannot discard it. Actual native terminal
result cannot bypass source join:the original packet was produced only after that join.

After original source accepts/applies the matching result exactly once,it records
terminal receipt in memory and returns ResultReceived on the next SAME result event
(or immediately if already applied). Received does NOT clear resultDeliveryPending.
Closed also does NOT clear it. Only authenticated ResultReceived for the actually
offered pinned terminal revision clears that responsibility. Ack of r cannot confirm
a different terminal r+1;ordinary event cannot yield ResultReceived. Native needs
no synchronous callback into Dart to verify this:it compares its offered result
binding;Dart receipt is responsibility of the original private source.

If ResultReceived itself is lost,native redelivers SAME result;Dart terminal dedup
binding reACKs ResultReceived without reapplying/reterminating/reissuing a finish.
Retain that minimal source binding/handler until normal original native delivery
teardown,not merely unsubscribe from ordinary progress. Concurrent/later RPC success
and event result dedupe to receipt1/termination1;late RPC error cannot change terminal
back to Pending. No new teardown is justified solely by native finishReply existing.
External engine loss remains L1 and never synthesizes receipt. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

Chosen over timer-driven cached RPC requery:the old event has no indication that a
terminal result exists,and requery could enter fresh finish when it does not. Direct
copy of a committed reply gives a narrowly checkable delivery-only operation;it
needs just one optional event field and ACK enum value. A new endpoint/subscription,
state polling or timed sendWorkerFinish was not selected. This is transmission of
an already final result,not retrying an unresolved decision to hide its failure.

## PureFault/Pending and root/worker lifetime

With NO committed terminal result,PureFault/CompletionPending/local attempt exhaustion
still waits for real source/native progress. No terminal-result timer/lookup/fresh
finish applies there. Actual Dart source completion uses its private listener.
Native progress is not proof that Dart Future/SQL ended. Deadline8min/onStopped may
produce real stop progress;never forces completion or a new run. New engine's null
pendingWorkerFinish is not recovery.

scopeClosed/root.closed/producer0/never-attached MUST NOT disable original memory
sink/needed serial:worker can have root closed+finishPayload stored+finishReply absent.
It remains progress armed then. finishReply present but source result unconfirmed
remains RESULT DELIVERY armed until ResultReceived. Foreground final result follows
same rule. No DB/root reopen. Engine/channel unregistration may stop transmission
without releasing resources or claiming completion;engine-loss handling stays L1. [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

## Actual test facade / platforms / mutations

Host uses actual production serial task hold/release latches and real event sink/
ACK/drop control. Release must not wait behind held serial/stdin. Injecting counts,
Pending/revision/completion bool is forbidden. Test arm before/after actual decrease
and pending decision;r in-flight+r+1+late r ACK;active→idle handoff. Native and actual
Dart source evidence both required,not fake verdict/PASS from asset validation.

Test root already closed→finishPayload stored→Pending→changed packet rejects→actual
queue progress→first finishReply stored→RPC reply lost. Then terminal event Received
while its source handoff is held;finite series of cached RPC responses lost too;
release handoff/drop any finite terminal events/ACKs (including a hanging callback
Future). After loss ends original packet/result receipt1/termination1. Terminal
transition revision1 only;delivery new revision/business/grant/fresh finish0. Also
cover original RPC result first,late error after event receipt and ResultReceived loss.

PureFault/Pending absent terminal result:finish timer0/state polling0. Mutations
scopeClosed-disarms,Received-discards-result,old-ACK-cleans-new,arm-after-pending,
ACK-before-scheduling,delivery-reexecutes-finish,retry-budget-drops-dirty must fail.
Existing supported iOS lifetime is ACTUAL,not D227's13 auto-recovery deferrals.
SR_U2 receives no identities,digests,reply payload or packet;D229 remains unchanged.
