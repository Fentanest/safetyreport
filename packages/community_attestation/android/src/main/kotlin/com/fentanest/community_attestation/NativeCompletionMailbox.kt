package com.fentanest.community_attestation

import org.json.JSONObject

/** Delivery bookkeeping never enters an owner's counted work queue or acquires its locks. */
internal interface CompletionDeliveryScheduler {
    fun post(action:()->Unit)
    fun after(delayMs:Long,action:()->Unit):CompletionDeliveryCancellation
}
internal fun interface CompletionDeliveryCancellation {fun cancel()}
internal interface CompletionDeliverySink {
    fun available():Boolean
    fun send(event:JSONObject,ack:(JSONObject?)->Unit)
}

/** One original in-memory binding, latest ordinary revision and a separately pinned final result.
 * No timer calls finish, queries state, advances revision, or disposes resources. */
internal class NativeCompletionMailbox(private val sessionId:String,private val engineId:String,private val runId:String?) {
    private val lock=Any()
    private var revision=0L
    private var baseline=0L
    private var ackThrough=0L
    private var armed=false
    private var pumpQueued=false
    private var generation=0L
    private var scheduler:CompletionDeliveryScheduler?=null
    private var sink:CompletionDeliverySink?=null
    private var timeout:CompletionDeliveryCancellation?=null
    private var offer:Offer?=null
    private var terminal:Terminal?=null
    private var resultPending=false
    private var retryKey:String?=null
    private var retryIndex=0
    private var attempts=0L
    private data class LedgerHint(val monitor:Any,val postArm:Boolean)
    private var ledgerHint:LedgerHint?=null
    private var hintQueued=false
    private val receiptListeners=mutableListOf<()->Unit>()
    private data class Terminal(val revision:Long,val kind:String,val digest:String,val reply:String)
    private data class Offer(val generation:Long,val revision:Long,val terminal:Boolean,val event:String)
    private fun next() {if(revision==Long.MAX_VALUE)throw ControlError("SequenceExhausted");revision++}
    private fun identity(value:JSONObject)=value.opt("sessionId")==sessionId && value.opt("engineId")==engineId &&
        (if(runId==null)value.isNull("runId") else value.opt("runId")==runId)
    fun bind(scheduler:CompletionDeliveryScheduler,sink:CompletionDeliverySink) {
        synchronized(lock) {
            generation++;timeout?.cancel();timeout=null;offer=null;pumpQueued=false
            this.scheduler=scheduler;this.sink=sink
        }
        dispatchLedgerHint()
        requestPump()
    }
    /** Commit hint only here; revision/dispatch occur after the ledger monitor is released. */
    fun progressAfterLedger(monitor:Any) {
        synchronized(lock){ledgerHint=LedgerHint(monitor,armed || ledgerHint?.postArm==true)}
        dispatchLedgerHint()
    }
    private fun dispatchLedgerHint() {
        val clock=synchronized(lock){if(ledgerHint==null || hintQueued || scheduler==null)return;hintQueued=true;scheduler!!}
        try {clock.post {
            val hint=synchronized(lock){hintQueued=false;ledgerHint.also {ledgerHint=null}}
            if(hint!=null) {
                synchronized(hint.monitor){}
                // A delayed delivery handoff must not turn pre-arm history into
                // a new event after the first pending decision.
                val count=synchronized(lock){hint.postArm || !armed}
                if(count)progress()
            }
        }}catch(_:Exception){synchronized(lock){hintQueued=false}}
    }
    /** First baseline precedes the first pending decision, never resets on a retry. */
    fun arm()=synchronized(lock) {if(!armed && terminal==null){baseline=revision;ackThrough=revision;armed=true}}
    fun progress() {
        synchronized(lock){next()}
        requestPump()
    }
    /** [store] is only the original session's direct field assignment, under that session's boundary.
     * It does not re-enter a ledger/session or perform IPC. Result and obligation precede response escape. */
    fun commitTerminal(kind:String,packet:JSONObject,reply:JSONObject,store:()->Unit) {
        require(kind==if(runId==null)"foreground" else "worker")
        val argsDef=if(kind=="worker")"workerFinishArgs" else "args_finishOwnedScope"
        val replyDef=if(kind=="worker")"workerFinishReply" else "ownedScopeCompletionReply"
        require(controlV2Matches(controlV2Schemas.getJSONObject(argsDef),packet) && controlV2Matches(controlV2Schemas.getJSONObject(replyDef),reply))
        val completion=if(kind=="worker")packet.getJSONObject("completion") else packet
        require(completion.text("sessionId")==sessionId && reply.text("sessionId")==sessionId && reply.text("completionId")==completion.text("completionId"))
        if(kind=="worker")require(completion.text("engineId")==engineId && completion.text("runId")==runId && completion.text("control")==reply.text("control"))
        val hash=digest(canonical(packet));val encoded=canonical(reply)
        synchronized(lock) {
            terminal?.let {
                if(it.kind!=kind || it.digest!=hash || it.reply!=encoded)throw ControlError("CompletionMismatch")
                store();return
            }
            if(!armed){baseline=revision;ackThrough=revision;armed=true}
            if(revision==Long.MAX_VALUE)throw ControlError("SequenceExhausted")
            store();next();terminal=Terminal(revision,kind,hash,encoded);resultPending=true
        }
        requestPump()
    }
    fun whenResultReceived(action:()->Unit) {
        val already=synchronized(lock) {if(terminal!=null && !resultPending)true else {receiptListeners.add(action);false}}
        if(already)action()
    }
    fun resultDeliveryPending()=synchronized(lock){resultPending}
    private fun dirty()=armed && (resultPending || revision>ackThrough)
    private fun requestPump() {
        val target=synchronized(lock) {
            if(!dirty() || pumpQueued || offer!=null || sink==null || scheduler==null)return
            pumpQueued=true;scheduler!!
        }
        try {target.post {pump()}}catch(_:Exception) {
            synchronized(lock){pumpQueued=false}
            // A rejected post must not leave a dirty mailbox without a wakeup. Re-arm
            // through the same scheduler; a re-armed attempt that is rejected again re-arms
            // the same way, so retries continue while the mailbox stays dirty on a live
            // scheduler. Stops only when post and after both throw (a dead handler — then
            // there is nothing to deliver to) or when dirty clears. No count/timeout cap
            // on this wakeup path; the delivery backoff keeps its own.
            try {target.after(1000L){requestPump()}}catch(_:Exception){/* next event re-arms */}
        }
    }
    private fun event(revision:Long,terminal:Terminal?):String {
        val value=obj("kind" to "completionProgress","protocol" to 2,"sessionId" to sessionId,"engineId" to engineId,"runId" to runId,"revision" to revision)
        terminal?.let {value.put("terminalResult",obj("completionKind" to it.kind,"packetDigest" to it.digest,"reply" to JSONObject(it.reply)))}
        check(controlV2Matches(controlV2Schemas.getJSONObject("completionProgressEvent"),value))
        return canonical(value)
    }
    private fun pump() {
        val delivery:Triple<Offer,CompletionDeliveryScheduler,CompletionDeliverySink>
        val delay:Long
        synchronized(lock) {
            pumpQueued=false
            if(!dirty() || offer!=null || scheduler==null || sink==null)return
            val final=terminal?.takeIf {resultPending};val rev=final?.revision ?: revision
            val key="${if(final==null)"ordinary" else "terminal"}:$rev"
            if(retryKey!=key){retryKey=key;retryIndex=0}
            delay=when(retryIndex){0->250L;1->1000L;else->5000L};retryIndex=minOf(2,retryIndex+1)
            val next=Offer(++generation,rev,final!=null,event(rev,final));offer=next;attempts++
            delivery=Triple(next,scheduler!!,sink!!)
        }
        val (current,clock,transport)=delivery
        if(!transport.available()) {
            synchronized(lock) {if(offer===current){generation++;offer=null;timeout?.cancel();timeout=null;if(sink===transport)sink=null}}
            return // retain original dirty/result responsibility; no dead-source completion
        }
        val cancellation=clock.after(delay){expire(current.generation)}
        synchronized(lock) {if(offer===current)timeout=cancellation else cancellation.cancel()}
        try {transport.send(JSONObject(current.event)){value ->acknowledge(current.generation,value)}}catch(_:Exception){/* same event remains pending until delivery timeout */}
    }
    private fun expire(token:Long) {
        synchronized(lock) {
            if(offer?.generation!=token)return
            offer=null;timeout=null
        }
        requestPump()
    }
    private fun acknowledge(token:Long,value:JSONObject?) {
        if(value==null || !controlV2Matches(controlV2Schemas.getJSONObject("completionProgressAck"),value) || !identity(value))return
        var listeners:List<()->Unit> = emptyList();var dispatch=false
        synchronized(lock) {
            val current=offer ?: return
            if(current.generation!=token || value.number("revision")!=current.revision)return
            when(value.text("disposition")) {
                "Received"->{
                    ackThrough=maxOf(ackThrough,current.revision)
                    if(!current.terminal){timeout?.cancel();timeout=null;offer=null;dispatch=true}
                    // Terminal Received owns handoff scheduling only. Keep the
                    // exact offered result/revision for its bounded retry.
                }
                "ResultReceived"->{
                    val final=terminal ?: return
                    if(!current.terminal || !resultPending || final.revision!=current.revision)return
                    resultPending=false;ackThrough=maxOf(ackThrough,current.revision)
                    timeout?.cancel();timeout=null;offer=null
                    listeners=receiptListeners.toList();receiptListeners.clear();dispatch=true
                }
                "Closed"->{
                    if(!resultPending && terminal!=null){ackThrough=maxOf(ackThrough,current.revision);armed=false;timeout?.cancel();timeout=null;offer=null}
                }
                "Ignored"->Unit
            }
        }
        listeners.forEach {it()}
        if(dispatch)requestPump()
    }
    /** Actual observations only; no IDs, packet/digest or caller-set counters. */
    fun snapshot():JSONObject=synchronized(lock) {obj("revision" to revision,"baseline" to baseline,"ackThrough" to ackThrough,"armed" to armed,
        "offeredRevision" to offer?.revision,"offeredTerminal" to (offer?.terminal ?: false),"terminalRevision" to terminal?.revision,
        "resultDeliveryPending" to resultPending,"deliveryAttempts" to attempts)}
}
