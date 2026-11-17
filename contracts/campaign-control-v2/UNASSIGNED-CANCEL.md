# optlink-4.4 — original unassigned ticket cancellation

Choose (a): extend existing cancelUnaccepted, endpoint0/business24/channel12.
Old {handle} branch is unchanged; all other definitions,numbered60 [E9: +case61, see CREATION-SCOPE F7],key vectors and
intake catalog/hash are unchanged. Only exact args_cancelUnaccepted is extended.

## Actual cause / minimum host support

The normal Dart collector checks pending and does not finish past it. Actual cause:
worker8min deadline or WM onStopped queues production session.stopAdmission on the
SAME serial,which closes admission while Dart remains alive. Dart already has its
issued work ticket but has not assigned it. Ordinary work stage remains forbidden;
producer.current then pins native close. Raw finishOwnedScope is NOT a valid substitute
for reproducing a normal collector race. Detached session is a separate denied case.

Kotlin host adds test-only {op:"stop_admission"}: invoke ORIGINAL NativeCompletionSession
stopAdmission through the actual session serial,return actual memory/ledger snapshot.
No verdict,bool-finish,forced closure,clock timeout retirement or engine destruction.
Worker/Robolectric tests separately trigger actual deadline/onStopped callback ordering.

## Wire / two bound phases in the SAME endpoint

Existing cancelUnaccepted({handle}) follows unchanged assigned-request semantics.
New strict mutually exclusive variant:
- cancelUnaccepted({ticket:<full original ct2 ticket>,unassignedPhase:"cancel"})
- cancelUnaccepted({ticket:<same ticket>,unassignedPhase:"ack"})
No handle/command/new ID/expectedNext. No other RPC signature or response definition
changes. Cancel returns existing transportReply:
{disposition:"Cancelled",grant:false,accepted:true,ticket:<original>,intentState:"retired"}.
Ack returns the same shape with disposition:"Acked". accepted=true means the cancellation
phase committed,NOT business execution. Exact retries replay cached original response
per phase. Existing error codes suffice; no new enum/error endpoint.

## Native predicate / atomic race

Authenticate actual attachment/session/root/epochs/producer capability/ct2 signature
and original consumer tuple. Exact producer.current must be that ticket. Native itself
must know unassigned: no assignedSeq and no matching staged head/receipt/committed
result. A different producer's head in the shared lane is not this ticket and must
not be overwritten. Existing same-app private source ownership boundary still applies:
copying an entire ticket from another Dart object is not independent heap identity;
private API must enforce original consumer,while altered signed tuple is native-denied.

Cancel atomically retires this producer intentOrdinal,clears current and records ONE
bounded pending-unassigned-cancel marker in that existing producer/lane row. No new
row,sequence,head,r2 handle,business receipt/body/result/effect/grant. issued unchanged;
lane acceptedThrough/nextSeq unchanged. Cache stores ticket/digest once and reconstructs
constant replies;no unbounded receipt history/no increased limits. New issue in this
producer/lane is blocked while cancellation unACKed;other producers remain separate.

Same serial/storage transaction arbitrates cancel vs stage/execute:
- cancel wins: ticket retired;late stage/execute cannot allocate or grant0.
- stage/assigned wins: ticket variant InvalidTransition(accepted=false),no retirement.
  Resolve ORIGINAL ticket to the assigned handle,then existing handle cancellation +
  consume/ACK if unaccepted;accepted result must be consumed/actual resources cleaned/
  ACKed. Never discard a committed result as cancelled.
- inconsistent/unproven state: UnknownDisposition/Fault,never guessed unassigned.
Foreign root/session => Foreign/CompletionMismatch;wrong producer/consumer/nonce/capability
=> Foreign/IntentOwnerMismatch;old epochs => Stale. Exact original cancellation cache
is the only retired-ticket path that may confirm this cancellation;generic Retired
cursor is not evidence an assigned request was cancelled by this variant.

## ACK / reply loss / collector closure

No assigned business outcome exists,so consumeRequest/ackRequest({handle}) are NOT
used for this variant. Original consumer first receives definitive Cancelled and
registers its local no-reservation/no-business-run/no-native-effect disposition,then
calls this endpoint's ack phase. It still joins any real preparation/SQL/children:
cancelling a ticket does not close unrelated actual work or fabricate body completion.
Early ack without exact committed cancellation is InvalidTransition. Ack atomically
removes the pending cancellation pin and keeps a bounded acked replay cache until
next successful issue on that producer/lane or actual root closure.

Cancel/ack caches bind canonical ENTIRE ticket+phase. Same phase/same payload returns
the original response,including after phase advance. Same phase/different ticket or
extra content rejects. Ack is a DISTINCT permitted phase,not a changed cancel replay.
After ack and next issue collects the acked cache,late old calls receive Retired
while the original root lives (closed/detached session errors after closure),not new
cancellation confirmation/grant. Old ordinal fencing never goes away. A legitimate
source cannot advance to a new ticket until this cancellation and ACK are confirmed.

Native root close requires current empty AND pending cancellation0 plus all ordinary
heads/receipts/queues/resources/refs actually ended. Cancel alone clears current but
unACKed marker pins finish;ack removes that final ticket pin. Correct sealed collector
waits definite ack/actual joins before finishOwnedScope,so an unknown reply cannot
lose its replay evidence by closing the root. Cancel/ack response loss keeps original
local obligation;retry SAME ticket/phase,never delete local pending or issue new IDs.
Confirmed rollback preserves original current;ambiguous commit accepted=null stays
unknown until exact replay resolves. Actual ProcessGone recovery remains separate.

Live closing permits both cleanup phases for original ticket without opening fresh
work issue/stage. No detached/foreign-session bypass. Normal collector proof is NOT
made public or weakened to recreate the failure. No forcing WM success/engine teardown.

## Executors / actual supplement

unassigned-ticket-closing is mandatory additional evidence for existing5/10/29,NOT
new numbered case. Android native transaction/binding/race plus actual Dart sealed
source/collector evidence are BOTH required. iOS is actual supported existing engine
lifetime cleanup,NOT one of D227's13 automatic-recovery deferred cases;no WM feature
is added. Native close-before-Dart-cancel order must use stopAdmission host action.

Required: issue→actual native stop→ordinary stage denied→cancel commit(current0,
pending1)→original local disposition→ack(pending0)→actual join→finish closed;assigned
and execute winners reject ticket variant without losing result;foreign identities;
cancel/ack response loss and rollback;changed replay;late stage/execute0;sequence delta0;
root/producer0 after real completion. No fake expected value reaches native adapter.
Missing host action or orderly-disposal race evidence is NOT_IMPLEMENTED/NOT_RUN,
not raw-finish proof or PASS. Required code consumers:

| Consumer | Impact |
|---|---|
| Kotlin | Decode handle OR ticket+unassignedPhase;actual auth/unassigned tx predicate,bounded cancel/ACK marker/replay,root pin,new-issue guard,host stop_admission and production stop callback tests. |
| CONTROL Dart | Private original intent.cancel resolves unassigned without _prepare/stage;retain ticket,definitive Cancelled then ack,unknown retry;collector joins pending until ack. Existing assigned handle route unchanged. |
| Swift | Same decoder/state/replay/root-lifetime rule and actual engine/session closing tests;not deferred by D227. No Android Worker introduced. |

All use existing Cancelled/Acked/RetiredMine/error envelopes. Missing/unknown phase or
both handle+ticket is Invalid,no fallback. D229 diagnostics never dump ticket/capability/
nonce/session/consumer IDs;method/phase/outcome fixed enums only.

## optlink-4.5 L2; L1 explicitly unresolved [superseded: L1 resolved by ENGINE-ORPHAN.md §5, optlink-4.9 (D236/D240)]

L1 is resolved by ENGINE-ORPHAN.md section 5 (optlink-4.9): after production detach and
actual rundown, a bootstrap-only root's pendingCancel/acked cache/proven-unassigned current
get native source_lost disposition (never Acked). Live sessions keep original-consumer ACK.

L2 permits ONLY authenticated exact-current closing work issue re-observation:canonical
current minus ONLY intentTicket equals whole original issue args,then original IssuedMine
is retransmitted. No current/different identity passes0;fresh issue/stage remains denied.
See CORRECTION-45.md for issue-commit/reply-loss→stopAdmission→requery→cancel/ack ordering.
