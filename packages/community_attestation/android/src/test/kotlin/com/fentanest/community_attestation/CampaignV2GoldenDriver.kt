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
    private var initialAllocations=0L
    private var capacityParent:String?=null
    private var capacityPermit:String?=null
    private var originalSettle:JSONObject?=null
    private var originalSettleTicket:JSONObject?=null
    private var capacityWork:JSONObject?=null
    private var actualClose:JSONObject?=null
    private var admissionRecovered=false
    private var normalDb:SQLiteDatabase?=null
    private var normalFile:java.io.File?=null
    private var normalBefore:List<String>?=null
    private var bootstrapVerifications=0L
    private var sqlCommits=0L
    fun reset(seed:JSONObject) {
        val supported=setOf("schemaVersion","health","rootAttached","activeDriverOwnedByOtherRoot","fixedCampaignRoots","issuedTickets","acceptedThrough.work","acceptedThrough.settle","receiptCount","newAllocationCount","rootCount","reservedReceiptSlots","ownedInUsePermit","ownSettleHeadConsumedAckPending")
        if(seed.keys().asSequence().any {it !in supported} || seed.optLong("schemaVersion",2)!=2L || (seed.optLong("receiptCount")!=0L && !seed.has("rootCount")) || !seed.optBoolean("rootAttached",true))throw ControlError("Unsupported")
        if(::db.isInitialized)db.close()
        file?.delete()
        file=java.io.File.createTempFile("campaign-golden-",".db")
        db=SQLiteDatabase.openOrCreateDatabase(file!!,null)
        ledger=CampaignLedger(db,ids.text("process"),{1000L},{1000000L})
        ledger.v2Transaction {
            val control=ledger.v2Read("control","1")!!.put("ledgerEpoch",ids.text("ledger")).put("health",seed.text("health"))
                .put("boundDbUuid",ids.text("db"))
            ledger.v2Write("control","1",control)
        }
        owner=ledger.v2.attach(uuid())
        if(seed.optBoolean("activeDriverOwnedByOtherRoot")) {
            val busy=ledger.v2.attach(uuid())
            val h=ledger.v2.nativeRequest(busy,"enterOrCoalesceDriver",obj("dbUuid" to ids.text("db"))).text("handle")
            ledger.v2.nativeRequest(busy,"enterUnit",obj("handle" to h))
        }
        initialAllocations=count("participant")+count("permit")+count("barrier")
        for(lane in listOf("work","settle"))issued[lane]=issue("dartRoot",lane,ids.text("nonce"),ids.text("consumer"))
        if(seed.has("rootCount")) {
            if(seed.number("rootCount")!=10000L || seed.number("receiptCount")!=19999L || seed.number("reservedReceiptSlots")!=20000L)throw ControlError("Unsupported")
            seedCapacity()
        }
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
                    digest(canonical(obj("ticketCore" to core,"seq" to value.number("seq"),"command" to obj("businessMethod" to "enterOrCoalesceDriver","payload" to obj("dbUuid" to ids.text("db"))))))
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
        projected.put("receiptCount",count("operation_receipt"))
            .put("newAllocationCount",count("participant")+count("permit")+count("barrier")-initialAllocations)
            .put("producerIntentOrdinal",issued.getValue("work").number("intentOrdinal"))
            .put("assignedSeq",(reply.optJSONObject("handle")?.opt("seq") ?: JSONObject.NULL))
        projected.put("rootGcCount",if(owner.closed)1L else 0L).put("existingRootAdmissionRecovered",admissionRecovered)
            .put("bootstrapVerifiedCount",bootstrapVerifications).put("actualSqlCommits",sqlCommits)
        return projected
    }
    private fun rpc(method:String,args:JSONObject,producer:String="dartRoot"):JSONObject {
        val value=ledger.v2.call(owner,method,args,producer)
        if(dropNext) {dropNext=false;return project(value)} // only delivery is lost; committed SQLite state remains authoritative
        return project(value)
    }
    private fun direct(method:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(owner,method,obj(*fields))
    private fun lifecycleNotice()=JSONObject(owner.completionSession.currentBinding()!!.toString()).put("protocol",2).put("producer","dartRoot").put("sessionId",owner.completionSession.sessionId).put("completionId",uuid()).put("ownerRevision",1L)
    private fun seedCapacity() {
        capacityParent=direct("enterOrCoalesceDriver","dbUuid" to ids.text("db")).text("handle");direct("enterUnit","handle" to capacityParent)
        capacityPermit=direct("beginWrite","handle" to capacityParent,"dbUuid" to ids.text("db")).text("permitId");direct("enterWrite","permitId" to capacityPermit)
        val consumer=ledger.v2Read("participant",capacityParent!!)!!.text("consumerOwner")
        val ticket=issue("nativeDispatcher","settle",consumer=consumer);originalSettleTicket=ticket
        val h=ledger.v2.call(owner,"stageRequest",obj("ticket" to ticket,"expectedNext" to 1L,"command" to obj("businessMethod" to "revoke","payload" to obj("handle" to capacityParent))),"nativeDispatcher").getJSONObject("handle")
        ledger.v2.call(owner,"executeRequest",obj("handle" to h),"nativeDispatcher");ledger.v2.call(owner,"consumeRequest",obj("handle" to h,"consumption" to "metadata_registered"),"nativeDispatcher");originalSettle=h
        db.beginTransaction()
        try {
            repeat(10000-count("request_stream").toInt()) {
                val root=uuid();db.execSQL("INSERT INTO request_stream(id,body) VALUES(?,?)",arrayOf(root,obj("id" to root,"engineId" to uuid(),"generation" to (it+4L),"work" to 1L,"settle" to 1L).toString()))
                for(producer in listOf("dartRoot","nativeDispatcher")) {
                    val id="$root:$producer";db.execSQL("INSERT INTO request_producer(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id,"work" to obj("issued" to 1L,"retired" to 0L),"settle" to obj("issued" to 1L,"retired" to 0L)).toString()))
                }
            }
            val roots=db.rawQuery("SELECT id FROM request_stream",null).use {c ->buildList {while(c.moveToNext())add(c.getString(0))}}
            for(root in roots)if(root!=owner.rootId)for(lane in listOf("work","settle")) {
                val id="$root:$lane"
                // Materialized unavailable-owner fixture receipts reserve actual SQLite slots; never inferred counters.
                db.execSQL("INSERT INTO operation_receipt(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id,"method" to "enterOrCoalesceDriver","refs" to JSONArray(),"pinned" to false,"consumed" to false,
                    "result" to obj("code" to "Coalesced","grant" to false,"replayed" to false)).toString()))
            }
            db.setTransactionSuccessful()
        }finally {db.endTransaction()}
    }
    private fun normalValues():List<String> {
        val other=normalDb ?: throw ControlError("Unavailable")
        return listOf("personal_fixture","outbox_fixture","session_fixture").map {table ->other.rawQuery("SELECT value FROM $table",null).use {it.moveToFirst();it.getString(0)}}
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
            "fill_reserved_receipt"->{
                val staged=ledger.v2.call(owner,"stageRequest",obj("ticket" to issued.getValue("work"),"expectedNext" to status().getJSONObject("lanes").getJSONObject("work").number("nextSeq"),
                    "command" to obj("businessMethod" to "enterOrCoalesceDriver","payload" to obj("dbUuid" to ids.text("db")))))
                capacityWork=staged.getJSONObject("handle");rpc("executeRequest",obj("handle" to capacityWork))
            }
            "attach_root"->{ledger.v2.attach(uuid());project(JSONObject())}
            "settle_existing_root"->{
                ledger.v2.call(owner,"resolveRequest",obj("ticket" to originalSettleTicket,"expectedNext" to originalSettle!!.number("seq")),"nativeDispatcher")
                ledger.v2.call(owner,"ackRequest",obj("handle" to originalSettle),"nativeDispatcher")
                db.execSQL("CREATE TABLE capacity_actual_sql(value INTEGER)");db.beginTransaction()
                try {db.execSQL("INSERT INTO capacity_actual_sql VALUES(1)");db.setTransactionSuccessful()}finally {db.endTransaction()}
                val ticket=issue("nativeDispatcher","settle",consumer=ledger.v2Read("permit",capacityPermit!!)!!.text("consumerOwner"))
                val h=ledger.v2.call(owner,"stageRequest",obj("ticket" to ticket,"expectedNext" to status().getJSONObject("lanes").getJSONObject("settle").number("nextSeq"),"command" to obj("businessMethod" to "actualTxnEnd","payload" to obj("permitId" to capacityPermit))),"nativeDispatcher").getJSONObject("handle")
                actualClose=h;val value=rpc("executeRequest",obj("handle" to h),"nativeDispatcher")
                value.put("actualClosed",ledger.v2Read("permit",capacityPermit!!)!!.text("state")=="Closed")
            }
            "ack_gc"->{
                for((h,p) in listOf(actualClose!! to "nativeDispatcher",capacityWork!! to "dartRoot")) {
                    ledger.v2.call(owner,"consumeRequest",obj("handle" to h,"consumption" to "metadata_registered"),p);ledger.v2.call(owner,"ackRequest",obj("handle" to h),p)
                }
                direct("end","handle" to capacityParent)
                val h=direct("enterOrCoalesceDriver","dbUuid" to ids.text("db")).text("handle")
                admissionRecovered=direct("enterUnit","handle" to h).flag("grant");direct("end","handle" to h);project(JSONObject())
            }
            "open_old_full_control_db_after_real_process_gone"->{
                normalFile=java.io.File.createTempFile("normal-preserved-",".db");normalDb=SQLiteDatabase.openOrCreateDatabase(normalFile!!,null)
                for(table in listOf("personal_fixture","outbox_fixture","session_fixture")) {normalDb!!.execSQL("CREATE TABLE $table(value TEXT)");normalDb!!.execSQL("INSERT INTO $table VALUES(?)",arrayOf("synthetic-$table"))}
                normalBefore=normalValues()
                db.beginTransaction()
                try {
                    ledger.v2Write("control","1",ledger.v2Read("control","1")!!.put("schemaVersion",1))
                    repeat(20000) {i ->db.execSQL("INSERT INTO operation_receipt(id,body) VALUES(?,?)",arrayOf("legacy-$i",obj("id" to "legacy-$i").toString()))}
                    db.setTransactionSuccessful()
                }finally {db.endTransaction()}
                db.close();db=SQLiteDatabase.openOrCreateDatabase(file!!,null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});owner=ledger.v2.attach(uuid())
                val now=normalValues();project(obj("legacyControlHistoryCleared" to (count("operation_receipt")==0L),"personalDataChanged" to (now[0]!=normalBefore!![0]),"normalOutboxChanged" to (now[1]!=normalBefore!![1]),"sessionChanged" to (now[2]!=normalBefore!![2])))
            }
            "verified_shared_bootstrap_and_write"->{
                val b=direct("beginBootstrap");val ready=direct("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to ids.text("db"));if(ready.text("code")=="Ready")bootstrapVerifications++
                val h=direct("enterOrCoalesceDriver","dbUuid" to ids.text("db")).text("handle");direct("enterUnit","handle" to h)
                val p=direct("beginWrite","handle" to h,"dbUuid" to ids.text("db")).text("permitId");direct("enterWrite","permitId" to p)
                normalDb!!.execSQL("CREATE TABLE actual_shared_write(value INTEGER)");normalDb!!.beginTransaction()
                try {normalDb!!.execSQL("INSERT INTO actual_shared_write VALUES(1)");normalDb!!.setTransactionSuccessful()}finally {normalDb!!.endTransaction()}
                sqlCommits=normalDb!!.rawQuery("SELECT count(*) FROM actual_shared_write",null).use {it.moveToFirst();it.getLong(0)}
                direct("actualTxnEnd","permitId" to p);direct("end","handle" to h);project(JSONObject())
            }
            "reject_boolean_completion_payload"->{validateControlV2Input("finishOwnedScope",obj("protocol" to 2,"resourcesEnded" to true));project(JSONObject())}
            "attempt_cross_session_finish"->{
                val other=NativeCompletionSession.engine();ledger.v2.attach(other.engineId,other)
                owner.completionSession.finishOwnedScope(lifecycleNotice().put("sessionId",other.sessionId));project(JSONObject())
            }
            "attempt_finish_with_live_native_resources"->{
                val h=direct("enterOrCoalesceDriver","dbUuid" to ids.text("db")).text("handle");direct("enterUnit","handle" to h)
                owner.completionSession.finishOwnedScope(lifecycleNotice());project(JSONObject())
            }
            "legacy_rpc"->rejectLegacyControlV1()
            "gc"->{ledger.v2Transaction {ledger.v2Collect()};project(JSONObject())}
            "native_complete_coalesced_request"->{ledger.v2.nativeRequest(owner,"enterOrCoalesceDriver",obj("dbUuid" to ids.text("db")));project(JSONObject())}
            "cross_lane_consume"->{
                val h=JSONObject(issued.getValue("work").toString()).put("seq",1L).put("requestId","r2:${owner.rootId}:s:1").put("digest","0".repeat(64)).put("lane","settle")
                rpc("consumeRequest",obj("handle" to h,"consumption" to "observed"))
            }
            else->throw ControlError("Unsupported")
        }
    }catch(e:ControlError) {project(obj("error" to e.code,"accepted" to if(e.code in setOf("Fault","UnknownDisposition"))null else false))}
    fun snapshot()=project(JSONObject())
    override fun close(){db.close();file?.delete();normalDb?.close();normalFile?.delete()}
}
