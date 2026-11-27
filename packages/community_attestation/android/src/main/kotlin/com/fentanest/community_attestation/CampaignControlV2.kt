package com.fentanest.community_attestation

import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** RFC4648 URL alphabet, no padding; available on every supported Android API and the JVM host. */
internal fun base64Url(bytes:ByteArray):String=buildString {
    val alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    var offset=0
    while(offset<bytes.size) {
        val left=bytes.size-offset
        val bits=((bytes[offset].toInt() and 255) shl 16) or
            (if(left>1)(bytes[offset+1].toInt() and 255) shl 8 else 0) or
            (if(left>2)bytes[offset+2].toInt() and 255 else 0)
        append(alphabet[bits ushr 18]);append(alphabet[(bits ushr 12) and 63])
        if(left>1)append(alphabet[(bits ushr 6) and 63])
        if(left>2)append(alphabet[bits and 63])
        offset+=3
    }
}

/** Supplied only by the original private lifecycle adapter after actual join/confirmed close.
 * This is not a MethodChannel DTO and cannot be manufactured by a public resourcesEnded bool. */
internal interface CampaignOriginalCompletionSource {
    val attachment:CampaignAttachment
    fun withConfirmedOwnerClosure(closeNative:()->Boolean):Boolean
}

/** Native-created, object-bound authority. A caller's engine/root strings never create authority. */
internal class CampaignAttachment internal constructor(val engineId:String, val rootId:String, val generation:Long,val completionSession:NativeCompletionSession) {
    var admissionClosed=false
        internal set
    var closed=false
        internal set
    internal var callbacksInFlight=0
    internal val capabilities=mapOf("dartRoot" to secret(), "nativeDispatcher" to secret())
    companion object {
        private fun secret()=base64Url(ByteArray(32).also {SecureRandom().nextBytes(it)})
    }
}

/** Two heads per root, four issuer slots. All state access runs on the ledger's SQLite boundary. */
internal class CampaignControlV2(private val ledger:CampaignLedger) {
    internal var beforeReceiptForTest:(()->Unit)?=null
    internal var failNextReleaseStopForTest=false
    internal var beforeCursorForTest:(()->Unit)?=null
    internal var beforeCommitForTest:(()->Unit)?=null
    internal var beforeAckCommitForTest:(()->Unit)?=null
    internal var beforeUnassignedCommitForTest:((String)->Unit)?=null
    private val key=ByteArray(32).also {SecureRandom().nextBytes(it)}
    private val attachments=mutableMapOf<String,CampaignAttachment>()
    private var recoveryGate:ControlRecoveryGate?=null
    internal fun installRecoveryProgram(gate:ControlRecoveryGate)=ledger.v2Transaction {
        val c=control()
        if(c.optString("recoveryGatePhase").isEmpty())throw ControlError("InvalidTransition")
        // A new session continuing the same recovery in this process (engine loss, ENGINE-ORPHAN §7) starts its own
        // chain only after every resource of the lost session's chain actually ended; otherwise the source waits.
        val previous=recoveryGate
        if(previous!=null && previous.session!==gate.session) {
            if(!chainSettled(c))throw ControlError("CompletionPending")
            c.remove("recoveryChain");write("control","1",c)
        }
        recoveryGate=gate
    }
    /** In-memory hold of a gated recovery candidate opened by the coordinator: ordinary admission stays closed
     * until the journal approval also committed, whatever the candidate's durable gate phase says. */
    @Volatile private var recoveryHold=false
    internal fun holdRecovery(){recoveryHold=true}
    internal fun releaseRecoveryHold(){recoveryHold=false}
    private fun recoveryClosed()=recoveryHold || control().optString("recoveryGatePhase").let {it.isNotEmpty() && it!="approved"}
    /** D221 K1b: every resource the restricted recovery chain obtained has actually ended (participants Ended or
     * collected, no barrier still held by the chain, permits Closed or collected). */
    internal fun recoveryChainSettled():Boolean=ledger.v2Transaction {chainSettled(control())}
    /** A chain barrier counts as live while the chain still marks it held AND its row is still Held (an expired or
     * released row no longer holds anything, whoever released it). */
    private fun chainSettled(control:JSONObject):Boolean {
        val chain=control.optJSONObject("recoveryChain") ?: return true
        val handles=chain.getJSONObject("handles");val barriers=chain.getJSONObject("barriers");val permits=chain.getJSONObject("permits")
        return handles.keys().asSequence().all {read("participant",it)?.text("state").let {s ->s==null || s=="Ended"}} &&
            barriers.keys().asSequence().none {barriers.optBoolean(it) && read("barrier",it)?.text("state")=="Held"} &&
            permits.keys().asSequence().all {read("permit",it)?.text("state").let {s ->s==null || s=="Closed"}}
    }
    /** The candidate's approval commit (plan v2 §1.2-6): the gate opens and the approval identity is stamped in
     * ONE transaction. Idempotent for the same identity; any other identity is a Fault. */
    internal fun recordRecoveryApproval(recoveryId:String,candidateEpoch:String,approvalNonce:String,verifiedRevision:String)=ledger.v2Transaction {
        val c=control();val stamp=c.optJSONObject("recoveryCandidate") ?: throw ControlError("Fault")
        if(stamp.text("recoveryId")!=recoveryId || c.text("ledgerEpoch")!=candidateEpoch)throw ControlError("Fault")
        val approval=obj("recoveryId" to recoveryId,"approvalNonce" to approvalNonce,"verifiedRevision" to verifiedRevision)
        if(c.optString("recoveryGatePhase")=="approved") {
            if(canonical(c.optJSONObject("recoveryApproval") ?: throw ControlError("Fault"))!=canonical(approval))throw ControlError("Fault")
        }else {
            if(!recoveryClosed())throw ControlError("Fault")
            c.put("recoveryGatePhase","approved").put("recoveryApproval",approval);write("control","1",c)
        }
        recoveryGate=null
    }
    internal fun recoveryApproval():JSONObject?=ledger.v2Transaction {control().takeIf {it.optString("recoveryGatePhase")=="approved"}?.optJSONObject("recoveryApproval")}
    private fun reply(disposition:String,vararg fields:Pair<String,Any?>)=obj("disposition" to disposition,"grant" to false,*fields)
    private fun slot(root:String,lane:String)="$root:$lane"
    private val ticketPurposes=setOf("bootstrap")
    private val bootstrapMethods=setOf("beginBootstrap","bootstrapDbVerified","bootstrapActualEnd")
    private fun setRootLatch(a:CampaignAttachment,key:String) {
        val s=stream(a);if(!s.optBoolean(key)) {s.put(key,true);write("request_stream",a.rootId,s)}
    }
    private fun read(table:String,id:String)=ledger.v2Read(table,id)
    private fun write(table:String,id:String,value:JSONObject)=ledger.v2Write(table,id,value)
    private fun copy(v:JSONObject)=JSONObject(v.toString())
    private fun control()=read("control","1") ?: throw ControlError("Fault")
    private fun next(n:Long):Long {if(n==Long.MAX_VALUE)throw ControlError("SequenceExhausted");return n+1}
    fun attach(engineId:String,session:NativeCompletionSession?=null):CampaignAttachment {
        val result=ledger.v2Transaction {
        if(recoveryClosed())(recoveryGate ?: throw ControlError("StorageWait")).checkAttachment(session)
        attachments.values.firstOrNull {it.engineId==engineId}?.let {if(session!=null && it.completionSession !== session)throw ControlError("CompletionMismatch");return@v2Transaction it}
        if(ledger.v2Count("request_stream")>=10000)throw ControlError("CapacityWait") // two lane slots per root in each 20k table
        val c=control();val gen=next(c.optLong("attachmentGeneration"));c.put("attachmentGeneration",gen);write("control","1",c)
        val a=CampaignAttachment(engineId,uuid(),gen,session ?: NativeCompletionSession.engine(engineId))
        write("request_stream",a.rootId,obj("id" to a.rootId,"engineId" to engineId,"generation" to gen,
            "work" to 0L,"settle" to 0L))
        for(p in listOf("dartRoot","nativeDispatcher"))write("request_producer","${a.rootId}:$p",obj("id" to "${a.rootId}:$p",
            "work" to obj("issued" to 0L,"retired" to 0L),"settle" to obj("issued" to 0L,"retired" to 0L)))
        attachments[a.rootId]=a
        a
        }
        result.completionSession.bind(ledger,result)
        return result
    }
    private fun checkAttachment(a:CampaignAttachment) {
        if(a.closed || attachments[a.rootId] !== a)throw ControlError("Foreign")
    }
    /** Called only while the ledger serial is held. No session lock acquisition. */
    internal class Callback internal constructor(internal val owner:CampaignAttachment,internal val revision:Long,internal val newAttachment:Boolean) {
        internal var provenReadonly=false
        internal var progressEligible=true
    }
    private val callbacks=linkedSetOf<Callback>()
    internal fun hasUncertainNativeControl():Boolean=callbacks.any {!it.provenReadonly} || attachments.values.any {a ->a.callbacksInFlight!=callbacks.count {it.owner===a}}
    internal fun checkNativeAdmission(a:CampaignAttachment) {checkAttachment(a);if(a.admissionClosed)throw ControlError("InvalidTransition")}
    fun closeAdmission(a:CampaignAttachment)=ledger.v2Transaction {checkAttachment(a);a.admissionClosed=true}
    internal fun beginCallback(a:CampaignAttachment,newAttachment:Boolean=false):Callback=ledger.callbackAdmission {
        checkAttachment(a);if(a.callbacksInFlight==Int.MAX_VALUE)throw ControlError("Fault")
        a.callbacksInFlight++;Callback(a,ledger.callbackMutationRevision(),newAttachment).also {callbacks.add(it)}
    }
    internal fun completeCallbackExecution(effect:Callback,observationalResult:Boolean,replayed:Boolean=false)=ledger.callbackAdmission {
        check(effect in callbacks)
        effect.progressEligible=!replayed
        // The method name alone is never proof. Include admission/attachment and all
        // actual ledger mutations (including expire before the observed method body).
        if(observationalResult && !effect.newAttachment && ledger.callbackMutationRevision()==effect.revision)effect.provenReadonly=true
    }
    internal fun classifyFailedCallback(effect:Callback,replayed:Boolean)=synchronized(ledger) {
        // Error delivery/ref rundown must also work after the store became Fault.
        if(effect in callbacks)effect.progressEligible=!replayed
    }
    internal fun endCallback(a:CampaignAttachment) {
        val effect=synchronized(ledger){callbacks.firstOrNull {it.owner===a} ?: throw ControlError("Fault")}
        endCallback(effect)
    }
    internal fun endCallback(effect:Callback) {
        val a=releaseCallbackReference(effect)
        // After the real callback decrement, enqueue on the existing owner serial,
        // outside the ledger monitor. A queued owned finish also performs this collect.
        try {a.completionSession.submitBookkeeping {
            try {ledger.v2Transaction {ledger.v2Collect()}}catch(_:Exception){ledger.nativeCollectionFault()}
        }}catch(e:java.util.concurrent.RejectedExecutionException) {
            if(!a.closed) {ledger.nativeCollectionFault();throw ControlError("Fault")}
        }
    }
    internal fun releaseCallbackReference(effect:Callback):CampaignAttachment {
        val a=synchronized(ledger) {check(callbacks.remove(effect));val owner=effect.owner;check(owner.callbacksInFlight>0);owner.callbacksInFlight--;owner}
        if(effect.progressEligible)a.completionSession.progressAfterLedger(ledger)
        return a
    }
    internal fun progressAfterCommit(rootId:String){attachments[rootId]?.completionSession?.progressAfterLedger(ledger)} // ledger hint only, no session lock
    internal fun closeActualRoot(a:CampaignAttachment,source:CampaignOriginalCompletionSource):Boolean {
        if(source.attachment !== a)throw ControlError("Foreign")
        closeAdmission(a)
        return source.withConfirmedOwnerClosure {
            synchronized(ledger) {
                val closed=ledger.v2Transaction {
                    checkAttachment(a)
                    if(a.callbacksInFlight!=0)return@v2Transaction false
                    ledger.v2Collect()
                    if(!ledger.v2RootResourcesEnded(a))return@v2Transaction false
                    if(listOf("work","settle").any {lane ->read("request_head",slot(a.rootId,lane))!=null || read("operation_receipt",slot(a.rootId,lane))!=null})return@v2Transaction false
                    for(producer in listOf("dartRoot","nativeDispatcher")) {
                        val p=read("request_producer","${a.rootId}:$producer") ?: throw ControlError("Fault")
                        if(listOf("work","settle").any {lane ->
                            val state=p.getJSONObject(lane)
                            state.has("current") || (state.has("unassignedCancel") && !state.getJSONObject("unassignedCancel").flag("acked"))
                        })return@v2Transaction false
                    }
                    for(producer in listOf("dartRoot","nativeDispatcher"))ledger.v2Delete("request_producer","${a.rootId}:$producer")
                    ledger.v2Delete("request_stream",a.rootId)
                    true
                }
                if(closed) {a.closed=true;attachments.remove(a.rootId)}
                closed
            }
        }
    }
    private fun identity(a:CampaignAttachment,v:JSONObject) {
        checkAttachment(a)
        if(v.number("protocol")!=2L)invalid()
        if(v.text("ledgerEpoch")!=control().text("ledgerEpoch") || v.text("processEpoch")!=ledger.processEpoch)throw ControlError("Stale")
        if(v.text("rootId")!=a.rootId)throw ControlError("Foreign")
    }
    private fun producer(a:CampaignAttachment,t:JSONObject,caller:String):JSONObject {
        identity(a,t)
        if(t.text("producer")!=caller || a.capabilities[caller]!=t.getString("producerCapability"))throw ControlError("IntentOwnerMismatch")
        return read("request_producer","${a.rootId}:$caller") ?: throw ControlError("Fault")
    }
    private fun core(t:JSONObject)=obj(*listOf("protocol","ledgerEpoch","processEpoch","rootId","lane","producer","intentOrdinal","intentNonce","consumerOwner").plus(if(t.isNull("purpose"))emptyList() else listOf("purpose")).map {it to t.get(it)}.toTypedArray())
    private fun sign(c:JSONObject):String {
        val bytes=canonical(c).toByteArray(Charsets.UTF_8)
        val mac=Mac.getInstance("HmacSHA256").apply {init(SecretKeySpec(key,"HmacSHA256"))}.doFinal(bytes)
        return "ct2."+base64Url(bytes)+"."+mac.joinToString("") {"%02x".format(it)}
    }
    private fun authenticate(a:CampaignAttachment,t:JSONObject,caller:String):JSONObject {
        val p=producer(a,t,caller)
        if(!MessageDigest.isEqual(sign(core(t)).toByteArray(Charsets.US_ASCII),t.getString("intentTicket").toByteArray(Charsets.US_ASCII)))throw ControlError("IntentOwnerMismatch")
        return p
    }
    internal fun isCurrentIssueReplay(a:CampaignAttachment,args:JSONObject):Boolean=ledger.callbackAdmission {
        if(!controlV2Matches(controlV2Schemas.getJSONObject("args_issueIntentTicket"),args))return@callbackAdmission false
        val p=producer(a,args,args.text("producer"));val current=p.getJSONObject(args.text("lane")).optJSONObject("current") ?: return@callbackAdmission false
        canonical(copy(current).apply {remove("intentTicket")})==canonical(args)
    }
    private fun stream(a:CampaignAttachment)=read("request_stream",a.rootId) ?: throw ControlError("Fault")
    private fun laneState(a:CampaignAttachment,lane:String):JSONObject {
        val through=stream(a).number(lane);val id=slot(a.rootId,lane)
        val receipt=read("operation_receipt",id)
        return obj("acceptedThrough" to through,"nextSeq" to if(through==Long.MAX_VALUE)null else through+1,
            "headState" to when {receipt?.optBoolean("pinned")==true->"pinned";receipt!=null->"accepted";read("request_head",id)!=null->"prepared";else->"empty"},
            "sequenceExhausted" to (through==Long.MAX_VALUE))
    }
    private fun status(a:CampaignAttachment,caller:String):JSONObject {
        checkAttachment(a);val c=control();val p=read("request_producer","${a.rootId}:$caller") ?: throw ControlError("Fault")
        return obj("code" to c.text("health"),"grant" to false,"health" to c.text("health"),"ledgerEpoch" to c.text("ledgerEpoch"),
            "processEpoch" to ledger.processEpoch,"engineId" to a.engineId,"rootId" to a.rootId,"generation" to a.generation,
            "boundDbUuid" to c.opt("boundDbUuid"),"resetState" to c.text("resetState"),
            "legacyRow" to legacyRow(c),
            "capacityWait" to ledger.v2CapacityWait(),
            "producerCapability" to a.capabilities.getValue(caller),"completionSession" to a.completionSession.describe(),
            "nextIntentOrdinal" to obj("work" to next(p.getJSONObject("work").number("issued")),"settle" to next(p.getJSONObject("settle").number("issued"))),
            "lanes" to obj("work" to laneState(a,"work"),"settle" to laneState(a,"settle")))
    }
    /** D244 CREATION-SCOPE §5.1 observation; see shared legacyRowStatus. */
    private fun legacyRow(c:JSONObject):String? = legacyRowStatus(c)
    fun call(a:CampaignAttachment,method:String,args:JSONObject,caller:String="dartRoot"):JSONObject {
        validateControlV2Input(method,args)
        if(method=="finishOwnedScope")return a.completionSession.finishOwnedScope(args)
        a.completionSession.assertOrdinary(method,args)
        return ledger.v2Transaction {
            checkAttachment(a)
            when(method) {
                "status","processIncarnation" -> status(a,caller)
                "laneSnapshot" -> {identity(a,args);obj("protocol" to 2,"ledgerEpoch" to args.get("ledgerEpoch"),"processEpoch" to ledger.processEpoch,
                    "rootId" to a.rootId,"code" to control().text("health"),"grant" to false,"lane" to args.text("lane"),"state" to laneState(a,args.text("lane")))}
                "issueIntentTicket" -> issue(a,args,caller)
                "stageRequest","resolveRequest" -> stage(a,args,caller,method=="resolveRequest")
                "cancelUnaccepted" -> if(args.has("ticket"))cancelUnassigned(a,args,caller) else handle(a,method,args,caller)
                "executeRequest","consumeRequest","ackRequest" -> handle(a,method,args,caller)
                else -> throw ControlError("Unsupported")
            }
        }
    }
    private fun issue(a:CampaignAttachment,t:JSONObject,caller:String):JSONObject {
        if(recoveryClosed())(recoveryGate ?: throw ControlError("StorageWait")).checkTicket(a,t.text("consumerOwner"),caller)
        val p=producer(a,t,caller);val lane=t.text("lane");val state=p.getJSONObject(lane);val ordinal=t.number("intentOrdinal")
        if(t.has("purpose") && t.optString("purpose")!="bootstrap")throw ControlError("Invalid")
        val current=state.optJSONObject("current")
        if(ordinal<=state.number("retired"))throw ControlError("Retired")
        if(current!=null) {
            if(canonical(core(current))!=canonical(core(t)))throw ControlError("IntentOwnerMismatch")
            a.completionSession.noteCachedReply()
            return reply("IssuedMine","ticket" to current)
        }
        if(state.has("unassignedCancel") && !state.getJSONObject("unassignedCancel").flag("acked"))throw ControlError("InvalidTransition")
        if(a.admissionClosed && lane=="work")throw ControlError("InvalidTransition")
        if(ordinal!=next(state.number("issued")))throw ControlError("Gap")
        val ticket=copy(t).put("intentTicket",sign(core(t)))
        // Keep exact ACK replay until this new issue actually commits. Failed issue
        // attempts never collect the original cancellation evidence.
        state.remove("unassignedCancel")
        state.put("issued",ordinal).put("current",ticket);write("request_producer","${a.rootId}:$caller",p)
        return reply("IssuedMine","ticket" to ticket)
    }
    private fun unassigned(a:CampaignAttachment,t:JSONObject)=reply("NotPreparedThisIntent","ticket" to t,"intentState" to "unassigned","laneState" to laneState(a,t.text("lane")))
    private fun sameTicket(x:JSONObject,y:JSONObject)=canonical(core(x))==canonical(core(y))
    private fun cancelUnassigned(a:CampaignAttachment,args:JSONObject,caller:String):JSONObject {
        val ticket=args.getJSONObject("ticket");val producer=authenticate(a,ticket,caller)
        val lane=ticket.text("lane");val state=producer.getJSONObject(lane);val ordinal=ticket.number("intentOrdinal")
        val phase=args.text("unassignedPhase");val cache=state.optJSONObject("unassignedCancel")
        fun response()=reply(if(phase=="cancel")"Cancelled" else "Acked","accepted" to true,"ticket" to ticket,"intentState" to "retired")
        val id=slot(a.rootId,lane)
        val matchingRows=listOfNotNull(read("request_head",id),read("operation_receipt",id)).filter {sameTicket(it.getJSONObject("handle"),ticket)}
        if(cache!=null && canonical(cache.getJSONObject("ticket"))==canonical(ticket)) {
            // Replay is authenticated above and is bound to the entire original
            // ticket. Never turn an inconsistent stored cancellation into proof.
            if(ordinal>state.number("retired") || state.has("assignedSeq") || matchingRows.isNotEmpty() || state.has("current"))throw ControlError("UnknownDisposition")
            if(phase=="ack" && !cache.flag("acked")) {
                cache.put("acked",true);write("request_producer","${a.rootId}:$caller",producer)
                ledger.progressRoot(a.rootId)
                beforeUnassignedCommitForTest?.invoke(phase)
            }else a.completionSession.noteCachedReply()
            return response()
        }
        if(ordinal<=state.number("retired"))throw ControlError("Retired")
        if(phase=="ack")throw ControlError("InvalidTransition")
        val current=state.optJSONObject("current") ?: throw ControlError("UnknownDisposition")
        if(canonical(current)!=canonical(ticket))throw ControlError("IntentOwnerMismatch")
        if(state.has("assignedSeq") || matchingRows.isNotEmpty()) {
            val assigned=state.optLong("assignedSeq",-1L)
            if(matchingRows.size==1 && assigned>0 && matchingRows.single().getJSONObject("handle").number("seq")==assigned)throw ControlError("InvalidTransition")
            throw ControlError("UnknownDisposition")
        }
        if(cache!=null)throw ControlError("UnknownDisposition")
        // The same SQLite transaction arbitrates against stage/execute. This one
        // fixed producer/lane slot pins root closure until the original source ACK.
        state.put("retired",ordinal).remove("current")
        state.put("unassignedCancel",obj("ticket" to copy(ticket),"acked" to false))
        write("request_producer","${a.rootId}:$caller",producer)
        if(ticket.optString("purpose","")!="bootstrap")setRootLatch(a,"retiredUnknownLatch")
        beforeUnassignedCommitForTest?.invoke(phase)
        return response()
    }
    private fun stage(a:CampaignAttachment,args:JSONObject,caller:String,resolve:Boolean):JSONObject {
        val t=args.getJSONObject("ticket");val p=authenticate(a,t,caller);val lane=t.text("lane");val state=p.getJSONObject(lane)
        if(t.number("intentOrdinal")<=state.number("retired")){a.completionSession.noteCachedReply();return reply("RetiredMine","intentState" to "retired")}
        val current=state.optJSONObject("current") ?: return reply("UnknownDisposition","intentState" to "unknown")
        if(!sameTicket(t,current))throw ControlError("IntentOwnerMismatch")
        val purpose=t.optString("purpose","")
        if(purpose.isNotEmpty() && purpose !in ticketPurposes)throw ControlError("Invalid")
        val id=slot(a.rootId,lane);val head=read("request_head",id);val receipt=read("operation_receipt",id)
        val owned=(receipt ?: head)?.takeIf {sameTicket(it.getJSONObject("handle"),t)}
        if(owned!=null) {
            if(!resolve && digest(canonical(obj("ticketCore" to core(t),"seq" to owned.getJSONObject("handle").number("seq"),"command" to args.getJSONObject("command"))))!=owned.getJSONObject("handle").text("digest"))throw ControlError("IntentPayloadChanged")
            if(args.number("expectedNext")!=owned.getJSONObject("handle").number("seq"))throw ControlError("Gap")
            a.completionSession.noteCachedReply()
            return if(receipt!=null)accepted(receipt,true) else reply("PreparedMine","handle" to head!!.getJSONObject("handle"),"accepted" to false)
        }
        if(state.has("assignedSeq"))return reply("UnknownDisposition","intentState" to "unknown")
        if(resolve)return unassigned(a,t)
        val nativeNext=laneState(a,lane)
        if(nativeNext.flag("sequenceExhausted"))throw ControlError("SequenceExhausted")
        if(args.number("expectedNext")>nativeNext.number("nextSeq"))throw ControlError("Gap")
        if(args.number("expectedNext")<nativeNext.number("nextSeq"))return unassigned(a,t)
        if(head!=null || receipt!=null)return reply("HeadOwnedByOtherIntent","laneState" to laneState(a,lane))
        if(a.admissionClosed && lane=="work")throw ControlError("InvalidTransition")
        ledger.v2Collect()
        val command=args.getJSONObject("command");if(controlV2Lane(command.text("businessMethod"))!=lane)invalid()
        val stagedMethod=command.text("businessMethod")
        if(!resolve && purpose=="bootstrap" && stagedMethod !in bootstrapMethods)throw ControlError("InvalidTransition")
        val seq=args.number("expectedNext");val h=copy(t).put("seq",seq).put("requestId","r2:${a.rootId}:${if(lane=="work")"w" else "s"}:$seq")
            .put("digest",digest(canonical(obj("ticketCore" to core(t),"seq" to seq,"command" to command))))
        if(recoveryClosed())(recoveryGate ?: throw ControlError("StorageWait")).before(control(),a,h,command.text("businessMethod"),command.getJSONObject("payload"))
        write("request_head",id,obj("id" to id,"handle" to h,"command" to command))
        state.put("assignedSeq",seq);write("request_producer","${a.rootId}:$caller",p)
        if(stagedMethod !in bootstrapMethods)setRootLatch(a,"nonBootstrapUse")
        return reply("PreparedMine","handle" to h,"accepted" to false)
    }
    private fun accepted(r:JSONObject,replayed:Boolean):JSONObject {
        if(r.optBoolean("cancelled"))return reply("Cancelled","accepted" to true,"handle" to r.getJSONObject("handle"))
        val value=copy(r.getJSONObject("result"))
        if(replayed)value.put("grant",false).put("replayed",true)
        return reply("AcceptedMine","accepted" to true,"handle" to r.getJSONObject("handle"),"reply" to obj("businessMethod" to r.text("method"),"result" to value))
    }
    private fun handle(a:CampaignAttachment,m:String,args:JSONObject,caller:String):JSONObject {
        val h=args.getJSONObject("handle");val p=authenticate(a,h,caller);val lane=h.text("lane");val state=p.getJSONObject(lane)
        val seq=h.number("seq");val ordinal=h.number("intentOrdinal");val id=slot(a.rootId,lane)
        if(h.text("requestId")!="r2:${a.rootId}:${if(lane=="work")"w" else "s"}:$seq")invalid()
        if(ordinal<=state.number("retired")) {
            a.completionSession.noteCachedReply()
            if(m=="executeRequest")throw ControlError("Retired")
            return reply(if(m=="ackRequest")"AlreadyAcked" else "RetiredMine","intentState" to "retired")
        }
        val r=read("operation_receipt",id);val head=read("request_head",id);val row=r ?: head ?: throw ControlError("UnknownDisposition")
        if(canonical(row.getJSONObject("handle"))!=canonical(h))throw ControlError("IntentOwnerMismatch")
        when(m) {
            "executeRequest","cancelUnaccepted" -> {
                if(r!=null){a.completionSession.noteCachedReply();return accepted(r,true)}
                if(a.admissionClosed && lane=="work" && m!="cancelUnaccepted")throw ControlError("InvalidTransition")
                val command=row.getJSONObject("command")
                val active=if(recoveryClosed())recoveryGate ?: throw ControlError("StorageWait") else null
                if(m!="cancelUnaccepted")active?.before(control(),a,h,command.text("businessMethod"),command.getJSONObject("payload"))
                val value=if(m=="cancelUnaccepted")obj("code" to "Cancelled","grant" to false,"replayed" to false)
                    else ledger.v2Execute(command.text("businessMethod"),command.getJSONObject("payload"),a.engineId,h)
                if(m!="cancelUnaccepted" && active!=null) {
                    val current=control();active.after(current,h,command.text("businessMethod"),command.getJSONObject("payload"),value);write("control","1",current)
                }
                if(canonical(value).toByteArray(Charsets.UTF_8).size>8192)throw ControlError("CapacityWait")
                if(command.text("businessMethod")=="releaseStop" && failNextReleaseStopForTest) {failNextReleaseStopForTest=false;throw ControlError("StorageWait")}
                beforeReceiptForTest?.invoke()
                val receipt=obj("id" to id,"handle" to h,"method" to command.text("businessMethod"),"result" to value,"refs" to org.json.JSONArray(command.getJSONObject("payload").keys().asSequence().map {command.getJSONObject("payload").opt(it)}.filterIsInstance<String>().filter {runCatching {java.util.UUID.fromString(it).toString()==it}.getOrDefault(false)}.toList()),"consumed" to false,"pinned" to false,"cancelled" to (m=="cancelUnaccepted"))
                write("operation_receipt",id,receipt)
                beforeCursorForTest?.invoke()
                val s=stream(a);s.put(lane,seq);write("request_stream",a.rootId,s)
                ledger.v2Delete("request_head",id)
                beforeCommitForTest?.invoke()
                return accepted(receipt,false)
            }
            "consumeRequest" -> {
                if(r==null)throw ControlError("InvalidTransition")
                val consumption=args.text("consumption")
                if(r.has("consumption") && r.text("consumption")!=consumption)throw ControlError("IntentOwnerMismatch")
                if(r.optBoolean("consumed")){a.completionSession.noteCachedReply();return reply("Consumed","accepted" to true)}
                write("operation_receipt",id,r.put("consumed",true).put("consumption",consumption))
                return reply("Consumed","accepted" to true)
            }
            "ackRequest" -> {
                if(r==null || !r.flag("consumed"))throw ControlError("InvalidTransition")
                if(r.flag("pinned")){a.completionSession.noteCachedReply();return reply("AckDeferred","accepted" to true)}
                ledger.v2Delete("operation_receipt",id)
                state.put("retired",ordinal).remove("current");state.remove("assignedSeq");write("request_producer","${a.rootId}:$caller",p)
                if(h.optString("purpose","")!="bootstrap" && r.text("method") !in bootstrapMethods)setRootLatch(a,"retiredUnknownLatch")
                ledger.progressRoot(a.rootId)
                ledger.v2Collect()
                beforeAckCommitForTest?.invoke()
                return reply("Acked","accepted" to true)
            }
        }
        throw ControlError("Unsupported")
    }

    /** ENGINE-ORPHAN §5 (optlink-4.9) native source-lost disposition of a DETACHED engine's bootstrap-only root.
     * A separate native transition: it never sets originalEndConfirmed/originalCloseConfirmed, never writes a
     * participant/permit/barrier, and is never recorded as Acked. Eligibility needs POSITIVE coverage — rows 0 is
     * necessary, not sufficient: monotone root latches clear (nonBootstrapUse / retiredUnknownLatch, set by the
     * stage/retire transactions), no resource or bootstrap row of the engine, no callback in flight, no staged
     * head, every remaining receipt a bootstrap-family request whose effect is proven terminal, every current or
     * pending-cancel ticket purpose-bound to bootstrap (D240). Anything else keeps the root and its obligations.
     * Returns true when the root was closed. Runs on the original (or process) serial. */
    internal fun sourceLostDispositionFor(engineId:String):Boolean {
        val result=ledger.v2Transaction {
            val a=attachments.values.firstOrNull {it.engineId==engineId} ?: return@v2Transaction false
            if(a.closed || !a.completionSession.detached || a.callbacksInFlight!=0)return@v2Transaction false
            val stream=read("request_stream",a.rootId) ?: return@v2Transaction false
            if(stream.optBoolean("nonBootstrapUse") || stream.optBoolean("retiredUnknownLatch"))return@v2Transaction false
            val c=control()
            if(c.optJSONObject("bootstrap")?.optString("engineId")==engineId)return@v2Transaction false
            if(listOf("participant","permit","barrier").any {table ->ledger.v2Count(table)>0 && ledger.v2AnyForEngine(table,engineId)})return@v2Transaction false
            val bootstrapFamily=setOf("beginBootstrap","bootstrapDbVerified","bootstrapActualEnd")
            val receipts=mutableListOf<String>();val terminalReceipt=mutableMapOf<String,JSONObject>()
            for(lane in listOf("work","settle")) {
                val id=slot(a.rootId,lane)
                if(read("request_head",id)!=null)return@v2Transaction false // staged, not executed: not terminal
                val r=read("operation_receipt",id) ?: continue
                val method=r.optString("method");val value=r.optJSONObject("result") ?: return@v2Transaction false
                val terminal=method in bootstrapFamily && when(method) {
                    "beginBootstrap"->value.optString("code")=="Busy" ||
                        (value.optString("code")=="Granted" && c.optJSONObject("bootstrap")?.optString("id")!=value.optString("capability"))
                    "bootstrapDbVerified"->value.optString("code")=="Ready"
                    else->value.optString("code")=="Ended"
                }
                if(!terminal)return@v2Transaction false
                receipts.add(id);terminalReceipt[lane]=r
            }
            val producers=listOf("dartRoot","nativeDispatcher").map {p ->p to (read("request_producer","${a.rootId}:$p") ?: return@v2Transaction false)}
            for((_,row) in producers)for(lane in listOf("work","settle")) {
                val state=row.getJSONObject(lane)
                state.optJSONObject("current")?.let {cur ->
                    // Classified only as (a) a purpose-bound bootstrap ticket never assigned, or (b) the ticket whose
                    // own assigned request is this lane's terminal bootstrap-family receipt (staged with a bootstrap
                    // method). An unlabelled unassigned ticket is UNKNOWN and keeps the root.
                    val unassignedBootstrap=cur.optString("purpose")=="bootstrap" && !state.has("assignedSeq")
                    val own=terminalReceipt[lane]?.optJSONObject("handle")
                    val stagedBootstrap=state.has("assignedSeq") && own!=null && own.optString("producer")==cur.optString("producer") &&
                        own.optLong("intentOrdinal",-1)==cur.optLong("intentOrdinal",-2) && own.optLong("seq",-1)==state.optLong("assignedSeq",-2)
                    if(!unassignedBootstrap && !stagedBootstrap)return@v2Transaction false
                }
                state.optJSONObject("unassignedCancel")?.let {cache ->
                    if(!cache.flag("acked") && cache.getJSONObject("ticket").optString("purpose")!="bootstrap")return@v2Transaction false
                }
            }
            // Disposition (one transaction): retire proven-unassigned bootstrap tickets, clear their pins/caches as
            // source_lost, drop terminal receipts (cursor kept in the stream until the root itself is removed),
            // then remove producer/stream rows. Native-only bookkeeping counter, no consumer evidence forged.
            for(id in receipts)ledger.v2Delete("operation_receipt",id)
            for((p,_) in producers)ledger.v2Delete("request_producer","${a.rootId}:$p")
            ledger.v2Delete("request_stream",a.rootId)
            c.put("sourceLostDispositions",c.optLong("sourceLostDispositions")+1);write("control","1",c)
            a.admissionClosed=true;a.closed=true;attachments.remove(a.rootId)
            true
        }
        return result
    }
}
