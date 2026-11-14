package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject

/** Native test adapter shared by Robolectric and JSON-lines JVM host. No expected projections enter it. */
internal class CampaignV2GoldenDriver(private val vectors:JSONObject):AutoCloseable {
    private lateinit var db:SQLiteDatabase
    private var file:java.io.File?=null
    private lateinit var ledger:CampaignLedger
    private lateinit var owner:CampaignAttachment
    private val ids=vectors.getJSONObject("ids")
    private val issued=mutableMapOf<String,JSONObject>()
    private var lastStage:JSONObject?=null
    private var dropNext=false
    fun reset(seed:JSONObject) {
        val supported=setOf("schemaVersion","health","rootAttached","fixedNativeRootsReserved","issuedTickets","acceptedThrough.work","acceptedThrough.settle","evaluationReqSeq","receiptCount")
        if(seed.keys().asSequence().any {it !in supported} || seed.optLong("schemaVersion",2)!=2L || seed.optLong("receiptCount")!=0L ||
            seed.optLong("acceptedThrough.work")!=0L || seed.optLong("acceptedThrough.settle")!=0L)throw ControlError("Unsupported")
        if(::db.isInitialized)db.close()
        file?.delete()
        file=java.io.File.createTempFile("campaign-golden-",".db")
        db=SQLiteDatabase.openOrCreateDatabase(file!!,null)
        ledger=CampaignLedger(db,ids.text("process"),{1000L},{1000000L})
        ledger.v2Transaction {
            val control=ledger.v2Read("control","1")!!.put("ledgerEpoch",ids.text("ledger")).put("health",seed.text("health"))
                .put("boundDbUuid",ids.text("db")).put("evaluationReqSeq",seed.optLong("evaluationReqSeq")).put("evaluationDoneSeq",0L)
            ledger.v2Write("control","1",control)
        }
        ledger.v2RecoveryRegistered=true // explicit native harness registration fixture; OS scheduling is tested separately
        owner=ledger.v2.attach(uuid())
        for(lane in listOf("work","settle"))issued[lane]=issue("dartRoot",lane,ids.text("nonce"),ids.text("consumer"))
    }
    private fun status()=ledger.v2.call(owner,"status",obj("protocol" to 2))
    private fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
    private fun issue(producer:String,lane:String,nonce:String=uuid(),consumer:String=uuid()):JSONObject {
        val status=ledger.v2.call(owner,"status",obj("protocol" to 2),producer)
        return ledger.v2.call(owner,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to ids.text("ledger"),"processEpoch" to ledger.processEpoch,"rootId" to owner.rootId,
            "producer" to producer,"producerCapability" to owner.capabilities.getValue(producer),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),
            "intentNonce" to nonce,"consumerOwner" to consumer,"lane" to lane),producer).getJSONObject("ticket")
    }
    private fun translate(value:Any?):Any?=when(value) {
        is JSONObject -> {
            val result=JSONObject()
            value.keys().forEach {key ->result.put(key,when(key) {
                "rootId"->owner.rootId
                "producerCapability"->owner.capabilities.getValue(value.optString("producer","dartRoot"))
                "intentTicket"->issued.getValue(value.text("lane")).getString("intentTicket")
                "requestId"->"r2:${owner.rootId}:${if(value.text("lane")=="work")"w" else "s"}:${value.number("seq")}"
                "digest"->{
                    val ticket=issued.getValue(value.text("lane"));val core=JSONObject(ticket.toString()).apply {remove("intentTicket");remove("producerCapability")}
                    digest(canonical(obj("ticketCore" to core,"seq" to value.number("seq"),"command" to obj("businessMethod" to "requestEvaluation","payload" to obj("dbUuid" to ids.text("db"))))))
                }
                else->translate(value.opt(key))
            })}
            result
        }
        is JSONArray -> JSONArray((0 until value.length()).map {translate(value.opt(it))})
        else -> value
    }
    private fun project(reply:JSONObject):JSONObject {
        val projected=JSONObject(reply.toString())
        reply.optJSONObject("reply")?.getJSONObject("result")?.let {value ->value.keys().forEach {projected.put(it,value.get(it))}}
        val state=status()
        for(lane in listOf("work","settle")) {
            val current=state.getJSONObject("lanes").getJSONObject(lane)
            projected.put("acceptedThrough.$lane",current.get("acceptedThrough")).put("nextSeq.$lane",current.get("nextSeq"))
        }
        projected.put("evaluationReqSeq",state.number("evaluationReqSeq")).put("receiptCount",count("operation_receipt"))
            .put("newAllocationCount",count("participant")+count("permit")+count("barrier"))
            .put("producerIntentOrdinal",issued.getValue("work").number("intentOrdinal"))
            .put("assignedSeq",(reply.optJSONObject("handle")?.opt("seq") ?: JSONObject.NULL))
        return projected
    }
    private fun rpc(method:String,args:JSONObject,producer:String="dartRoot"):JSONObject {
        val value=ledger.v2.call(owner,method,args,producer)
        if(dropNext) {dropNext=false;return project(value)} // only delivery is lost; committed SQLite state remains authoritative
        return project(value)
    }
    fun act(action:String,args:JSONObject):JSONObject=try {
        when(action) {
            "rpc"->{
                val rpc=args.getJSONObject("rpc");val method=rpc.text("method");val wire=translate(rpc.getJSONObject("args")) as JSONObject
                if(method=="stageRequest")lastStage=JSONObject(wire.toString())
                rpc(method,wire)
            }
            "drop_next_reply"->{dropNext=true;project(JSONObject())}
            "inject_rollback"->{ledger.v2.beforeReceiptForTest={throw ControlError("StorageWait")};project(JSONObject())}
            "stage_with_delta"->{val wire=JSONObject(lastStage!!.toString());wire.put("expectedNext",wire.number("expectedNext")+args.number("seqDelta"));rpc("stageRequest",wire)}
            "stage_with_other_nonce"->{val ticket=issue("nativeDispatcher","work");rpc("stageRequest",obj("ticket" to ticket,"expectedNext" to status().getJSONObject("lanes").getJSONObject("work").number("nextSeq"),"command" to lastStage!!.getJSONObject("command")),"nativeDispatcher")}
            "legacy_rpc"->rejectLegacyControlV1()
            "gc"->{ledger.v2Transaction {ledger.v2Collect()};project(JSONObject())}
            "native_complete_evaluation"->{ledger.v2.nativeRequest(owner,"requestEvaluation",obj("dbUuid" to ids.text("db")));project(JSONObject())}
            "cross_lane_consume"->{
                val t=issued.getValue("work")
                val staged=ledger.v2.call(owner,"stageRequest",obj("ticket" to t,"expectedNext" to 1L,"command" to obj("businessMethod" to "requestEvaluation","payload" to obj("dbUuid" to ids.text("db")))))
                val h=staged.getJSONObject("handle");ledger.v2.call(owner,"executeRequest",obj("handle" to h))
                rpc("consumeRequest",obj("handle" to JSONObject(h.toString()).put("lane",args.text("targetLane")),"consumption" to "observed"))
            }
            else->throw ControlError("Unsupported")
        }
    }catch(e:ControlError) {project(obj("error" to e.code,"accepted" to if(e.code in setOf("Fault","UnknownDisposition"))null else false))}
    fun snapshot()=project(JSONObject())
    override fun close(){db.close();file?.delete()}
}
