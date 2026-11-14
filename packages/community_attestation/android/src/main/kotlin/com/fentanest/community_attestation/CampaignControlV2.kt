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

/** Native-created, object-bound authority. A caller's engine/root strings never create authority. */
internal class CampaignAttachment internal constructor(val engineId:String, val rootId:String, val generation:Long) {
    var admissionClosed=false
        internal set
    var closed=false
        internal set
    internal var nativeEffectsInFlight=0
    internal val repairJobs=mutableSetOf<String>()
    internal val nativeLocks=mapOf("work" to Any(),"settle" to Any())
    internal val nativePending=mutableMapOf<String,JSONObject>()
    internal val capabilities=mapOf("dartRoot" to secret(), "nativeDispatcher" to secret())
    companion object {
        private fun secret()=base64Url(ByteArray(32).also {SecureRandom().nextBytes(it)})
    }
}

/** Two heads per root, four issuer slots. All state access runs on the ledger's SQLite boundary. */
internal class CampaignControlV2(private val ledger:CampaignLedger) {
    internal var beforeReceiptForTest:(()->Unit)?=null
    private val key=ByteArray(32).also {SecureRandom().nextBytes(it)}
    private val attachments=mutableMapOf<String,CampaignAttachment>()
    private fun reply(disposition:String,vararg fields:Pair<String,Any?>)=obj("disposition" to disposition,"grant" to false,*fields)
    private fun slot(root:String,lane:String)="$root:$lane"
    private fun read(table:String,id:String)=ledger.v2Read(table,id)
    private fun write(table:String,id:String,value:JSONObject)=ledger.v2Write(table,id,value)
    val legacyAttachment=attach(uuid())
    val schedulerAttachment=attach(uuid()) // process-fixed roots, reserved before engines
    private fun copy(v:JSONObject)=JSONObject(v.toString())
    private fun control()=read("control","1") ?: throw ControlError("Fault")
    private fun next(n:Long):Long {if(n==Long.MAX_VALUE)throw ControlError("SequenceExhausted");return n+1}
    fun attach(engineId:String):CampaignAttachment=ledger.v2Transaction {
        attachments.values.firstOrNull {it.engineId==engineId}?.let {return@v2Transaction it}
        if(ledger.v2Count("request_stream")>=10000)throw ControlError("CapacityWait") // two lane slots per root in each 20k table
        val c=control();val gen=next(c.optLong("attachmentGeneration"));c.put("attachmentGeneration",gen);write("control","1",c)
        val a=CampaignAttachment(engineId,uuid(),gen)
        write("request_stream",a.rootId,obj("id" to a.rootId,"engineId" to engineId,"generation" to gen,
            "work" to 0L,"settle" to 0L))
        for(p in listOf("dartRoot","nativeDispatcher"))write("request_producer","${a.rootId}:$p",obj("id" to "${a.rootId}:$p",
            "work" to obj("issued" to 0L,"retired" to 0L),"settle" to obj("issued" to 0L,"retired" to 0L)))
        attachments[a.rootId]=a
        a
    }
    private fun checkAttachment(a:CampaignAttachment) {
        if(a.closed || attachments[a.rootId] !== a)throw ControlError("Foreign")
    }
    internal fun checkNativeAdmission(a:CampaignAttachment) {checkAttachment(a);if(a.admissionClosed)throw ControlError("InvalidTransition")}
    fun closeAdmission(a:CampaignAttachment)=ledger.v2Transaction {checkAttachment(a);a.admissionClosed=true}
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
    private fun core(t:JSONObject)=obj(*listOf("protocol","ledgerEpoch","processEpoch","rootId","lane","producer","intentOrdinal","intentNonce","consumerOwner").map {it to t.get(it)}.toTypedArray())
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
            "needsEvaluation" to (c.number("evaluationReqSeq")>c.number("evaluationDoneSeq")),"evaluationReqSeq" to c.number("evaluationReqSeq"),
            "evaluationScheduledThrough" to c.optLong("evaluationScheduledThrough"),"evaluationDoneSeq" to c.number("evaluationDoneSeq"),
            "evaluationDueMs" to c.opt("evaluationDueMs"),"capacityWait" to (ledger.v2Count("operation_receipt")>=20000),
            "producerCapability" to a.capabilities.getValue(caller),
            "nextIntentOrdinal" to obj("work" to next(p.getJSONObject("work").number("issued")),"settle" to next(p.getJSONObject("settle").number("issued"))),
            "lanes" to obj("work" to laneState(a,"work"),"settle" to laneState(a,"settle")))
    }
    fun call(a:CampaignAttachment,method:String,args:JSONObject,caller:String="dartRoot"):JSONObject {
        validateControlV2Input(method,args)
        return ledger.v2Transaction {
            checkAttachment(a)
            when(method) {
                "status","processIncarnation" -> status(a,caller)
                "laneSnapshot" -> {identity(a,args);obj("protocol" to 2,"ledgerEpoch" to args.get("ledgerEpoch"),"processEpoch" to ledger.processEpoch,
                    "rootId" to a.rootId,"code" to control().text("health"),"grant" to false,"lane" to args.text("lane"),"state" to laneState(a,args.text("lane")))}
                "unitRetry" -> {identity(a,args);ledger.v2UnitRetry(args)}
                "issueIntentTicket" -> issue(a,args,caller)
                "stageRequest","resolveRequest" -> stage(a,args,caller,method=="resolveRequest")
                "executeRequest","cancelUnaccepted","consumeRequest","ackRequest" -> handle(a,method,args,caller)
                else -> throw ControlError("Unsupported")
            }
        }.also {if(method in setOf("executeRequest","cancelUnaccepted","ackRequest"))ledger.v2AfterCommit?.invoke()}
    }
    /** Native producers share the same two heads. Failed/uncertain intentions stay bound in their fixed slot. */
    fun nativeRequest(a:CampaignAttachment,method:String,payload:JSONObject,
        consume:(JSONObject)->Unit={},finalize:((JSONObject,JSONObject)->JSONObject)?=null):JSONObject {
        val lane=controlV2Lane(method)
        return synchronized(a.nativeLocks.getValue(lane)) {
            val command=obj("businessMethod" to method,"payload" to copy(payload))
            var pending=a.nativePending[lane]
            if(pending!=null && canonical(pending.getJSONObject("command"))!=canonical(command))throw ControlError("UnknownDisposition")
            if(pending==null) {
                val snapshot=call(a,"status",obj("protocol" to 2),"nativeDispatcher")
                pending=obj("command" to command,"issue" to obj("protocol" to 2,"ledgerEpoch" to snapshot.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,
                    "rootId" to a.rootId,"producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),
                    "intentOrdinal" to snapshot.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to lane))
                a.nativePending[lane]=pending
            }
            val p=pending
            if(!p.has("ticket"))p.put("ticket",call(a,"issueIntentTicket",p.getJSONObject("issue"),"nativeDispatcher").getJSONObject("ticket"))
            if(!p.has("handle")) {
                val t=p.getJSONObject("ticket")
                val seq=call(a,"status",obj("protocol" to 2),"nativeDispatcher").getJSONObject("lanes").getJSONObject(lane).number("nextSeq")
                val resolved=call(a,"resolveRequest",obj("ticket" to t,"expectedNext" to seq),"nativeDispatcher")
                val prepared=when(resolved.text("disposition")) {
                    "PreparedMine","AcceptedMine" -> resolved
                    "NotPreparedThisIntent" -> call(a,"stageRequest",obj("ticket" to t,"expectedNext" to resolved.getJSONObject("laneState").number("nextSeq"),"command" to command),"nativeDispatcher")
                    else -> throw ControlError("UnknownDisposition")
                }
                if(!prepared.has("handle"))throw ControlError("StorageWait")
                p.put("handle",prepared.getJSONObject("handle"))
            }
            val handle=p.getJSONObject("handle")
            if(!p.optBoolean("consumed")) {
                var value=call(a,"executeRequest",obj("handle" to handle),"nativeDispatcher").getJSONObject("reply").getJSONObject("result")
                if(finalize!=null)value=finalize(handle,value)
                consume(value) // synchronous original owner adoption before ACK
                p.put("value",copy(value))
                call(a,"consumeRequest",obj("handle" to handle,"consumption" to "metadata_registered"),"nativeDispatcher")
                p.put("consumed",true)
            }
            val ack=call(a,"ackRequest",obj("handle" to handle),"nativeDispatcher")
            if(ack.text("disposition")=="AckDeferred")throw ControlError("StorageWait")
            a.nativePending.remove(lane)
            copy(p.getJSONObject("value"))
        }
    }
    internal fun takeRepair(a:CampaignAttachment,h:JSONObject):List<String>?=ledger.v2Transaction {
        checkAttachment(a)
        val id=slot(a.rootId,h.text("lane"));val r=read("operation_receipt",id) ?: throw ControlError("Foreign")
        if(canonical(r.getJSONObject("handle"))!=canonical(h) || r.text("method")!="repairPendingDeliveries")throw ControlError("Foreign")
        if(!r.flag("pinned") || !a.repairJobs.add(id))return@v2Transaction null
        a.nativeEffectsInFlight++
        val tickets=r.getJSONObject("result").getJSONArray("tickets")
        (0 until tickets.length()).map {tickets.getString(it)}
    }
    internal fun releaseRepair(a:CampaignAttachment,h:JSONObject)=ledger.v2Transaction {
        if(a.repairJobs.remove(slot(a.rootId,h.text("lane"))))a.nativeEffectsInFlight--
    }
    internal fun completeRepair(a:CampaignAttachment,h:JSONObject,value:JSONObject):JSONObject=ledger.v2Transaction {
        checkAttachment(a)
        val id=slot(a.rootId,h.text("lane"));val r=read("operation_receipt",id) ?: throw ControlError("Fault")
        if(canonical(r.getJSONObject("handle"))!=canonical(h) || r.text("method")!="repairPendingDeliveries")throw ControlError("Foreign")
        if(!controlV2Matches(controlV2Schemas.getJSONObject("result_repairPendingDeliveries"),value))invalid()
        write("operation_receipt",id,r.put("result",copy(value)).put("pinned",false))
        copy(value)
    }
    private fun issue(a:CampaignAttachment,t:JSONObject,caller:String):JSONObject {
        val p=producer(a,t,caller);val lane=t.text("lane");val state=p.getJSONObject(lane);val ordinal=t.number("intentOrdinal")
        val current=state.optJSONObject("current")
        if(ordinal<=state.number("retired"))throw ControlError("Retired")
        if(current!=null) {
            if(canonical(core(current))!=canonical(core(t)))throw ControlError("IntentOwnerMismatch")
            return reply("IssuedMine","ticket" to current)
        }
        if(a.admissionClosed && lane=="work")throw ControlError("InvalidTransition")
        if(ordinal!=next(state.number("issued")))throw ControlError("Gap")
        val ticket=copy(t).put("intentTicket",sign(core(t)))
        state.put("issued",ordinal).put("current",ticket);write("request_producer","${a.rootId}:$caller",p)
        return reply("IssuedMine","ticket" to ticket)
    }
    private fun unassigned(a:CampaignAttachment,t:JSONObject)=reply("NotPreparedThisIntent","ticket" to t,"intentState" to "unassigned","laneState" to laneState(a,t.text("lane")))
    private fun sameTicket(x:JSONObject,y:JSONObject)=canonical(core(x))==canonical(core(y))
    private fun stage(a:CampaignAttachment,args:JSONObject,caller:String,resolve:Boolean):JSONObject {
        val t=args.getJSONObject("ticket");val p=authenticate(a,t,caller);val lane=t.text("lane");val state=p.getJSONObject(lane)
        if(t.number("intentOrdinal")<=state.number("retired"))return reply("RetiredMine","intentState" to "retired")
        val current=state.optJSONObject("current") ?: return reply("UnknownDisposition","intentState" to "unknown")
        if(!sameTicket(t,current))throw ControlError("IntentOwnerMismatch")
        val id=slot(a.rootId,lane);val head=read("request_head",id);val receipt=read("operation_receipt",id)
        val owned=(receipt ?: head)?.takeIf {sameTicket(it.getJSONObject("handle"),t)}
        if(owned!=null) {
            if(!resolve && digest(canonical(obj("ticketCore" to core(t),"seq" to owned.getJSONObject("handle").number("seq"),"command" to args.getJSONObject("command"))))!=owned.getJSONObject("handle").text("digest"))throw ControlError("IntentPayloadChanged")
            if(args.number("expectedNext")!=owned.getJSONObject("handle").number("seq"))throw ControlError("Gap")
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
        val seq=args.number("expectedNext");val h=copy(t).put("seq",seq).put("requestId","r2:${a.rootId}:${if(lane=="work")"w" else "s"}:$seq")
            .put("digest",digest(canonical(obj("ticketCore" to core(t),"seq" to seq,"command" to command))))
        write("request_head",id,obj("id" to id,"handle" to h,"command" to command))
        state.put("assignedSeq",seq);write("request_producer","${a.rootId}:$caller",p)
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
            if(m=="executeRequest")throw ControlError("Retired")
            return reply(if(m=="ackRequest")"AlreadyAcked" else "RetiredMine","intentState" to "retired")
        }
        val r=read("operation_receipt",id);val head=read("request_head",id);val row=r ?: head ?: throw ControlError("UnknownDisposition")
        if(canonical(row.getJSONObject("handle"))!=canonical(h))throw ControlError("IntentOwnerMismatch")
        when(m) {
            "executeRequest","cancelUnaccepted" -> {
                if(r!=null)return accepted(r,true)
                if(a.admissionClosed && lane=="work" && m!="cancelUnaccepted")throw ControlError("InvalidTransition")
                val command=row.getJSONObject("command")
                val value=if(m=="cancelUnaccepted")obj("code" to "Cancelled","grant" to false,"replayed" to false)
                    else ledger.v2Execute(command.text("businessMethod"),command.getJSONObject("payload"),a.engineId,h)
                if(canonical(value).toByteArray(Charsets.UTF_8).size>8192)throw ControlError("CapacityWait")
                beforeReceiptForTest?.invoke()
                val receipt=obj("id" to id,"handle" to h,"method" to command.text("businessMethod"),"result" to value,"refs" to org.json.JSONArray(command.getJSONObject("payload").keys().asSequence().map {command.getJSONObject("payload").opt(it)}.filterIsInstance<String>().filter {runCatching {java.util.UUID.fromString(it).toString()==it}.getOrDefault(false)}.toList()),"consumed" to false,"pinned" to (command.text("businessMethod")=="repairPendingDeliveries" && m!="cancelUnaccepted"),"cancelled" to (m=="cancelUnaccepted"))
                write("operation_receipt",id,receipt)
                val s=stream(a);s.put(lane,seq);write("request_stream",a.rootId,s)
                ledger.v2Delete("request_head",id)
                return accepted(receipt,false)
            }
            "consumeRequest" -> {
                if(r==null)throw ControlError("InvalidTransition")
                val consumption=args.text("consumption")
                if(r.has("consumption") && r.text("consumption")!=consumption)throw ControlError("IntentOwnerMismatch")
                write("operation_receipt",id,r.put("consumed",true).put("consumption",consumption))
                return reply("Consumed","accepted" to true)
            }
            "ackRequest" -> {
                if(r==null || !r.flag("consumed"))throw ControlError("InvalidTransition")
                if(r.flag("pinned"))return reply("AckDeferred","accepted" to true)
                ledger.v2Delete("operation_receipt",id)
                state.put("retired",ordinal).remove("current");state.remove("assignedSeq");write("request_producer","${a.rootId}:$caller",p)
                ledger.v2Collect()
                return reply("Acked","accepted" to true)
            }
        }
        throw ControlError("Unsupported")
    }
}
