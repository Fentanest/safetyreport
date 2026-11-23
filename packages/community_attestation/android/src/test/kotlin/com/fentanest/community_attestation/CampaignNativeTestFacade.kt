package com.fentanest.community_attestation

import org.json.JSONObject

/** Host/test protocol producer only. Never a production raw-I/O/Dart-Future observer. */
private object NativeDispatchTestState {
    class State {
        val locks=mapOf("work" to Any(),"settle" to Any())
        val pending=java.util.concurrent.ConcurrentHashMap<String,JSONObject>()
        val callbacks=mutableMapOf<String,CampaignControlV2.Callback>()
    }
    private val values=java.util.WeakHashMap<CampaignAttachment,State>()
    @Synchronized fun state(a:CampaignAttachment)=values.getOrPut(a){State()}
}
internal val CampaignAttachment.nativeLocks get()=NativeDispatchTestState.state(this).locks
internal val CampaignAttachment.nativePending get()=NativeDispatchTestState.state(this).pending
internal class NativeTestEffect internal constructor(internal val callback:CampaignControlV2.Callback){internal var ended=false}
/** Observation only: does not attach, allocate, collect or claim source completion. */
internal fun NativeCompletionSession.nativeControlSnapshot():JSONObject {
    val ledger=boundLedger;val a=root
    val producers=if(ledger==null || a==null || a.closed)null else synchronized(ledger) {
        JSONObject().apply {for(producer in listOf("dartRoot","nativeDispatcher")) {
            val row=ledger.v2Read("request_producer","${a.rootId}:$producer") ?: throw ControlError("Fault")
            put(producer,JSONObject().apply {for(lane in listOf("work","settle")) {
                val state=row.getJSONObject(lane);val cancellation=state.optJSONObject("unassignedCancel")
                put(lane,obj("issued" to state.number("issued"),"retired" to state.number("retired"),"current" to state.has("current"),
                    "assignedSeq" to state.opt("assignedSeq"),"pendingCancel" to (cancellation!=null && !cancellation.flag("acked")),"cancelCache" to (cancellation!=null)))
            }})
        }}
    }
    return obj("closing" to closing,"detached" to detached,"scopeClosed" to scopeClosed,"admissionClosed" to a?.admissionClosed,"producers" to producers)
}
internal fun CampaignControlV2.beginNativeEffect(a:CampaignAttachment)=NativeTestEffect(beginCallback(a))
internal fun CampaignControlV2.endNativeEffect(effect:NativeTestEffect) {
    if(effect.ended)return
    val owner=releaseCallbackReference(effect.callback);effect.ended=true
    owner.completionSession.boundLedger!!.v2Transaction {owner.completionSession.boundLedger!!.v2Collect()}
}
    /** Native producers share the same two heads. Failed/uncertain intentions stay bound in their fixed slot. */
internal fun CampaignControlV2.nativeRequest(a:CampaignAttachment,method:String,payload:JSONObject,
        consume:(JSONObject)->Unit={}):JSONObject {
        val ledger=a.completionSession.boundLedger ?: throw ControlError("CompletionUnavailable")
        check(ledger.v2===this)
        fun copy(value:JSONObject)=JSONObject(value.toString())
        val state=NativeDispatchTestState.state(a)
        val lane=controlV2Lane(method)
        return synchronized(a.nativeLocks.getValue(lane)) {
            val command=obj("businessMethod" to method,"payload" to copy(payload))
            var pending=a.nativePending[lane]
            if(pending!=null && canonical(pending.getJSONObject("command"))!=canonical(command))throw ControlError("UnknownDisposition")
            if(pending==null) {
                state.callbacks.getOrPut(lane){beginCallback(a)}
                val snapshot=call(a,"status",obj("protocol" to 2),"nativeDispatcher")
                pending=obj("command" to command,"issue" to obj("protocol" to 2,"ledgerEpoch" to snapshot.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,
                    "rootId" to a.rootId,"producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),
                    "intentOrdinal" to snapshot.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to (ledger.v2Transaction {ledger.nativeConsumer(a,payload)} ?: uuid()),"lane" to lane))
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
                consume(value) // synchronous original owner adoption before ACK
                p.put("value",copy(value))
                call(a,"consumeRequest",obj("handle" to handle,"consumption" to "metadata_registered"),"nativeDispatcher")
                p.put("consumed",true)
            }
            val ack=call(a,"ackRequest",obj("handle" to handle),"nativeDispatcher")
            if(ack.text("disposition")=="AckDeferred")throw ControlError("StorageWait")
            a.nativePending.remove(lane)
            releaseCallbackReference(state.callbacks.remove(lane) ?: throw ControlError("Fault"))
            ledger.v2Transaction {ledger.v2Collect()}
            copy(p.getJSONObject("value"))
        }
    }
