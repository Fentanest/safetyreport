package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID

internal class ControlError(val code: String) : RuntimeException(code)
internal fun invalid(): Nothing = throw ControlError("Invalid")
internal fun obj(vararg pairs: Pair<String, Any?>): JSONObject = JSONObject().apply {
    pairs.forEach { (k,v) -> put(k, v ?: JSONObject.NULL) }
}
internal fun JSONObject.text(k: String): String = (opt(k) as? String)?.takeIf { it.isNotEmpty() && it.length <= 256 } ?: invalid()
internal fun JSONObject.number(k: String): Long {
    val v=opt(k); if(v !is Int && v !is Long) invalid(); return (v as Number).toLong()
}
internal fun JSONObject.flag(k: String): Boolean = opt(k) as? Boolean ?: invalid()
internal fun uuid(): String = UUID.randomUUID().toString()
internal fun digest(s: String): String = MessageDigest.getInstance("SHA-256").digest(s.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
private fun canonicalString(s:String):String=buildString {
    append('"')
    for(c in s)when(c) {
        '"'->append("\\\"");'\\'->append("\\\\")
        '\b'->append("\\b");'\t'->append("\\t");'\n'->append("\\n");'\u000c'->append("\\f");'\r'->append("\\r")
        else->if(c.code<32)append("\\u%04x".format(c.code)) else append(c)
    }
    append('"')
}
internal fun canonical(v: Any?): String = when(v) {
    is JSONObject -> v.keys().asSequence().toList().sortedWith { a,b ->
        val ac=a.codePoints().toArray();val bc=b.codePoints().toArray()
        var cmp=0;var i=0
        while(cmp==0 && i<minOf(ac.size,bc.size)) {cmp=ac[i].compareTo(bc[i]);i++}
        if(cmp==0)ac.size.compareTo(bc.size) else cmp
    }.joinToString(",", "{", "}") { canonicalString(it)+":"+canonical(v.get(it)) }
    is JSONArray -> (0 until v.length()).joinToString(",","[","]") { canonical(v.get(it)) }
    null,JSONObject.NULL -> "null"
    is String -> canonicalString(v)
    is Boolean,is Int,is Long -> v.toString()
    else -> invalid()
}

/** Short control-only SQLite transactions. No community DB, engine or WM call here. */
internal class CampaignLedger(
    internal val db: SQLiteDatabase,
    val processEpoch: String,
    private val elapsed: () -> Long,
    private val wall: () -> Long,
    private val ownerValid: () -> Boolean = { true },
) {
    private var fault=false
    private val receiptPressure:Boolean get()=count("operation_receipt")>=20000
    private var executingV2=false
    private val deliveryEffects=mutableMapOf<String,Int>()
    private var maintenanceTicks=0
    private val cleanupMethods=setOf("end","revoke","actualTxnEnd","abandonWrite","closeProtected","releaseStop","releasePlanner","finishDriverWithoutPlan","dbResetComplete","bootstrapDbVerified","bootstrapActualEnd")
    private val actualEndsDuringFault=mutableSetOf<String>()
    companion object {
        val tables=listOf("request_stream","request_producer","request_head","pending_outcome","control","barrier","participant","permit","intent","delivery","operation_receipt","unit_retry","evaluation_event")
        val methods=setOf("status","processIncarnation","beginBootstrap","bootstrapDbVerified","bootstrapActualEnd","enterOrCoalesceDriver","reserveUnit","enterUnit","heartbeat","revoke","end","beginWrite","enterWrite","abandonWrite","actualTxnEnd","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","closeProtected","dbResetBegin","dbResetComplete","dbResetObserved","requestEvaluation","acquirePlanner","releasePlanner","publishPlan","finishDriverWithPlan","finishDriverWithoutPlan","repairPendingDeliveries","recordUnitOutcome","unitRetry")
        private val units=setOf("U-M2","U-N","U-R","U-C.recv","U-C.local","U-G")
    }
    init {
        db.execSQL("PRAGMA synchronous=FULL")
        tx {
            tables.forEach { db.execSQL("CREATE TABLE IF NOT EXISTS $it(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)") }
            var c=get("control","1")
            if(c==null) {
                c=obj("schemaVersion" to 1,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
                    "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,"resetState" to "Ready")
            }
            if(c.number("schemaVersion") !in 1L..2L) throw ControlError("Fault")
            c.put("previousSchema",c.number("schemaVersion")).put("schemaVersion",2)
            if(!c.has("evaluationScheduledThrough"))c.put("evaluationScheduledThrough",0L)
            c.put("processEpoch",processEpoch).put("health","Recovering").remove("bootstrap")
            c.remove("activeDriver"); c.remove("planner")
            // ProcessGone proves these obligations ended. Their terminal state
            // and collection are one atomic recovery, not per-row live rewrites.
            all("delivery").filter { it.text("state")=="Claimed" }.forEach { put("delivery",it.text("id"),it.put("state","Finished").put("finishReason","process_gone")) }
            c.put("lastRecovery",obj("participants" to count("participant"),"permits" to count("permit"),"barriers" to count("barrier")))
            // Only boot under the newly-held process-life lock reaches here.
            // Old identities are fenced by processEpoch before any row lookup.
            for(table in listOf("participant","permit","barrier","operation_receipt","evaluation_event","request_stream","request_producer","request_head")) db.delete(table,null,null)
            collectTerminalHistory(c)
            c.put("evaluationReqSeq",inc(c.number("evaluationReqSeq")))
            put("control","1",c)
        }
    }
    internal var v2AfterCommit:(()->Unit)?=null
    @Volatile internal var v2RecoveryRegistered=false
    internal val v2 by lazy {CampaignControlV2(this)}
    internal fun v2Read(table:String,id:String)=get(table,id)
    internal fun v2Write(table:String,id:String,value:JSONObject)=put(table,id,value)
    internal fun v2Delete(table:String,id:String) {db.delete(table,"id=?",arrayOf(id))}
    internal fun v2Count(table:String)=count(table)
    @Synchronized internal fun <T> v2Transaction(body:()->T):T {checkOwner();return tx {expire();body()}}
    /** Executed inside the same tx as result + lane watermark. No nested v1 receipt path. */
    internal fun v2Execute(method:String,payload:JSONObject,engine:String,handle:JSONObject):JSONObject {
        val c=control()
        if(method in setOf("enterOrCoalesceDriver","reserveUnit","enterUnit","beginWrite","enterWrite","beginProtected","enterProtected") && !v2RecoveryRegistered)throw ControlError("SchedulerUnavailable")
        val a=JSONObject(payload.toString()).put("requestId",handle.text("requestId"))
        val previousMode=executingV2;executingV2=true
        val r=try {when(method) {
            "requestEvaluation" -> {
                ready(c);bound(a,c);evaluation(c,handle.text("requestId"),record=false)
                result("Ready",false,"evaluationReqSeq" to c.number("evaluationReqSeq"),"evaluationDueMs" to c.opt("evaluationDueMs"))
            }
            "beginBootstrap","bootstrapActualEnd" -> execute(method,a,engine,c)
            "bootstrapDbVerified" -> {
                execute(method,a,engine,c)
                result("Ready",false,"boundDbUuid" to c.text("boundDbUuid"),"health" to c.text("health"))
            }
            "reserveUnit" -> {
                if(a.flag("outcomeRequired"))throw ControlError("InvalidTransition") // R2 proof contract integration pending
                execute(method,a,engine,c).also {r ->
                    if(r.text("code")=="Reserved") {
                        val p=get("participant",r.text("handle"))!!;p.put("outcomeRequired",false);put("participant",p.text("id"),p)
                    }
                }
            }
            "endUnitWithOutcome","recordUnitOutcome" -> throw ControlError("InvalidTransition") // R2 semantic protocol follows
            "repairPendingDeliveries" -> execute(method,a,engine,c).put("code","InProgress")
            else -> execute(method,a,engine,c).also {r ->
                if(method=="finishDriverWithPlan" && r.text("code")=="Published")r.put("ended",true)
            }
        }}finally {executingV2=previousMode}
        r.put("replayed",false)
        if(!controlV2Matches(controlV2Schemas.getJSONObject("result_$method"),r))throw ControlError("Fault")
        return r
    }
    @Synchronized internal fun retainDeliveryEffect(id:String) {deliveryEffects[id]=(deliveryEffects[id] ?: 0)+1}
    @Synchronized internal fun releaseDeliveryEffect(id:String) {val n=(deliveryEffects[id] ?: throw ControlError("Fault"))-1;if(n==0)deliveryEffects.remove(id)else deliveryEffects[id]=n}
    internal fun ensureEvaluationDelivery(a:CampaignAttachment):JSONObject=v2Transaction {
        if(a !== v2.schedulerAttachment)throw ControlError("Foreign")
        v2.checkNativeAdmission(a)
        val c=control();ready(c)
        if(!v2RecoveryRegistered)throw ControlError("SchedulerUnavailable")
        if(stopped() || c.has("activeDriver") || c.number("evaluationReqSeq")<=c.number("evaluationDoneSeq") || !c.has("evaluationDueMs"))return@v2Transaction obj("blocked" to true)
        if(all("pending_outcome").any {it.optString("state")=="unreported"})return@v2Transaction obj("blocked" to true)
        v2Collect()
        val previous=executingV2;executingV2=true
        val value=try {plan(c,"At",c.number("evaluationDueMs"),wall(),obj("batteryNotLow" to false),c.text("boundDbUuid"))}finally {executingV2=previous}
        value.put("demandSeq",c.number("evaluationReqSeq"))
    }
    internal fun evaluationScheduled(ticket:JSONObject,demand:Long)=v2Transaction {
        val d=get("delivery",ticket.number("seq").toString()) ?: throw ControlError("Foreign")
        if(d.text("requestUuid")!=ticket.text("requestUuid") || d.text("state") !in setOf("Applied","Claimed","Finished"))throw ControlError("InvalidTransition")
        val c=control();c.put("evaluationScheduledThrough",maxOf(c.optLong("evaluationScheduledThrough"),minOf(demand,c.number("evaluationReqSeq"))));save(c)
    }
    internal fun v2UnitRetry(a:JSONObject):JSONObject {
        val c=control();ready(c);bound(a,c)
        val row=get("unit_retry",digest(a.text("dbUuid")+"|"+a.text("unit")+"|"+a.text("workIdentity")))
        val pending=all("pending_outcome").any {it.optString("state")=="unreported" && it.optString("dbUuid")==a.text("dbUuid") && it.optString("workIdentity")==a.text("workIdentity")}
        return obj("code" to "Ready","grant" to false,"noProgressCount" to (row?.optLong("noProgressCount") ?: 0L),"retryAtMs" to row?.opt("retryAtMs"),"outcomePending" to pending)
    }
    internal fun v2Collect() {
        if(listOf("participant","permit","barrier","intent","delivery","unit_retry").all {count(it)==0L})return
        val refs=mutableSetOf<String>()
        fun collect(value:Any?) {
            when(value) {
                is JSONObject -> value.keys().forEach {collect(value.opt(it))}
                is JSONArray -> (0 until value.length()).forEach {collect(value.opt(it))}
                is String -> refs.add(value)
            }
        }
        all("request_head").forEach {collect(it.opt("command"))}
        all("operation_receipt").forEach {collect(it.opt("refs"));collect(it.opt("result"))}
        all("pending_outcome").forEach {collect(it)}
        val c=control();listOf("activeDriver","planner").forEach {c.optString(it).takeIf(String::isNotEmpty)?.let(refs::add)}
        val permits=all("permit")
        permits.filter {it.text("state")=="Closed" && it.text("id") !in refs}.forEach {v2Delete("permit",it.text("id"))}
        val remainingPermits=all("permit")
        all("barrier").filter {b -> b.text("state")=="Released" && b.text("id") !in refs && remainingPermits.none {it.optString("barrierId")==b.text("id")}}.forEach {v2Delete("barrier",it.text("id"))}
        val participants=all("participant").associateBy {it.text("id")}.toMutableMap()
        var changed=true
        while(changed) {
            changed=false
            val terminal=participants.values.filter {p ->
                p.text("state")=="Ended" && p.text("id") !in refs &&
                    (!p.optBoolean("outcomeRequired") || p.optString("semanticState") in setOf("applied","explicitly_obsolete","not_run")) &&
                    participants.values.none {it.optString("parentHandle")==p.text("id")} &&
                    remainingPermits.none {it.optString("holderHandle")==p.text("id")}
            }
            terminal.forEach {p ->v2Delete("participant",p.text("id"));participants.remove(p.text("id"));changed=true}
        }
        collectTerminalHistory()
    }
    private fun inc(v:Long):Long { if(v==Long.MAX_VALUE) throw ControlError("Fault"); return v+1 }
    private fun stored(table:String,raw:String):JSONObject {
        try {
            val r=JSONObject(raw)
            val states=when(table) {
                "participant"->setOf("Reserved","Running","Revoking","Fenced","Ended")
                "permit"->setOf("Granted","InUse","Closed")
                "barrier"->setOf("Held","Stale","Released")
                "intent"->setOf("Current","Consumed","Obsolete")
                "delivery"->setOf("Pending","Applying","Applied","Claimed","Finished","Retired")
                else->null
            }
            if(states!=null && r.text("state") !in states)throw ControlError("Fault")
            if(table=="unit_retry") {
                val n=r.number("noProgressCount")
                if(n !in 0..6 || (n>0 && r.isNull("retryAtMs")) ||
                    (!r.isNull("retryAtMs") && r.number("retryAtMs")<0))throw ControlError("Fault")
            }
            if(table=="participant")r.flag("covered")
            if(table=="permit" && r.text("kind") !in setOf("business_write","community_prepare","personal_destructive","db_reset"))throw ControlError("Fault")
            if(table=="intent") {
                if(r.text("semantic") !in setOf("Ready","At","None"))throw ControlError("Fault")
                if(r.text("semantic")!="None" && r.number("absDueMs")<0)throw ControlError("Fault")
            }
            return r
        }catch(e:Exception){fault=true;throw ControlError("Fault")}
    }
    private fun get(table:String,id:String):JSONObject? = db.rawQuery("SELECT body FROM $table WHERE id=?",arrayOf(id)).use { if(it.moveToFirst()) stored(table,it.getString(0)) else null }
    private fun all(table:String):List<JSONObject> = db.rawQuery("SELECT body FROM $table",null).use { c -> buildList { while(c.moveToNext()) add(stored(table,c.getString(0))) } }
    private fun count(table:String):Long=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
    private fun collectTerminalHistory(c:JSONObject=control()) {
        val current=c.optString("currentIntent")
        for(d in all("delivery")) {
            val pinned=deliveryEffects.containsKey(d.text("id")) || all("operation_receipt").any {receipt ->
                receipt.optBoolean("pinned") && receipt.optJSONObject("result")?.optJSONArray("tickets")?.let {tickets -> (0 until tickets.length()).any {tickets.getString(it)==d.text("id")}}==true
            }
            if(!pinned && d.text("state") in setOf("Finished","Retired") && d.number("seq")<c.number("nextSeq")) {
                db.delete("delivery","id=?",arrayOf(d.text("id")))
            }
        }
        val live=all("delivery").map {it.text("intentId")}.toSet()
        for(i in all("intent"))if(i.text("id")!=current && i.text("state")=="Obsolete" && i.text("id") !in live) {
            db.delete("intent","id=?",arrayOf(i.text("id")))
        }
        for(r in all("unit_retry")) {
            if(r.optLong("noProgressCount")==0L && r.isNull("retryAtMs"))db.delete("unit_retry","id=?",arrayOf(r.text("id")))
        }
    }
    private fun put(table:String,id:String,v:JSONObject) {
        if(v.toString().toByteArray().size>16384) throw ControlError("CapacityWait")
        if(get(table,id)==null && count(table)>=20000) {
            if(table in setOf("delivery","intent","unit_retry"))collectTerminalHistory()
            if(count(table)>=20000)throw ControlError("CapacityWait")
        }
        val cv=android.content.ContentValues().apply { put("id",id);put("body",v.toString()) }
        db.insertWithOnConflict(table,null,cv,SQLiteDatabase.CONFLICT_REPLACE).also { if(it<0) throw ControlError("Fault") }
    }
    private fun control()=get("control","1") ?: throw ControlError("Fault")
    private fun save(c:JSONObject)=put("control","1",c)
    private fun <T> tx(body:()->T):T {
        db.beginTransaction()
        try { val r=body();db.setTransactionSuccessful();return r }
        catch(e:ControlError) {if(e.code=="Fault")fault=true;throw e}
        catch(e:Exception) {fault=true;throw ControlError("Fault")}
        finally { try {db.endTransaction()}catch(e:Exception){fault=true;throw ControlError("Fault")} }
    }
    private fun checkOwner() { if(!ownerValid()) { fault=true;throw ControlError("Fault") }; if(fault) throw ControlError("Fault") }
    @Synchronized fun observe(engine:String):JSONObject {
        checkOwner()
        return try { tx { expire(); snapshot(engine) } } catch(e:android.database.SQLException) { fault=true;throw ControlError("Fault") }
    }
    private fun snapshot(engine:String):JSONObject {
        val c=control()
        return obj("code" to c.text("health"),"grant" to false,"health" to c.text("health"),"ledgerEpoch" to c.text("ledgerEpoch"),
            "processEpoch" to processEpoch,"processIncarnation" to processEpoch,"engineId" to engine,"boundDbUuid" to c.opt("boundDbUuid"),
            "resetState" to c.text("resetState"),"needsEvaluation" to (c.number("evaluationReqSeq")>c.number("evaluationDoneSeq")),
            "evaluationReqSeq" to c.number("evaluationReqSeq"),"evaluationDueMs" to c.opt("evaluationDueMs"),
            "capacityWait" to receiptPressure,
            "lastRecovery" to c.opt("lastRecovery"),
            "pendingEffects" to all("delivery").count { it.text("state") in setOf("Pending","Applying") },"barrier" to barrier())
    }
    private fun result(code:String,grant:Boolean=false,vararg fields:Pair<String,Any?>)=obj("code" to code,"grant" to grant,*fields)
    private fun ready(c:JSONObject, allowReset:Boolean=false) {
        if(c.text("health")!="Ready") throw ControlError("StorageWait")
        if(!allowReset && c.text("resetState")!="Ready") throw ControlError("StorageWait")
    }
    private fun identity(a:JSONObject,c:JSONObject) {
        if(a.text("ledgerEpoch")!=c.text("ledgerEpoch") || a.text("processEpoch")!=processEpoch) throw ControlError("Stale")
    }
    private fun bound(a:JSONObject,c:JSONObject) { if(a.text("dbUuid")!=c.optString("boundDbUuid")) throw ControlError("Stale") }
    private fun own(table:String,id:String,engine:String):JSONObject {
        val r=get(table,id) ?: throw ControlError("Foreign")
        if(r.optString("engineId")!=engine || r.optString("processEpoch")!=processEpoch) throw ControlError("Foreign")
        return r
    }
    private fun participant(a:JSONObject,engine:String)=own("participant",a.text("handle"),engine)
    private fun permit(a:JSONObject,engine:String)=own("permit",a.text("permitId"),engine)
    private fun barrier():JSONObject? {
        val live=all("barrier").filter {it.text("state")!="Released"}
        if(live.size>1)throw ControlError("Fault")
        return live.firstOrNull()
    }
    private fun stopped()=barrier()!=null
    private fun openPermits(handle:String?=null, protection:Boolean?=null)=all("permit").filter {
        it.text("state")!="Closed" && (handle==null || it.optString("holderHandle")==handle) &&
            (protection==null || (it.text("kind")!="business_write")==protection)
    }
    private fun children(handle:String)=all("participant").filter { it.optString("parentHandle")==handle && it.text("state")!="Ended" }
    private fun expire() {
        val b=barrier() ?: return
        if(b.text("state")=="Held" && elapsed()>=b.number("deadlineElapsedMs")) {
            put("barrier",b.text("id"),b.put("state","Stale"))
            all("permit").filter { it.optString("barrierId")==b.text("id") && it.text("state")=="Granted" }.forEach { put("permit",it.text("id"),it.put("state","Closed")) }
        }
    }
    private fun barrierOwned(a:JSONObject,engine:String,held:Boolean=true):JSONObject {
        val b=own("barrier",a.text("barrierId"),engine)
        if(b.text("ownerId")!=a.text("ownerId") || b.number("generation")!=a.number("generation")) throw ControlError("Foreign")
        if(held && b.text("state")!="Held") throw ControlError("InvalidTransition")
        return b
    }
    private fun clearSlots(id:String) {
        val c=control(); if(c.optString("activeDriver")==id)c.remove("activeDriver");if(c.optString("planner")==id)c.remove("planner");save(c)
    }
    private fun revokeRow(p:JSONObject) {
        if(p.text("state")=="Ended")return
        val id=p.text("id")
        p.put("revokeRequested",true)
        openPermits(id).filter { it.text("state")=="Granted" }.forEach { put("permit",it.text("id"),it.put("state","Closed")) }
        when(p.text("state")) {
            "Reserved" -> p.put("state","Ended").put("endReason","never_entered")
            "Running" -> if(p.flag("covered")) p.put("state",if(openPermits(id).isEmpty())"Fenced" else "Revoking")
        }
        put("participant",id,p)
        if(p.text("state") in setOf("Ended","Fenced")) clearSlots(id)
        if(p.text("unit")=="driver" && p.text("state")!="Running") {
            val c=control()
            if(!p.optBoolean("evaluationRequested")) {
                p.put("evaluationRequested",true);put("participant",id,p)
                evaluation(c,"revoke:$id",record=false)
            }
            scheduleEvaluation(c)
        }
        children(id).forEach { revokeRow(it) }
    }
    private fun fenceAfterClose(id:String) {
        val p=get("participant",id) ?: return
        if(p.text("state")=="Revoking" && openPermits(id).isEmpty()) { put("participant",id,p.put("state","Fenced"));clearSlots(id)
            if(p.text("unit")=="driver") {
                val c=control()
                if(!p.optBoolean("evaluationRequested")) {p.put("evaluationRequested",true);put("participant",id,p);evaluation(c,"revoke:$id",record=false)}
                scheduleEvaluation(c)
            } }
    }
    private fun drained():String {
        if(openPermits(protection=false).isNotEmpty()) return "Timeout"
        val ps=all("participant").filter { it.text("state")!="Ended" }
        return if(ps.isEmpty()) "Drained" else if(ps.all {it.text("state")=="Fenced"}) "DrainedFenced" else "Timeout"
    }
    private fun reserve(engine:String,dbUuid:String,unit:String,parent:String?,covered:Boolean):JSONObject {
        val id=uuid();val p=obj("id" to id,"engineId" to engine,"processEpoch" to processEpoch,"dbUuid" to dbUuid,
            "unit" to unit,"parentHandle" to parent,"covered" to covered,"state" to "Reserved")
        put("participant",id,p);return p
    }
    private fun closePermit(p:JSONObject) { put("permit",p.text("id"),p.put("state","Closed"));p.optString("holderHandle").takeIf {it.isNotEmpty()}?.let {fenceAfterClose(it)} }
    private fun canEnd(p:JSONObject)=openPermits(p.text("id")).isEmpty() && children(p.text("id")).isEmpty()
    private fun endRow(p:JSONObject,reason:String) {
        put("participant",p.text("id"),p.put("state","Ended").put("endReason",reason));clearSlots(p.text("id"))
        all("delivery").filter {it.optString("driverHandle")==p.text("id") && it.text("state")=="Claimed"}.forEach {put("delivery",it.text("id"),it.put("state","Finished").put("finishReason",reason))}
    }
    private fun retire(c:JSONObject) {
        val id=c.optString("currentIntent");val old=get("intent",id) ?: return
        put("intent",id,old.put("state","Obsolete"))
        all("delivery").filter {it.text("intentId")==id && it.text("state") in setOf("Pending","Applying","Applied")}.forEach {put("delivery",it.text("id"),it.put("state","Retired"))}
    }
    private fun delivery(c:JSONObject,i:JSONObject):JSONObject {
        val n=c.number("nextSeq");if(n<=0 || n==Long.MAX_VALUE) throw ControlError("Fault")
        val epoch=c.text("ledgerEpoch");val d=obj("id" to n.toString(),"ledgerEpoch" to epoch,"seq" to n,"intentId" to i.text("id"),
            "requestUuid" to uuid(),"uniqueName" to "ccw:${epoch.replace("-","")}:${n.toString(16)}","state" to "Pending")
        c.put("nextSeq",n+1);save(c);put("delivery",n.toString(),d);return d
    }
    private fun ticket(d:JSONObject,i:JSONObject)=obj("ledgerEpoch" to d.text("ledgerEpoch"),"seq" to d.number("seq"),"intentId" to d.text("intentId"),
        "requestUuid" to d.text("requestUuid"),"uniqueName" to d.text("uniqueName"),"absDueMs" to i.opt("absDueMs"),"constraints" to i.getJSONObject("constraints"))
    private fun plan(c:JSONObject,semantic:String,due:Long?,sample:Long,cons:JSONObject,dbUuid:String):JSONObject {
        val old=get("intent",c.optString("currentIntent"))
        if(old?.optString("state")=="Consumed" && c.has("activeDriver")) {
            evaluation(c,"consumed:${old.text("id")}:${c.text("activeDriver")}")
            return result("Coalesced")
        }
        val same=old?.optString("state")=="Current" && old.text("dbUuid")==dbUuid && canonical(old.getJSONObject("constraints"))==canonical(cons) &&
            ((semantic=="None" && old.text("semantic")=="None") || (semantic=="Ready" && old.text("semantic")!="None" && old.number("absDueMs")<=sample) ||
                (semantic=="At" && old.text("semantic")=="At" && old.number("absDueMs")==due))
        val i=if(same) old else {
            retire(c)
            obj("id" to uuid(),"dbUuid" to dbUuid,"semantic" to semantic,"absDueMs" to (if(semantic=="Ready") sample else due),
                "constraints" to cons,"state" to "Current").also {
                it.put("canonicalPayloadDigest",digest(canonical(obj("db_uuid" to dbUuid,"semantic" to semantic,"abs_due_ms" to it.opt("absDueMs"),"task" to "community-campaign-wake","constraints" to cons,"protocol_version" to 1))))
                put("intent",it.text("id"),it);c.put("currentIntent",it.text("id"));save(c)
            }
        }
        if(semantic=="None") return result("Published",false,"intentId" to i.text("id"))
        val d=if(same) all("delivery").lastOrNull {it.text("intentId")==i.text("id") && it.text("state") !in setOf("Retired","Finished")} else null
        val chosen=d ?: delivery(c,i)
        return result("Published",false,"intentId" to i.text("id"),"ticket" to ticket(chosen,i))
    }
    private fun evaluation(c:JSONObject,event:String,delay:Long=30000, record:Boolean=true) {
        if(record && !executingV2 && get("evaluation_event",event)!=null)return
        if(record && !executingV2)put("evaluation_event",event,obj("id" to event))
        if(executingV2 && event.startsWith("consumed:")) {
            val driver=get("participant",c.optString("activeDriver")) ?: throw ControlError("InvalidTransition")
            if(driver.optString("consumedEvaluation")==event)return
            put("participant",driver.text("id"),driver.put("consumedEvaluation",event))
        }
        c.put("evaluationReqSeq",inc(c.number("evaluationReqSeq")))
        val due=wall()+delay;c.put("evaluationDueMs",if(c.has("evaluationDueMs")) minOf(c.number("evaluationDueMs"),due) else due);save(c)
    }
    private fun scheduleEvaluation(c:JSONObject) {
        if(executingV2)return // settle records demand only; the fixed native scheduler allocates later
        if(receiptPressure || c.text("health")!="Ready" || c.text("resetState")!="Ready" || stopped() || c.has("activeDriver") || !c.has("evaluationDueMs"))return
        val old=get("intent",c.optString("currentIntent"));val due=c.number("evaluationDueMs")
        if(old?.optString("state")=="Current" && old.text("semantic")!="None" && old.number("absDueMs")<=due)return
        plan(c,"At",due,wall(),obj("batteryNotLow" to false),c.text("boundDbUuid"))
    }
    @Synchronized fun call(method:String,a:JSONObject,engine:String):JSONObject {
        validateControlInput(method,a)
        if(method in setOf("status","processIncarnation")) return observe(engine)
        if(fault && method in setOf("actualTxnEnd","closeProtected","end")) actualEndsDuringFault.add(a.toString())
        checkOwner()
        try { return tx {
            expire();val c=control()
            if(method!="beginBootstrap")identity(a,c)
            if(method=="unitRetry") {
                ready(c);bound(a,c)
                return@tx (get("unit_retry",digest(a.text("dbUuid")+"|"+a.text("unit")+"|"+a.text("workIdentity"))) ?: obj("noProgressCount" to 0L)).put("code","Ready").put("grant",false)
            }
            val req=a.text("requestId"); UUID.fromString(req)
            val hash=digest(method+"|"+engine+"|"+canonical(a))
            val receipt=get("operation_receipt",req)
            if(receipt!=null) {
                if(receipt.text("digest")!=hash) invalid()
                return@tx JSONObject(receipt.getJSONObject("result").toString()).put("grant",false).put("replayed",true)
            }
            val full=receiptPressure || count("operation_receipt")>=20000
            if(full) {
                // pressure is derived from the current table, never latched
                if(method=="enterUnit") {
                    val p=participant(a,engine)
                    if(p.text("state")=="Reserved")revokeRow(p)
                    return@tx result("Stopped",false,"capacityWait" to true)
                }
                if(method in setOf("enterWrite","enterProtected")) {
                    val p=permit(a,engine)
                    if((p.text("kind")=="business_write")!=(method=="enterWrite"))invalid()
                    if(p.text("state")=="Granted")closePermit(p)
                    return@tx result(if(p.text("state")=="InUse")"AlreadyEntered" else "Closed",false,"capacityWait" to true)
                }
                if(method=="finishDriverWithPlan") {
                    val ended=execute("finishDriverWithoutPlan",JSONObject(a.toString()).put("outcome","yield"),engine,c)
                    return@tx if(ended.text("code")=="Ended")result("ScheduleWait",false,"ended" to true,"capacityWait" to true) else ended
                }
                if(method !in cleanupMethods)throw ControlError("CapacityWait")
                return@tx execute(method,a,engine,c).put("capacityWait",true)
            }
            val r=execute(method,a,engine,c)
            put("operation_receipt",req,obj("id" to req,"digest" to hash,"result" to r,"processEpoch" to processEpoch,"engineId" to engine))
            if(++maintenanceTicks%32==0)collectTerminalHistory()
            r
        } } catch(e:android.database.SQLException) { fault=true;throw ControlError("Fault") }
          catch(e:ControlError) {if(e.code=="Fault")fault=true;throw e}
          catch(e:IllegalArgumentException) {throw ControlError("Invalid")}
    }
    private fun execute(m:String,a:JSONObject,e:String,c:JSONObject):JSONObject {
        if(m=="beginBootstrap") {
            if(c.text("health")!="Recovering") throw ControlError("InvalidTransition")
            if(c.has("bootstrap")) return result("Busy")
            val b=obj("id" to uuid(),"engineId" to e);c.put("bootstrap",b);save(c)
            return result("Granted",true,"capability" to b.text("id"))
        }
        if(m=="bootstrapActualEnd") {
            // Foreground bootstrap owner ended ITS OWN bootstrap I/O without a verified DB. The request carries the
            // original capability (and the original epochs, checked by identity() before execute). Reply "Ended"
            // means: after this reply that capability no longer exists. Only the owning engine's CURRENT matching
            // capability is removed (Recovering only); a different/foreign/absent capability changes nothing and
            // still confirms ours is gone (only one capability exists at a time). Nothing is bound or created, a
            // Ready ledger is untouched. Idempotent, so a re-sent request (receipt replay or capacity path) is safe.
            val capability=a.text("capability");UUID.fromString(capability)
            val b=c.optJSONObject("bootstrap")
            if(c.text("health")=="Recovering" && b!=null && b.optString("engineId")==e && b.text("id")==capability) {c.remove("bootstrap");save(c)}
            return result("Ended")
        }
        if(m=="bootstrapDbVerified") {
            if(c.text("health")!="Recovering") {
                val previous=c.optJSONObject("bootstrapVerified")
                if(c.text("health")=="Ready" && previous?.optString("engineId")==e &&
                    previous.optString("requestId")==a.text("requestId") && previous.optString("capability")==a.text("capability") &&
                    previous.optString("dbUuid")==a.text("dbUuid"))return snapshot(e).put("replayed",true)
                throw ControlError("InvalidTransition")
            }
            val b=c.optJSONObject("bootstrap") ?: throw ControlError("Foreign")
            if(b.text("engineId")!=e || b.text("id")!=a.text("capability"))throw ControlError("Foreign")
            val dbUuid=a.text("dbUuid");UUID.fromString(dbUuid)
            if(c.text("resetState")!="Ready" && c.has("resetTargetUuid") && c.text("resetTargetUuid")!=dbUuid)throw ControlError("StorageWait")
            c.put("bootstrapVerified",obj("engineId" to e,"requestId" to a.text("requestId"),"capability" to a.text("capability"),"dbUuid" to dbUuid))
            c.put("boundDbUuid",dbUuid).put("resetState","Ready").put("health","Ready");c.remove("bootstrap");c.remove("resetTargetUuid");save(c)
            return snapshot(e)
        }
        ready(c, m in setOf("end","heartbeat","revoke","actualTxnEnd","abandonWrite","closeProtected","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","dbResetBegin","dbResetComplete","dbResetObserved","finishDriverWithoutPlan"))
        return when(m) {
            "enterOrCoalesceDriver" -> {
                bound(a,c);if(stopped())return result("Stopped")
                if(c.has("activeDriver")) {evaluation(c,a.text("requestId"));return result("Coalesced")}
                val p=reserve(e,a.text("dbUuid"),"driver",null,true);c.put("activeDriver",p.text("id"));save(c)
                result("Reserved",false,"handle" to p.text("id"))
            }
            "reserveUnit" -> {
                bound(a,c);if(stopped())return result("Stopped")
                val parent=own("participant",a.text("parentHandle"),e)
                if(parent.text("unit")!="driver" || parent.text("state")!="Running" || parent.text("dbUuid")!=a.text("dbUuid"))throw ControlError("InvalidTransition")
                val unit=a.text("unit");if(unit !in units)invalid()
                val p=reserve(e,a.text("dbUuid"),unit,parent.text("id"),a.flag("covered"));result("Reserved",false,"handle" to p.text("id"))
            }
            "enterUnit" -> {
                val p=participant(a,e)
                if(p.text("state")!="Reserved")return result(if(p.text("state")=="Running")"AlreadyEntered" else p.text("state"))
                if(stopped() || c.optString("boundDbUuid")!=p.text("dbUuid")) {revokeRow(p);return result("Stopped")}
                put("participant",p.text("id"),p.put("state","Running"));result("Running",true,"handle" to p.text("id"))
            }
            "heartbeat" -> {
                val p=participant(a,e)
                val cancel=p.optBoolean("revokeRequested") || p.text("state") in setOf("Revoking","Fenced")
                result(if(cancel && p.text("state")=="Running")"Revoking" else p.text("state"),false,"cancelRequested" to cancel)
            }
            "revoke" -> {val p=participant(a,e);revokeRow(p);result(get("participant",p.text("id"))!!.text("state"))}
            "end" -> {val p=participant(a,e);if(p.text("state")=="Ended")result("Ended") else if(!canEnd(p)) result("Busy") else {endRow(p,if(p.text("state")=="Reserved")"never_entered" else "actual_end");result("Ended")}}
            "beginWrite" -> {
                val p=participant(a,e);bound(a,c)
                if(stopped() || p.text("state")!="Running" || !p.flag("covered") || p.text("dbUuid")!=a.text("dbUuid"))return result("Stopped")
                val id=uuid();put("permit",id,obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"holderHandle" to p.text("id"),"dbUuid" to p.text("dbUuid"),"kind" to "business_write","state" to "Granted"));result("Granted",false,"permitId" to id)
            }
            "enterWrite","enterProtected" -> {
                val p=permit(a,e);val business=p.text("kind")=="business_write"
                if(business!=(m=="enterWrite"))invalid()
                if(p.text("state")!="Granted")return result(if(p.text("state")=="InUse")"AlreadyEntered" else "Closed")
                val ok=if(business) !stopped() && c.text("resetState")=="Ready" && get("participant",p.text("holderHandle"))?.optString("state")=="Running" && p.text("dbUuid")==c.text("boundDbUuid") else {
                    val b=get("barrier",p.text("barrierId"));b?.optString("state")=="Held" && b.optString("engineId")==e && b.number("generation")==p.number("generation") && p.text("dbUuid")==c.text("boundDbUuid")
                }
                if(!ok) {closePermit(p);result("Closed")} else {put("permit",p.text("id"),p.put("state","InUse"));result("InUse",true)}
            }
            "actualTxnEnd","closeProtected","abandonWrite" -> {
                val p=permit(a,e);val state=p.text("state")
                if((p.text("kind")=="business_write")!=(m!="closeProtected"))invalid()
                if(state=="Closed")result("Closed") else if((m=="abandonWrite" && state!="Granted") || (m!="abandonWrite" && state!="InUse"))throw ControlError("InvalidTransition")
                else {closePermit(p);result("Closed")}
            }
            "acquireStop" -> {
                val owner=a.text("ownerId");val ttl=a.number("ttlMs");if(ttl !in 1000..300000)invalid()
                val old=barrier()
                if(old!=null && (old.text("state")=="Held" || openPermits(protection=true).isNotEmpty())) {
                    if(old.text("state")=="Held" && old.text("ownerId")==owner && old.text("engineId")==e)return result("Held",false,"barrierId" to old.text("id"),"generation" to old.number("generation"),"deadlineElapsedMs" to old.number("deadlineElapsedMs"))
                    return result("Busy")
                }
                old?.let {put("barrier",it.text("id"),it.put("state","Released"))}
                val id=uuid();val gen=inc(c.number("barrierGeneration"));c.put("barrierGeneration",gen);save(c)
                val b=obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"ownerId" to owner,"generation" to gen,"state" to "Held","deadlineElapsedMs" to elapsed()+ttl)
                put("barrier",id,b);all("participant").forEach {revokeRow(it)}
                result("Held",false,"barrierId" to id,"generation" to gen,"deadlineElapsedMs" to b.number("deadlineElapsedMs"))
            }
            "renewStop" -> {
                val b=barrierOwned(a,e,false);val ttl=a.number("ttlMs");if(ttl !in 1000..300000)invalid()
                if(b.text("state")!="Held")result("Lost") else {put("barrier",b.text("id"),b.put("deadlineElapsedMs",elapsed()+ttl));result("Held",false,"deadlineElapsedMs" to b.number("deadlineElapsedMs"))}
            }
            "releaseStop" -> {
                val b=barrierOwned(a,e,false)
                if(b.text("state")=="Released")return result("Released")
                if(openPermits(protection=true).any {it.optString("barrierId")==b.text("id")}) result("Busy") else {
                    put("barrier",b.text("id"),b.put("state","Released"));evaluation(c,a.text("requestId"),record=false);scheduleEvaluation(c);result("Released")
                }
            }
            "drain" -> {val b=barrierOwned(a,e,false);result(if(b.text("state")=="Held")drained() else "NotHeld")}
            "beginProtected" -> {
                val b=barrierOwned(a,e);bound(a,c);val kind=a.text("kind")
                if(kind !in setOf("community_prepare","personal_destructive","db_reset"))invalid()
                if(c.text("resetState")!="Ready" && kind!="db_reset")throw ControlError("StorageWait")
                if(openPermits(protection=true).isNotEmpty())return result("Busy")
                val d=drained();if(d!="Drained" && !(kind=="community_prepare" && d=="DrainedFenced"))return result("Busy")
                val id=uuid();put("permit",id,obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"dbUuid" to a.text("dbUuid"),"barrierId" to b.text("id"),"generation" to b.number("generation"),"kind" to kind,"state" to "Granted"));result("Granted",false,"permitId" to id)
            }
            "dbResetBegin","dbResetComplete" -> {
                val p=permit(a,e);if(p.text("state")!="InUse" || p.text("kind")!="db_reset")throw ControlError("InvalidTransition")
                val id=a.text("newDbUuid");UUID.fromString(id)
                if(m=="dbResetBegin" && !p.has("resetTargetUuid") && id==c.text("boundDbUuid"))invalid()
                if(p.has("resetTargetUuid") && p.text("resetTargetUuid")!=id)throw ControlError("InvalidTransition")
                if(p.optBoolean("resetComplete"))return result("Ready")
                if(m=="dbResetBegin") {
                    if(p.has("resetTargetUuid"))return result("InProgress")
                    p.put("resetTargetUuid",id);put("permit",p.text("id"),p)
                    retire(c);c.put("resetState","InProgress").put("resetTargetUuid",id);save(c);result("InProgress")
                } else {
                    if(c.optString("resetTargetUuid")!=id || p.optString("resetTargetUuid")!=id)throw ControlError("Stale")
                    c.put("boundDbUuid",id).put("resetState","Ready");c.remove("resetTargetUuid");evaluation(c,a.text("requestId"),record=false);save(c)
                    put("permit",p.text("id"),p.put("resetComplete",true));result("Ready")
                }
            }
            "dbResetObserved" -> {
                val p=participant(a,e)
                if(p.text("state") in setOf("Ended","Fenced","Revoking"))return result(p.text("state"))
                if(p.text("state")=="Reserved") {revokeRow(p);return result("Ended")}
                if(p.text("dbUuid")!=c.text("boundDbUuid"))throw ControlError("Stale")
                if(!a.isNull("observedDbUuid") && a.text("observedDbUuid")==c.text("boundDbUuid"))return result(p.text("state"))
                retire(c);c.put("resetState","InProgress");save(c)
                if(!stopped()) {
                    val id=uuid();val gen=inc(c.number("barrierGeneration"));c.put("barrierGeneration",gen);save(c)
                    put("barrier",id,obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"ownerId" to "db_reset_observed","generation" to gen,"state" to "Held","deadlineElapsedMs" to elapsed()+30000))
                }
                all("participant").forEach {revokeRow(it)};evaluation(control(),a.text("requestId"),record=false);result("Stopped")
            }
            "requestEvaluation" -> {bound(a,c);evaluation(c,a.text("eventId"));scheduleEvaluation(c);result("Ready",false,"evaluationReqSeq" to c.number("evaluationReqSeq"),"evaluationDueMs" to c.opt("evaluationDueMs"))}
            "acquirePlanner" -> {
                val p=participant(a,e);if(stopped() || p.text("state")!="Running" || p.text("unit")!="driver" || c.optString("activeDriver")!=p.text("id"))return result("Stopped")
                if(c.has("planner") && c.text("planner")!=p.text("id"))return result("Busy")
                c.put("planner",p.text("id"));save(c);result("Granted",false,"plannerHandle" to p.text("id"),"sampleRevision" to c.number("evaluationReqSeq"))
            }
            "releasePlanner" -> {val p=participant(a,e);if(c.optString("planner")==p.text("id")){c.remove("planner");save(c)};result("Released")}
            "publishPlan","finishDriverWithPlan" -> {
                val p=participant(a,e);bound(a,c)
                if(stopped() || p.text("state")!="Running" || c.optString("planner")!=p.text("id") || c.optString("activeDriver")!=p.text("id"))throw ControlError("InvalidTransition")
                val semantic=a.text("semantic");if(semantic !in setOf("Ready","At","None"))invalid()
                val sample=a.number("sampleNowMs");if(sample<0)invalid()
                val due=if(semantic=="At")a.number("absDueMs").also {if(it<0)invalid()} else null
                val cons=a.getJSONObject("constraints");cons.flag("batteryNotLow");if(cons.length()!=1)invalid()
                if(m=="finishDriverWithPlan") {
                    if(!a.flag("resourcesEnded") || !canEnd(p))return result("Busy")
                    if(a.number("sampleRevision")!=c.number("evaluationReqSeq"))return result("RetryPlan")
                    endRow(p,"planned");c.remove("activeDriver");c.remove("planner");c.put("evaluationDoneSeq",c.number("evaluationReqSeq")).put("controlRetryCount",0);c.remove("evaluationDueMs");save(c)
                }
                plan(c,semantic,due,sample,cons,a.text("dbUuid"))
            }
            "finishDriverWithoutPlan" -> {
                val p=participant(a,e);if(p.text("unit")!="driver")invalid()
                val outcome=a.text("outcome");if(outcome !in setOf("stopped","failed","yield"))invalid()
                if(p.text("state")=="Ended")return result("Ended")
                if(!a.flag("resourcesEnded") || !canEnd(p))return result("Busy")
                endRow(p,if(p.text("state")=="Reserved")"never_entered" else outcome)
                // Late terminal callbacks cannot release or publish over a newer driver.
                if(c.optString("activeDriver")==p.text("id")) {
                    c.remove("activeDriver");if(c.optString("planner")==p.text("id"))c.remove("planner")
                    val k=if(outcome=="failed")minOf(c.number("controlRetryCount")+1,6) else c.number("controlRetryCount")
                    c.put("controlRetryCount",k);evaluation(c,a.text("requestId"),if(outcome=="failed")minOf(30000L shl (k.toInt()-1).coerceAtLeast(0),900000L) else 30000,record=false);scheduleEvaluation(c)
                };result("Ended")
            }
            "recordUnitOutcome" -> {
                // Post-withUnit control path: an ended child's result is recorded
                // by its still-running original parent. This never grants work.
                val p=participant(a,e)
                if(p.text("unit") !in units || p.text("state")!="Ended" || p.optString("endReason")!="actual_end")throw ControlError("InvalidTransition")
                if(p.text("dbUuid")!=c.text("boundDbUuid"))throw ControlError("Stale")
                val parent=own("participant",p.text("parentHandle"),e)
                if(parent.text("unit")!="driver" || parent.text("state")!="Running" || parent.text("dbUuid")!=p.text("dbUuid") || c.optString("activeDriver")!=parent.text("id") || stopped())throw ControlError("InvalidTransition")
                val key=digest(p.text("dbUuid")+"|"+p.text("unit")+"|"+a.text("workIdentity"));val oid=a.text("outcomeId")
                val old=get("unit_retry",key)
                val kind=a.text("outcome");if(kind !in setOf("Progress","Yield","NoProgress","WaitExternal","Blocked"))invalid()
                val signature=digest(p.text("id")+"|"+key+"|"+kind+"|"+a.number("nowMs"))
                val prior=get("evaluation_event","outcome:$oid")
                if(prior!=null) {
                    if(prior.optString("digest")!=signature)invalid()
                    return JSONObject(prior.getJSONObject("result").toString()).put("code","Ready").put("grant",false)
                }
                val n=when(kind){"NoProgress"->minOf((old?.optLong("noProgressCount") ?: 0)+1,6);"Progress","Yield"->0;else->old?.optLong("noProgressCount") ?: 0}
                val oldAt=old?.opt("retryAtMs")?.takeIf {it!=JSONObject.NULL} as? Number
                val at=when(kind){"Yield"->a.number("nowMs")+30000;"NoProgress"->maxOf(oldAt?.toLong() ?: 0,a.number("nowMs")+minOf(30000L shl (n.toInt()-1),900000L));"Progress"->null;else->oldAt?.toLong()}
                if(at!=null && at<0)invalid()
                val row=obj("id" to key,"dbUuid" to p.text("dbUuid"),"noProgressCount" to n,"retryAtMs" to at)
                if(n==0L && at==null)db.delete("unit_retry","id=?",arrayOf(key)) else put("unit_retry",key,row);put("evaluation_event","outcome:$oid",obj("id" to oid,"digest" to signature,"result" to JSONObject(row.toString())));row.put("code","Ready").put("grant",false)
            }
            "repairPendingDeliveries" -> result("Ready",false,"tickets" to JSONArray(all("delivery").filter {it.text("state") in setOf("Pending","Applying","Applied")}.take(a.number("limit").toInt().also {if(it !in 1..20)invalid()}).map {it.text("id")}))
            else -> throw ControlError("Unsupported")
        }
    }
    @Synchronized fun bootstrapActualEnd(engine:String) {checkOwner();tx {
        val c=control()
        val b=c.optJSONObject("bootstrap")
        if(c.text("health")=="Recovering" && b?.optString("engineId")==engine) {c.remove("bootstrap");save(c)}
    } }
    @Synchronized fun completeRepair(requestId:String,r:JSONObject) {checkOwner();tx {
        val receipt=get("operation_receipt",requestId) ?: throw ControlError("Fault")
        put("operation_receipt",requestId,receipt.put("result",r))
    } }
    @Synchronized fun detached(engine:String) { checkOwner();tx { all("participant").filter {it.optString("engineId")==engine}.forEach {revokeRow(it)} } }
    @Synchronized fun deliveryForApply(id:String):JSONObject? {
        checkOwner();return tx {
            expire();val c=control();ready(c)
            if(stopped())return@tx null
            val d=get("delivery",id) ?: return@tx null
            if(d.text("state") !in setOf("Pending","Applying","Applied"))return@tx null
            val i=get("intent",d.text("intentId")) ?: throw ControlError("Fault")
            if(c.optString("currentIntent")!=i.text("id") || i.text("state")!="Current" || i.text("semantic")=="None")return@tx null
            if(d.has("retryAfterMs") && wall()<d.number("retryAfterMs"))return@tx null
            if(d.text("state")=="Pending")put("delivery",id,d.put("state","Applying"))
            ticket(d,i)
        }
    }
    @Synchronized fun applied(id:String) { checkOwner();tx {
        val d=get("delivery",id) ?: return@tx
        if(d.text("state") in setOf("Pending","Applying"))d.put("state","Applied")
        d.put("wmCompletedMs",wall());d.remove("retryAfterMs");put("delivery",id,d)
    } }
    @Synchronized fun scheduleWait(id:String) { checkOwner();tx {
        val d=get("delivery",id) ?: return@tx
        if(d.text("state") in setOf("Pending","Applying","Applied") && (!d.has("retryAfterMs") || wall()>=d.number("retryAfterMs"))) {
            val n=minOf(d.optInt("retryCount")+1,6);d.put("retryCount",n).put("retryAfterMs",wall()+minOf(30000L shl (n-1),900000L));put("delivery",id,d)
        }
    } }
    @Synchronized fun terminalUndelivered(id:String):JSONObject? {checkOwner();return tx {
        val d=get("delivery",id) ?: return@tx null
        if(d.text("state") !in setOf("Pending","Applying","Applied"))return@tx null
        put("delivery",id,d.put("state","Finished").put("finishReason","not_delivered"))
        val c=control();val i=get("intent",d.text("intentId")) ?: return@tx null
        if(c.optString("currentIntent")!=i.text("id") || i.text("state")!="Current" || stopped() || c.text("resetState")!="Ready")return@tx null
        val next=delivery(c,i);next.put("retryAfterMs",wall()+30000);put("delivery",next.text("id"),next);ticket(next,i)
    } }
    @Synchronized fun corrupt(id:String) {checkOwner();tx {
        val d=get("delivery",id) ?: return@tx
        if(d.text("state") in setOf("Pending","Applying","Applied")) {
            put("delivery",id,d.put("state","Retired").put("finishReason","corrupt"))
            evaluation(control(),"corrupt:$id",record=false)
        }
    } }
    @Synchronized fun ticketStatus(t:JSONObject):String {
        validateCampaignTicket(t);checkOwner()
        return tx {
            val c=control()
            if(t.text("ledgerEpoch")!=c.text("ledgerEpoch"))return@tx "RejectedObsolete"
            val d=get("delivery",t.number("seq").toString()) ?: return@tx "RejectedObsolete"
            if(d.text("requestUuid")!=t.text("requestUuid") || d.text("intentId")!=t.text("intentId"))return@tx "RejectedObsolete"
            if(d.text("state")=="Claimed")return@tx "AlreadyClaimed"
            if(d.text("state")=="Finished")return@tx "AlreadyFinished"
            val i=get("intent",d.text("intentId")) ?: return@tx "RejectedObsolete"
            if(d.text("state")=="Retired" || c.optString("currentIntent")!=i.text("id") || i.text("state")!="Current" || i.text("semantic")=="None")"RejectedObsolete" else "Eligible"
        }
    }
    @Synchronized fun claim(t:JSONObject,engine:String):JSONObject {validateCampaignTicket(t);checkOwner();return tx {claimInTransaction(t,engine)}}
    /** Durable WorkManager identity is separate from old RPC identities. New root authority is mandatory. */
    @Synchronized fun claimV2(t:JSONObject,attachment:CampaignAttachment):JSONObject {
        validateCampaignTicket(t)
        return v2Transaction {
            v2.checkNativeAdmission(attachment)
            if(!v2RecoveryRegistered)throw ControlError("SchedulerUnavailable")
            v2Collect()
            claimInTransaction(t,attachment.engineId)
        }
    }
    private fun claimInTransaction(t:JSONObject,engine:String):JSONObject {
        expire();val c=control();ready(c)
        if(receiptPressure || count("operation_receipt")>=20000)throw ControlError("CapacityWait")
        if(t.text("ledgerEpoch")!=c.text("ledgerEpoch"))return result("RejectedObsolete")
        val d=get("delivery",t.number("seq").toString()) ?: return result("RejectedObsolete")
        if(d.text("requestUuid")!=t.text("requestUuid") || d.text("intentId")!=t.text("intentId"))return result("RejectedObsolete")
        if(d.text("state") in setOf("Claimed","Finished"))return result(if(d.text("state")=="Claimed")"AlreadyClaimed" else "AlreadyFinished")
        val i=get("intent",d.text("intentId")) ?: return result("RejectedObsolete")
        if(d.text("state")=="Retired" || c.optString("currentIntent")!=i.text("id") || i.text("state")!="Current")return result("RejectedObsolete")
        put("intent",i.text("id"),i.put("state","Consumed"))
        if(stopped() || c.has("activeDriver")) {
            put("delivery",d.text("id"),d.put("state","Finished").put("finishReason",if(stopped())"blocked" else "coalesced"));evaluation(c,"claim:${d.text("id")}",record=false);return result(if(stopped())"Stopped" else "Coalesced")
        }
        val p=reserve(engine,c.text("boundDbUuid"),"driver",null,true)
        put("delivery",d.text("id"),d.put("state","Claimed").put("driverHandle",p.text("id")).put("processEpochOfClaim",processEpoch))
        c.put("activeDriver",p.text("id"));save(c)
        return result("Reserved",false,"handle" to p.text("id"),"dbUuid" to p.text("dbUuid"),"ledgerEpoch" to c.text("ledgerEpoch"),"processEpoch" to processEpoch,"processIncarnation" to processEpoch,"engineId" to engine,"ticket" to t)
    }

}
