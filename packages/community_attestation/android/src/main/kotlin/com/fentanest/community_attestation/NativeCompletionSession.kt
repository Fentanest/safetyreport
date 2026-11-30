package com.fentanest.community_attestation

import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Original engine/worker memory binding. Its serial is shared by both native channels. */
internal class NativeCompletionSession private constructor(val engineId:String,val kind:String,val runId:String?,private val nativeTask:String?=null):CampaignOriginalCompletionSource {
    val sessionId=uuid()
    val serial=Executors.newSingleThreadExecutor()
    private val enqueueLock=Any()
    private val queued=AtomicInteger()
    @Volatile var closing=false
        private set
    @Volatile var scopeClosed=false
        private set
    @Volatile var detached=false
        private set
    @Volatile var rootWasEverAttached=false
        private set
    internal var boundLedger:CampaignLedger?=null
        private set
    internal var root:CampaignAttachment?=null
        private set
    private var binding:JSONObject?=null
    private var candidate:JSONObject?=null
    private var closureReply:JSONObject?=null
    private var finishPayload:JSONObject?=null
    private var finishReply:JSONObject?=null
    private var stopApplied=false
    private val completionMailbox=NativeCompletionMailbox(sessionId,engineId,runId)
    private class Task(var finish:Boolean=false,var replay:Boolean=false)
    private val currentTask=ThreadLocal<Task>()
    companion object {
        fun engine(engineId:String=uuid())=NativeCompletionSession(engineId,"engine",null)
        fun worker(runId:String,task:String?=null)=NativeCompletionSession(uuid(),"worker",runId,task)
    }
    fun describe()=obj("sessionId" to sessionId,"engineId" to engineId,"kind" to kind,"runId" to runId)
    fun submit(action:()->Unit) {
        synchronized(enqueueLock) {
            queued.incrementAndGet()
            try {serial.execute {
                val task=Task();currentTask.set(task)
                try {action()}finally {queued.decrementAndGet();currentTask.remove();if(!task.finish && !task.replay)completionMailbox.progress()}
            }}
            catch(e:Exception) {queued.decrementAndGet();throw e}
        }
    }
    /** Bookkeeping is not owner work and never manufactures queue-progress events. */
    internal fun submitBookkeeping(action:()->Unit) {
        synchronized(enqueueLock) {
            serial.execute {currentTask.set(Task(replay=true));try{action()}finally{currentTask.remove()}}
        }
    }
    internal fun noteCachedReply(){currentTask.get()?.replay=true}
    internal fun cachedTaskReply()=currentTask.get()?.replay==true
    private fun completionAttempt(){currentTask.get()?.finish=true}
    internal fun bindCompletionProgress(clock:CompletionDeliveryScheduler,sink:CompletionDeliverySink)=completionMailbox.bind(clock,sink)
    internal fun progressAfterLedger(monitor:Any)=completionMailbox.progressAfterLedger(monitor)
    internal fun actualReferenceDecrease()=completionMailbox.progress()
    internal fun whenCompletionResultReceived(action:()->Unit)=completionMailbox.whenResultReceived(action)
    internal fun completionProgressSnapshot()=completionMailbox.snapshot()
    @Synchronized fun markAttachAttempt() {if(closing || detached || scopeClosed)throw ControlError("Foreign");rootWasEverAttached=true}
    @Synchronized internal fun bind(ledger:CampaignLedger,a:CampaignAttachment) {
        if(closing || detached || scopeClosed || a.completionSession !== this || a.engineId!=engineId)throw ControlError("CompletionMismatch")
        if(root!=null && root !== a)throw ControlError("CompletionMismatch")
        val epoch=ledger.v2Transaction {ledger.v2Read("control","1")!!.text("ledgerEpoch")}
        boundLedger=ledger;root=a;rootWasEverAttached=true
        binding=obj("ledgerEpoch" to epoch,"processEpoch" to ledger.processEpoch,"rootId" to a.rootId,"generation" to a.generation,"producerCapability" to a.capabilities.getValue("dartRoot"))
    }
    @Synchronized fun currentBinding():JSONObject?=binding?.let {JSONObject(it.toString())}
    val pendingCalls:Int get()=queued.get()
    @Synchronized fun ready(task:String):JSONObject {
        if(kind!="worker" || runId==null)throw ControlError("CompletionMismatch")
        return obj("task" to task,"run_id" to runId,"completionSession" to describe(),"controlBinding" to binding?.let {JSONObject(it.toString())})
    }
    @Synchronized fun requireDiagnosticBudgetReceiver() {
        if(kind=="worker" && nativeTask!="community-diagnostics-v1")throw ControlError("Unsupported")
        if(closing || detached || scopeClosed)throw ControlError("CompletionPending")
    }
    @Synchronized fun assertOrdinary(method:String,args:JSONObject) {
        if(detached || scopeClosed)throw ControlError("Foreign")
        if(!closing)return
        if(root==null)throw ControlError("CompletionUnavailable")
        val allowed=when(method) {
            "status","processIncarnation","laneSnapshot","resolveRequest","consumeRequest","ackRequest","cancelUnaccepted","executeRequest"->true
            "issueIntentTicket"->args.optString("lane")=="settle" || boundLedger!!.v2.isCurrentIssueReplay(root!!,args)
            "stageRequest"->args.optJSONObject("ticket")?.optString("lane")=="settle"
            else->false
        }
        if(!allowed)throw ControlError("CompletionPending")
    }
    @Synchronized fun finishOwnedScope(args:JSONObject):JSONObject {
        completionAttempt()
        validateControlV2Input("finishOwnedScope",args)
        closureReply?.let {
            if(canonical(candidate)!=canonical(args))throw ControlError("CompletionMismatch")
            return JSONObject(it.toString())
        }
        if(detached || scopeClosed)throw ControlError("CompletionUnavailable")
        // Reject another actual session before asking for a root/binding. A foreign
        // completion must never trigger an attachment merely to classify its error.
        if(args.text("sessionId")!=sessionId)throw ControlError("CompletionMismatch")
        val b=binding ?: throw ControlError("CompletionUnavailable")
        if(args.text("sessionId")!=sessionId || listOf("ledgerEpoch","processEpoch","rootId","generation","producerCapability").any {canonical(args.opt(it))!=canonical(b.opt(it))})throw ControlError("CompletionMismatch")
        completionMailbox.arm()
        if(candidate!=null && canonical(candidate)!=canonical(args))throw ControlError("CompletionMismatch")
        val a=root ?: throw ControlError("CompletionUnavailable");val ledger=boundLedger ?: throw ControlError("CompletionUnavailable")
        candidate=JSONObject(args.toString());closing=true
        ledger.v2.closeAdmission(a)
        if(queued.get()>1 || !ledger.v2.closeActualRoot(a,this))throw ControlError("CompletionPending")
        val reply=obj("disposition" to "OwnedScopeClosed","grant" to false,"sessionId" to sessionId,"completionId" to args.text("completionId"))
        if(kind=="engine")completionMailbox.commitTerminal("foreground",args,reply){scopeClosed=true;closureReply=reply}
        else {scopeClosed=true;closureReply=reply}
        return JSONObject(reply.toString())
    }
    override val attachment:CampaignAttachment get()=root ?: throw ControlError("CompletionUnavailable")
    @Synchronized override fun withConfirmedOwnerClosure(closeNative:()->Boolean):Boolean {
        // The original private Dart collector attests raw join/manager close. Native additionally checks its own state.
        if(!closing || candidate==null || queued.get()>1)return false
        return closeNative()
    }
    @Synchronized fun workerFinish(args:JSONObject):JSONObject {
        completionAttempt()
        if(!args.has("completion") || args.has("resourcesEnded"))throw ControlError("CompletionRequired")
        if(!controlV2Matches(controlV2Schemas.getJSONObject("workerFinishArgs"),args))invalid()
        if(kind!="worker" || runId==null)throw ControlError("CompletionMismatch")
        finishReply?.let {
            if(canonical(finishPayload)!=canonical(args))throw ControlError("CompletionMismatch")
            return JSONObject(it.toString())
        }
        if(finishPayload!=null && canonical(finishPayload)!=canonical(args))throw ControlError("CompletionMismatch")
        val completion=args.getJSONObject("completion")
        if(completion.text("sessionId")!=sessionId || completion.text("engineId")!=engineId || completion.text("runId")!=runId)throw ControlError("CompletionMismatch")
        completionMailbox.arm()
        when(completion.text("control")) {
            "unused" -> {
                if(rootWasEverAttached || root!=null || binding!=null)throw ControlError("CompletionMismatch")
                finishPayload=JSONObject(args.toString());closing=true
                if(queued.get()>1)throw ControlError("CompletionPending")
                scopeClosed=true
            }
            "closed" -> {
                val saved=candidate ?: throw ControlError("CompletionRequired")
                if(closureReply==null || !scopeClosed)throw ControlError("CompletionPending")
                if(saved.text("completionId")!=completion.text("completionId") || saved.number("ownerRevision")!=completion.number("ownerRevision"))throw ControlError("CompletionMismatch")
            }
            else->invalid()
        }
        finishPayload=JSONObject(args.toString())
        if(queued.get()>1)throw ControlError("CompletionPending")
        val reply=obj("sessionId" to sessionId,"completionId" to completion.text("completionId"),"control" to completion.text("control"))
        completionMailbox.commitTerminal("worker",args,reply){finishPayload=JSONObject(args.toString());finishReply=reply}
        return JSONObject(reply.toString())
    }
    @Synchronized fun stopAdmission() {
        if(stopApplied){noteCachedReply();return}
        stopApplied=true
        closing=true
        boundLedger?.bootstrapWaiters?.sessionEnded(this) // ENGINE-ORPHAN W2: B's own stop ends its waiter
        root?.let {a ->if(!a.closed) {boundLedger!!.v2.closeAdmission(a);boundLedger!!.detached(engineId)}}
        completionMailbox.progress()
    }
    @Synchronized fun sealDetached() {
        detached=true;closing=true
        root?.let {a ->if(!a.closed)boundLedger!!.v2.closeAdmission(a)}
        // ENGINE-ORPHAN: detach seals this engine's bootstrap I/O admission. It does NOT end the bootstrap; the
        // ledger removes it only after every bound storage lease is actually released (drain on this serial).
        boundLedger?.bootstrapGate?.seal(engineId) {task ->submit(task)}
        // W2: this session's availability waiter (if any) is unregistered and told unavailable.
        boundLedger?.bootstrapWaiters?.sessionEnded(this)
        // ENGINE-ORPHAN §5: after the drain scheduled above, try the bootstrap-only root's source-lost disposition.
        boundLedger?.let {l ->submit {l.v2.sourceLostDispositionFor(engineId)}}
    }
    fun releaseSerialIfTerminal() {if(scopeClosed || !rootWasEverAttached)serial.shutdown()}

    /** A reclaimed DB lease may enqueue its last ledger callback after plugin detach. */
    fun afterInputDrain(waitForShutdown: java.util.concurrent.Executor, done: () -> Unit) {
        try {
            submitBookkeeping(done)
        } catch (_: RejectedExecutionException) {
            waitForShutdown.execute {
                if (serial.awaitTermination(Long.MAX_VALUE, TimeUnit.NANOSECONDS)) done()
            }
        }
    }
}
