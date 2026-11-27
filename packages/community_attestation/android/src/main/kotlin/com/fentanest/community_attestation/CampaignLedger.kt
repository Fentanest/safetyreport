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

internal fun isD370NeverBoundControl(value: JSONObject): Boolean =
    value.number("schemaVersion") in 1L..2L &&
        value.text("resetState") == "Ready" &&
        value.number("barrierGeneration") == 0L &&
        listOf("boundDbUuid", "bootstrapVerified", "resetTargetUuid", "recoveryCandidate",
            "recoveryApproval", "recoveryGatePhase", "activeDriver").none(value::has)

/** Short control-only SQLite transactions. No community DB, engine or WM call here. */
internal class CampaignLedger private constructor(
    internal val db: SQLiteDatabase,
    val processEpoch: String,
    private val elapsed: () -> Long,
    private val wall: () -> Long,
    private val ownerValid: () -> Boolean,
    private val recoverySeed:RecoveryPlan?,
) {
    constructor(db:SQLiteDatabase,processEpoch:String,elapsed:()->Long,wall:()->Long,ownerValid:()->Boolean={true}):this(db,processEpoch,elapsed,wall,ownerValid,null)
    private var fault=false
    // ENGINE-ORPHAN afterCommit frames (one per nested tx); declared before init (init runs tx).
    private val actionFrames=java.util.ArrayDeque<MutableList<()->Unit>>()
    private var mutationRevision=0L
    private val progressFrames=java.util.ArrayDeque<MutableSet<String>>()
    @Synchronized internal fun <T> callbackAdmission(body:()->T):T {checkOwner();return body()}
    internal fun callbackMutationRevision():Long=mutationRevision // ledger monitor required
    private var originalRequest:JSONObject?=null
    internal fun v2CapacityWait()=listOf("operation_receipt","participant","permit","barrier").any {count(it)>=20000}
    private val receiptPressure:Boolean get()=count("operation_receipt")>=20000
    companion object {
        internal fun forRecoveryStage(db:SQLiteDatabase,processEpoch:String,elapsed:()->Long,wall:()->Long,ownerValid:()->Boolean,plan:RecoveryPlan):CampaignLedger {
            if(!ownerValid())throw ControlError("Fault")
            require(plan.phase==RecoveryJournalPhase.ARCHIVED && plan.origin==RecoveryOrigin.CONTROL && plan.continuity!=null)
            return CampaignLedger(db,processEpoch,elapsed,wall,ownerValid,plan)
        }
        /** Shared value validator; recovery reads the same rules without constructing/migrating a ledger. */
        internal fun validateStoredRecord(table:String,r:JSONObject):JSONObject {
            val states=when(table) {
                "participant"->setOf("Reserved","Running","Revoking","Fenced","Ended")
                "permit"->setOf("Granted","InUse","Closed")
                "barrier"->setOf("Held","Stale","Released")
                else->null
            }
            if(states!=null && r.text("state") !in states)throw ControlError("Fault")
            if(table=="barrier") {
                if(!r.has("origin"))r.put("origin","unknown")
                if(r.text("origin") !in setOf("native_db_reset","ordinary_owner","unknown"))throw ControlError("Fault")
                if(!r.has("actualReleaseConfirmed"))r.put("actualReleaseConfirmed",false)
                r.flag("actualReleaseConfirmed")
            }
            if(table=="participant") {
                r.flag("covered")
                if(r.has("originalEndConfirmed") && r.flag("originalEndConfirmed") && r.text("state")!="Ended")throw ControlError("Fault")
            }
            if(table=="permit") {
                if(r.text("kind") !in setOf("business_write","community_prepare","personal_destructive","db_reset"))throw ControlError("Fault")
                if(r.has("originalCloseConfirmed") && r.flag("originalCloseConfirmed") && r.text("state")!="Closed")throw ControlError("Fault")
                if(r.has("entered")) {
                    val entered=r.flag("entered")
                    if((r.text("state")=="Granted" && entered) || (r.text("state")=="InUse" && !entered))throw ControlError("Fault")
                }
            }
            return r
        }
        /** Null in production. Observation-only crash cuts, never a recovery policy. */
        internal var creationStepForTest:((String)->Unit)?=null
        val tables=listOf("request_stream","request_producer","request_head","pending_outcome","control","barrier","participant","permit","intent","delivery","operation_receipt","unit_retry","evaluation_event")
        val methods=setOf("beginBootstrap","bootstrapDbVerified","bootstrapActualEnd","enterOrCoalesceDriver","reserveUnit","enterUnit","heartbeat","revoke","end","beginWrite","enterWrite","abandonWrite","actualTxnEnd","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","closeProtected","dbResetBegin","dbResetComplete","dbResetObserved","finishDriverWithoutPlan","status","processIncarnation","laneSnapshot")
        private val units=setOf("U-M2","U-N","U-R","U-C.recv","U-C.local","U-G")
    }
    init {
        db.execSQL("PRAGMA synchronous=FULL")
        creationStepForTest?.invoke("synchronous")
        tx {
            tables.forEach { db.execSQL("CREATE TABLE IF NOT EXISTS $it(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)");creationStepForTest?.invoke("table_$it") }
            var c=get("control","1")
            val hadControl=c!=null
            if(c==null) {
                c=obj("schemaVersion" to 1,"ledgerEpoch" to (recoverySeed?.candidateEpoch ?: uuid()),"nextSeq" to 1L,"barrierGeneration" to 0L,
                    "resetState" to "Ready")
            }
            recoverySeed?.let {seed ->
                val facts=seed.continuity ?: throw ControlError("Unsupported")
                if(seed.origin!=RecoveryOrigin.CONTROL)throw ControlError("Unsupported")
                if(c.has("recoveryCandidate")) {
                    val stamp=c.getJSONObject("recoveryCandidate")
                    if(c.text("ledgerEpoch")!=seed.candidateEpoch || stamp.text("recoveryId")!=seed.recoveryId)throw ControlError("Fault")
                }else {
                    if(hadControl)throw ControlError("Fault")
                    // Only the owned, unpublished stage constructor supplies this seed.
                    // Source approval and canonical publication are separate coordinator steps.
                    c.put("ledgerEpoch",seed.candidateEpoch).put("resetState",facts.resetState)
                    if(facts.bound==null)c.remove("boundDbUuid") else c.put("boundDbUuid",facts.bound)
                    if(facts.resetTarget==null)c.remove("resetTargetUuid") else c.put("resetTargetUuid",facts.resetTarget)
                    c.put("recoveryGatePhase","awaiting_source")
                    c.put("recoveryCandidate",obj("format" to 1,"recoveryId" to seed.recoveryId,"candidateEpoch" to seed.candidateEpoch,"origin" to seed.origin.wire,"oldLedgerEpoch" to facts.ledgerEpoch))
                }
            }
            if(c.number("schemaVersion") !in 1L..2L) throw ControlError("Fault")
            if(hadControl && c.number("schemaVersion")==1L && !c.has("legacyRowFingerprint"))c.put("legacyRowFingerprint",legacyRowFingerprint(c))
            c.put("previousSchema",c.number("schemaVersion")).put("schemaVersion",2)
            c.put("processEpoch",processEpoch).put("health","Recovering").remove("bootstrap")
            c.remove("activeDriver"); c.remove("planner")
            // D221 (D1 request 3): the restricted recovery chain names the handles/barriers/permits of the process
            // that owned them; the same ProcessGone that deletes those rows below ends that chain. A new process
            // re-runs its original obligations under a new gate and chain.
            c.remove("recoveryChain")
            // ProcessGone proves these obligations ended. Their terminal state
            // and collection are one atomic recovery, not per-row live rewrites.
            c.put("lastRecovery",obj("participants" to count("participant"),"permits" to count("permit"),"barriers" to count("barrier")))
            // Only boot under the newly-held process-life lock reaches here.
            // Old identities are fenced by processEpoch before any row lookup.
            for(table in listOf("participant","permit","barrier","operation_receipt","evaluation_event","request_stream","request_producer","request_head")) db.delete(table,null,null)
            for(key in listOf("evaluationReqSeq","evaluationDoneSeq","evaluationScheduledThrough","evaluationDueMs","controlRetryCount"))c.remove(key)
            c.put("campaignFeatureRetired",true)
            creationStepForTest?.invoke("control_before_write")
            put("control","1",c)
            creationStepForTest?.invoke("control_after_write")
        }
        creationStepForTest?.invoke("creation_committed")
    }
    internal val v2 by lazy {CampaignControlV2(this)}
    /** D244 CREATION-SCOPE §5.1: immutable first-open record of a schemaVersion-1 row,
     * written in the same tx as the upgrade. The shape is evaluated after removing the
     * v2.7.5 process-life keys, exactly as v2.7.5 init removes them on its next open
     * (v2.7.5 CampaignLedger.kt:58-59); bound/verified/target keys still make shape other.
     * neverBoundAtFirstOpen covers the key/state conditions; business counts are recorded
     * separately and both are required by the status recheck. */
    private fun legacyRowFingerprint(c:JSONObject):JSONObject {
        return legacyRowFingerprintFor(c,mapOf("intent" to count("intent"),"delivery" to count("delivery"),"unit_retry" to count("unit_retry")))
    }
    internal fun v2Read(table:String,id:String)=get(table,id)
    internal fun v2Write(table:String,id:String,value:JSONObject)=put(table,id,value)
    internal fun v2Delete(table:String,id:String) {
        val previous=if(table in setOf("participant","permit","barrier","request_stream"))get(table,id) else null
        if(db.delete(table,"id=?",arrayOf(id))>0) {
            mutationRevision=inc(mutationRevision)
            previous?.let {progressRoot(if(table=="request_stream")id else it.optString("rootId"))}
        }
    }
    internal fun progressRoot(root:String) {if(root.isNotEmpty() && progressFrames.isNotEmpty())progressFrames.last.add(root)}
    internal fun v2Count(table:String)=count(table)
    /** ENGINE-ORPHAN §5: does any row of [table] still belong to [engine]? (inside the caller's transaction) */
    internal fun v2AnyForEngine(table:String,engine:String)=all(table).any {it.optString("engineId")==engine}
    @Synchronized internal fun <T> v2Transaction(body:()->T):T {checkOwner();return tx {expire();body()}}
    /** Executed inside the same tx as result + lane watermark. No nested v1 receipt path. */
    internal fun v2Execute(method:String,payload:JSONObject,engine:String,handle:JSONObject):JSONObject {
        val previous=originalRequest;originalRequest=handle
        try {
            val c=control();val a=JSONObject(payload.toString()).put("requestId",handle.text("requestId"))
            val value=if(method=="bootstrapDbVerified") {
                execute(method,a,engine,c)
                result("Ready",false,"boundDbUuid" to c.text("boundDbUuid"),"health" to c.text("health"))
            }else execute(method,a,engine,c)
            value.put("replayed",false)
            if(!controlV2Matches(controlV2Schemas.getJSONObject("result_$method"),value))throw ControlError("Fault")
            return value
        }finally {originalRequest=previous}
    }
    private fun bindOriginal(row:JSONObject):JSONObject {
        val h=originalRequest ?: throw ControlError("Fault")
        return row.put("consumerOwner",h.text("consumerOwner")).put("producer",h.text("producer")).put("rootId",h.text("rootId"))
    }
    internal fun nativeConsumer(a:CampaignAttachment,payload:JSONObject):String? {
        for(field in listOf("handle","permitId","barrierId","capability","parentHandle"))if(payload.has(field)) {
            val id=payload.text(field)
            val row=get("participant",id) ?: get("permit",id) ?: get("barrier",id) ?: control().optJSONObject("bootstrap")?.takeIf {it.optString("id")==id}
            if(row!=null && row.optString("engineId")==a.engineId && row.optString("producer")=="nativeDispatcher")return row.text("consumerOwner")
        }
        return null
    }
    internal fun v2RootResourcesEnded(a:CampaignAttachment):Boolean {
        if(control().optJSONObject("bootstrap")?.optString("engineId")==a.engineId)return false
        return listOf("participant","permit","barrier").all {table ->all(table).none {it.optString("engineId")==a.engineId}}
    }
    internal fun v2Collect() {
        releaseQuiescentInternalStops()
        if(listOf("participant","permit","barrier").all {count(it)==0L})return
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
        val c=control();listOf("activeDriver").forEach {c.optString(it).takeIf(String::isNotEmpty)?.let(refs::add)}
        val permits=all("permit")
        permits.filter {it.text("state")=="Closed" && it.opt("originalCloseConfirmed")==true && it.text("id") !in refs}.forEach {v2Delete("permit",it.text("id"))}
        val remainingPermits=all("permit")
        all("barrier").filter {b -> b.text("state")=="Released" && b.optBoolean("actualReleaseConfirmed",false) && b.text("id") !in refs && remainingPermits.none {it.optString("barrierId")==b.text("id")}}.forEach {v2Delete("barrier",it.text("id"))}
        val participants=all("participant").associateBy {it.text("id")}.toMutableMap()
        var changed=true
        while(changed) {
            changed=false
            val terminal=participants.values.filter {p ->
                p.text("state")=="Ended" && p.opt("originalEndConfirmed")==true && p.text("id") !in refs &&
                    participants.values.none {it.optString("parentHandle")==p.text("id")} &&
                    remainingPermits.none {it.optString("holderHandle")==p.text("id")}
            }
            terminal.forEach {p ->v2Delete("participant",p.text("id"));participants.remove(p.text("id"));changed=true}
        }
    }
    /** Only our native-origin stop can be confirmed without its issuing consumer.
     * Reads are ledger-owned data only: never acquire a session monitor here. */
    private fun releaseQuiescentInternalStops() {
        val candidates=all("barrier").filter {it.optString("origin","unknown")=="native_db_reset" && !it.optBoolean("actualReleaseConfirmed",false)}
        if(candidates.isEmpty())return
        if(all("participant").any {it.text("state") !in setOf("Ended","Fenced")} || openPermits().isNotEmpty() || v2.hasUncertainNativeControl())return
        for(b in candidates)put("barrier",b.text("id"),b.put("state","Released").put("actualReleaseConfirmed",true))
        // Deliberately no writes to resetState, boundDbUuid or resetTargetUuid.
    }
    internal var aliasFirstBinding: ((String, String, String) -> Unit)? = null

    /** Read-only validation under the same owner/monitor as an ordinary bind.
     * The caller supplies the actual attachment, never the Dart engine label. */
    @Synchronized internal fun <T> whileD370NeverBound(
        attachment: CampaignAttachment,
        requireBootstrap: Boolean,
        action: (JSONObject) -> T,
    ): T {
        checkOwner()
        val c = control()
        val bootstrap = c.optJSONObject("bootstrap")
        val bootstrapMatches = if (bootstrap == null) !requireBootstrap && !c.has("bootstrap")
            else bootstrap.optString("engineId") == attachment.engineId &&
                bootstrap.optString("rootId") == attachment.rootId && bootstrap.optString("producer") == "dartRoot"
        if (attachment.closed || attachment.admissionClosed || !bootstrapMatches ||
            !isD370NeverBoundControl(c) || c.text("health") != "Recovering" ||
            v2.hasUncertainNativeControl()) throw ControlError("CompletionMismatch")
        // The store callback follows the beginBootstrap ACK. A pre-bootstrap
        // observation has no bootstrap row. Both require idle request lanes.
        val activeTables = listOf("request_head", "pending_outcome", "operation_receipt", "participant",
            "permit", "intent", "delivery", "barrier", "unit_retry", "evaluation_event")
        if (activeTables.any { count(it) != 0L }) throw ControlError("CompletionMismatch")
        for (producer in all("request_producer")) {
            for (lane in listOf("work", "settle")) {
                val state = producer.getJSONObject(lane)
                if (state.has("current") || state.has("assignedSeq") || state.has("pendingCancel")) {
                    throw ControlError("CompletionMismatch")
                }
            }
        }
        return action(c)
    }

    @Synchronized internal fun recoveryLiveObservation() {
        checkOwner();val c=control()
        if(c.number("schemaVersion") !in 1L..2L || c.text("resetState") !in setOf("Ready","InProgress"))throw ControlError("Fault")
        requireRecoveryUuid(c.text("ledgerEpoch"))
    }
    @Synchronized internal fun nativeCollectionFault() {fault=true}
    private fun inc(v:Long):Long { if(v==Long.MAX_VALUE) throw ControlError("Fault"); return v+1 }
    private fun stored(table:String,raw:String):JSONObject {
        try {
            val r=JSONObject(raw)
            validateStoredRecord(table,r)
            return r
        }catch(e:Exception){fault=true;throw ControlError("Fault")}
    }
    private fun get(table:String,id:String):JSONObject? = db.rawQuery("SELECT body FROM $table WHERE id=?",arrayOf(id)).use { if(it.moveToFirst()) stored(table,it.getString(0)) else null }
    private fun all(table:String):List<JSONObject> = db.rawQuery("SELECT body FROM $table",null).use { c -> buildList { while(c.moveToNext()) add(stored(table,c.getString(0))) } }
    private fun count(table:String):Long=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
    private fun put(table:String,id:String,v:JSONObject) {
        if(v.toString().toByteArray().size>16384) throw ControlError("CapacityWait")
        if(get(table,id)==null && count(table)>=20000) {
            if(count(table)>=20000)throw ControlError("CapacityWait")
        }
        val prior=if(table in setOf("participant","permit","barrier"))get(table,id) else null
        val cv=android.content.ContentValues().apply { put("id",id);put("body",v.toString()) }
        db.insertWithOnConflict(table,null,cv,SQLiteDatabase.CONFLICT_REPLACE).also { if(it<0) throw ControlError("Fault") }
        mutationRevision=inc(mutationRevision)
        if(prior!=null && ((prior.opt("state")!=v.opt("state") && v.optString("state") in setOf("Ended","Closed","Released","Fenced")) ||
            (prior.opt("originalEndConfirmed")!=true && v.opt("originalEndConfirmed")==true) ||
            (prior.opt("originalCloseConfirmed")!=true && v.opt("originalCloseConfirmed")==true) ||
            (prior.opt("actualReleaseConfirmed")!=true && v.opt("actualReleaseConfirmed")==true)))progressRoot(v.optString("rootId"))
    }
    private fun control()=get("control","1") ?: throw ControlError("Fault")
    private fun save(c:JSONObject)=put("control","1",c)
    /** ENGINE-ORPHAN: process-memory gate updates that must follow ONLY a committed ledger change. */
    private fun afterCommit(action:()->Unit) {actionFrames.last().add(action)}
    private fun <T> tx(body:()->T):T {
        db.beginTransaction()
        val hints=linkedSetOf<String>();progressFrames.addLast(hints);var successful=false
        val actions=mutableListOf<()->Unit>();actionFrames.addLast(actions)
        try { val r=body();db.setTransactionSuccessful();successful=true;return r }
        catch(e:ControlError) {if(e.code=="Fault")fault=true;throw e}
        catch(e:Exception) {fault=true;throw ControlError("Fault")}
        finally {
            try {db.endTransaction()}catch(e:Exception){successful=false;fault=true;throw ControlError("Fault")}
            finally {
                check(progressFrames.removeLast()===hints)
                check(actionFrames.removeLast()===actions)
                if(successful) {
                    if(progressFrames.isNotEmpty())progressFrames.last.addAll(hints)
                    else hints.forEach {v2.progressAfterCommit(it)}
                    // ENGINE-ORPHAN afterCommit: nested frames hand up; only the outermost commit runs them.
                    if(actionFrames.isNotEmpty())actionFrames.last.addAll(actions) else actions.forEach {it()}
                }
            }
        }
    }
    private fun checkOwner() { if(!ownerValid()) { fault=true;throw ControlError("Fault") }; if(fault) throw ControlError("Fault") }
    @Synchronized fun observe(engine:String):JSONObject {
        checkOwner()
        return try { tx { expire(); snapshot(engine) } } catch(e:android.database.SQLException) { fault=true;throw ControlError("Fault") }
    }
    private fun snapshot(engine:String):JSONObject {
        val c=control()
        return obj("code" to c.text("health"),"grant" to false,"health" to c.text("health"),"ledgerEpoch" to c.text("ledgerEpoch"),
            "processEpoch" to processEpoch,"engineId" to engine,"boundDbUuid" to c.opt("boundDbUuid"),"resetState" to c.text("resetState"),"capacityWait" to receiptPressure)
    }
    private fun result(code:String,grant:Boolean=false,vararg fields:Pair<String,Any?>)=obj("code" to code,"grant" to grant,*fields)
    private fun ready(c:JSONObject, allowReset:Boolean=false) {
        if(c.text("health")!="Ready") throw ControlError("StorageWait")
        if(!allowReset && c.text("resetState")!="Ready") throw ControlError("StorageWait")
    }
    private fun bound(a:JSONObject,c:JSONObject) { if(a.text("dbUuid")!=c.optString("boundDbUuid")) throw ControlError("Stale") }
    private fun own(table:String,id:String,engine:String,consumer:Boolean=true):JSONObject {
        val r=get(table,id) ?: throw ControlError("Foreign")
        if(r.optString("engineId")!=engine || r.optString("processEpoch")!=processEpoch) throw ControlError("Foreign")
        originalRequest?.let {h ->if(consumer && (r.optString("consumerOwner")!=h.text("consumerOwner") || r.optString("producer")!=h.text("producer")))throw ControlError("IntentOwnerMismatch")}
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
        val c=control(); if(c.optString("activeDriver")==id)c.remove("activeDriver");save(c)
    }
    private fun revokeRow(p:JSONObject) {
        if(p.text("state")=="Ended")return
        val id=p.text("id");p.put("revokeRequested",true)
        openPermits(id).filter {it.text("state")=="Granted"}.forEach {put("permit",it.text("id"),it.put("state","Closed"))}
        when(p.text("state")) {
            "Reserved"->p.put("state","Ended").put("endReason","never_entered")
            "Running"->if(p.flag("covered"))p.put("state",if(openPermits(id).isEmpty())"Fenced" else "Revoking")
        }
        put("participant",id,p)
        if(p.text("state") in setOf("Ended","Fenced"))clearSlots(id)
        children(id).forEach(::revokeRow)
    }
    private fun fenceAfterClose(id:String) {
        val p=get("participant",id) ?: return
        if(p.text("state")=="Revoking" && openPermits(id).isEmpty()) {put("participant",id,p.put("state","Fenced"));clearSlots(id)}
    }
    private fun drained():String {
        if(openPermits(protection=false).isNotEmpty()) return "Timeout"
        val ps=all("participant").filter { it.text("state")!="Ended" }
        return if(ps.isEmpty()) "Drained" else if(ps.all {it.text("state")=="Fenced"}) "DrainedFenced" else "Timeout"
    }
    private fun reserve(engine:String,dbUuid:String,unit:String,parent:String?,covered:Boolean):JSONObject {
        val id=uuid();val p=obj("id" to id,"engineId" to engine,"processEpoch" to processEpoch,"dbUuid" to dbUuid,
            "unit" to unit,"parentHandle" to parent,"covered" to covered,"state" to "Reserved","originalEndConfirmed" to false)
        bindOriginal(p);put("participant",id,p);return p
    }
    private fun closePermit(p:JSONObject,original:Boolean=false) {
        // Native entry is not a semantic body-run proof. Retain it solely to
        // distinguish an unused auto-close from an actual entered SQL end.
        when(p.text("state")){"Granted"->p.put("entered",false);"InUse"->p.put("entered",true)}
        p.put("state","Closed")
        if(original)p.put("originalCloseConfirmed",true)
        put("permit",p.text("id"),p);p.optString("holderHandle").takeIf {it.isNotEmpty()}?.let {fenceAfterClose(it)}
    }
    private fun canEnd(p:JSONObject)=openPermits(p.text("id")).isEmpty() && children(p.text("id")).isEmpty()
    private fun endRow(p:JSONObject,reason:String) {
        // Only the original authenticated ordinary end path calls this helper.
        // Native suppression/revocation records Ended independently and cannot
        // acknowledge the original consumer's preparation/children cleanup.
        put("participant",p.text("id"),p.put("state","Ended").put("endReason",reason).put("originalEndConfirmed",true));clearSlots(p.text("id"))

    }
    private fun execute(m:String,a:JSONObject,e:String,c:JSONObject):JSONObject {
        if(m=="beginBootstrap") {
            if(c.text("health")!="Recovering") throw ControlError("InvalidTransition")
            c.optJSONObject("bootstrap")?.let {held ->
                // ENGINE-ORPHAN DetachedBootstrapDrained: only a sealed original scope whose every bootstrap-bound
                // storage lease was actually released. Busy otherwise; time/retries/this request never release it.
                if(!bootstrapGate.drainedOrphan(held.text("id"),held.text("engineId")))return result("Busy")
                c.remove("bootstrap");afterCommit {bootstrapGate.forget(held.text("id"));bootstrapWaiters.rowRemoved(held.text("id"))}
            }
            val b=bindOriginal(obj("id" to uuid(),"engineId" to e));c.put("bootstrap",b);save(c)
            afterCommit {bootstrapGate.granted(b.text("id"),e)}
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
            if(b?.optString("id")==capability) {
                if(b.text("engineId")!=e)throw ControlError("Foreign")
                originalRequest?.let {if(b.optString("consumerOwner")!=it.text("consumerOwner") || b.optString("producer")!=it.text("producer"))throw ControlError("IntentOwnerMismatch")}
            }
            if(c.text("health")=="Recovering" && b!=null && b.optString("engineId")==e && b.text("id")==capability) {c.remove("bootstrap");save(c);afterCommit {bootstrapGate.forget(capability);bootstrapWaiters.rowRemoved(capability)}}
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
            originalRequest?.let {if(b.optString("consumerOwner")!=it.text("consumerOwner") || b.optString("producer")!=it.text("producer"))throw ControlError("IntentOwnerMismatch")}
            val dbUuid=a.text("dbUuid");UUID.fromString(dbUuid)
            if(c.text("resetState")!="Ready" && c.has("resetTargetUuid") && c.text("resetTargetUuid")!=dbUuid)throw ControlError("StorageWait")
            if (!c.has("boundDbUuid")) aliasFirstBinding?.invoke(c.text("ledgerEpoch"), dbUuid, e)
            c.put("bootstrapVerified",obj("engineId" to e,"requestId" to a.text("requestId"),"capability" to a.text("capability"),"dbUuid" to dbUuid))
            c.put("boundDbUuid",dbUuid).put("resetState","Ready").put("health","Ready");c.remove("bootstrap");c.remove("resetTargetUuid");save(c)
            afterCommit {bootstrapGate.forget(b.text("id"));bootstrapWaiters.rowRemoved(b.text("id"))}
            return snapshot(e)
        }
        ready(c, m in setOf("end","heartbeat","revoke","actualTxnEnd","abandonWrite","closeProtected","acquireStop","renewStop","releaseStop","drain","beginProtected","enterProtected","dbResetBegin","dbResetComplete","dbResetObserved","finishDriverWithoutPlan"))
        return when(m) {
            "enterOrCoalesceDriver" -> {
                bound(a,c);if(stopped())return result("Stopped")
                if(c.has("activeDriver"))return result("Coalesced")
                val p=reserve(e,a.text("dbUuid"),"driver",null,true);c.put("activeDriver",p.text("id"));save(c)
                result("Reserved",false,"handle" to p.text("id"))
            }
            "reserveUnit" -> {
                bound(a,c);if(stopped())return result("Stopped")
                val parent=own("participant",a.text("parentHandle"),e,consumer=false)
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
            "end" -> {val p=participant(a,e);if(!canEnd(p)) result("Busy") else {endRow(p,when(p.text("state")){"Reserved"->"never_entered";"Ended"->p.optString("endReason","actual_end");else->"actual_end"});result("Ended")}}
            "beginWrite" -> {
                val p=participant(a,e);bound(a,c)
                if(stopped() || p.text("state")!="Running" || !p.flag("covered") || p.text("dbUuid")!=a.text("dbUuid"))return result("Stopped")
                val id=uuid();put("permit",id,bindOriginal(obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"holderHandle" to p.text("id"),"dbUuid" to p.text("dbUuid"),"kind" to "business_write","state" to "Granted","entered" to false,"originalCloseConfirmed" to false)));result("Granted",false,"permitId" to id)
            }
            "enterWrite","enterProtected" -> {
                val p=permit(a,e);val business=p.text("kind")=="business_write"
                if(business!=(m=="enterWrite"))invalid()
                if(p.text("state")!="Granted")return result(if(p.text("state")=="InUse")"AlreadyEntered" else "Closed")
                val ok=if(business) !stopped() && c.text("resetState")=="Ready" && get("participant",p.text("holderHandle"))?.optString("state")=="Running" && p.text("dbUuid")==c.text("boundDbUuid") else {
                    val b=get("barrier",p.text("barrierId"));(c.text("resetState")=="Ready" || p.text("kind")=="db_reset") && b?.optString("state")=="Held" && b.optString("engineId")==e && b.number("generation")==p.number("generation") && p.text("dbUuid")==c.text("boundDbUuid")
                }
                if(!ok) {closePermit(p);result("Closed")} else {put("permit",p.text("id"),p.put("state","InUse").put("entered",true));result("InUse",true)}
            }
            "actualTxnEnd","closeProtected","abandonWrite" -> {
                val p=permit(a,e);val state=p.text("state")
                if((p.text("kind")=="business_write")!=(m!="closeProtected"))invalid()
                val entered=when(state){"Granted"->false;"InUse"->true;"Closed"->p.opt("entered") as? Boolean ?: throw ControlError("UnknownDisposition");else->throw ControlError("Fault")}
                if((m=="abandonWrite" && entered) || (m=="actualTxnEnd" && !entered))throw ControlError("InvalidTransition")
                closePermit(p,original=true);result("Closed")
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
                val b=obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"ownerId" to owner,"generation" to gen,"state" to "Held","deadlineElapsedMs" to elapsed()+ttl,"origin" to "ordinary_owner","actualReleaseConfirmed" to false)
                bindOriginal(b)
                put("barrier",id,b);all("participant").forEach {revokeRow(it)}
                result("Held",false,"barrierId" to id,"generation" to gen,"deadlineElapsedMs" to b.number("deadlineElapsedMs"))
            }
            "renewStop" -> {
                val b=barrierOwned(a,e,false);val ttl=a.number("ttlMs");if(ttl !in 1000..300000)invalid()
                if(b.text("state")!="Held")result("Lost") else {put("barrier",b.text("id"),b.put("deadlineElapsedMs",elapsed()+ttl));result("Held",false,"deadlineElapsedMs" to b.number("deadlineElapsedMs"))}
            }
            "releaseStop" -> {
                val b=barrierOwned(a,e,false)
                if(openPermits(protection=true).any {it.optString("barrierId")==b.text("id")}) result("Busy") else {
                    put("barrier",b.text("id"),b.put("state","Released").put("actualReleaseConfirmed",true));result("Released")
                }
            }
            "drain" -> {val b=barrierOwned(a,e,false);result(if(b.text("state")=="Held")drained() else "NotHeld")}
            "beginProtected" -> {
                val b=barrierOwned(a,e);bound(a,c);val kind=a.text("kind")
                if(kind !in setOf("community_prepare","personal_destructive","db_reset"))invalid()
                if(c.text("resetState")!="Ready" && kind!="db_reset")throw ControlError("StorageWait")
                if(openPermits(protection=true).isNotEmpty())return result("Busy")
                val d=drained();if(d!="Drained" && !(kind=="community_prepare" && d=="DrainedFenced"))return result("Busy")
                val id=uuid();put("permit",id,bindOriginal(obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"dbUuid" to a.text("dbUuid"),"barrierId" to b.text("id"),"generation" to b.number("generation"),"kind" to kind,"state" to "Granted","entered" to false,"originalCloseConfirmed" to false)));result("Granted",false,"permitId" to id)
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
                    c.put("resetState","InProgress").put("resetTargetUuid",id);save(c);result("InProgress")
                } else {
                    if(c.optString("resetTargetUuid")!=id || p.optString("resetTargetUuid")!=id)throw ControlError("Stale")
                    c.put("boundDbUuid",id).put("resetState","Ready");c.remove("resetTargetUuid");save(c)
                    put("permit",p.text("id"),p.put("resetComplete",true));result("Ready")
                }
            }
            "dbResetObserved" -> {
                val p=participant(a,e)
                if(p.text("state")=="Ended")return result("Ended")
                // Validate the still-owned original DB before recording any observation,
                // including Fenced/Revoking/Reserved. An old DB cannot re-fence a new binding.
                if(p.text("dbUuid")!=c.text("boundDbUuid"))throw ControlError("Stale")
                if(!a.isNull("observedDbUuid") && a.text("observedDbUuid")==c.text("boundDbUuid"))return result(p.text("state"))
                c.put("resetState","InProgress");save(c)
                if(!stopped()) {
                    val id=uuid();val gen=inc(c.number("barrierGeneration"));c.put("barrierGeneration",gen);save(c)
                    put("barrier",id,bindOriginal(obj("id" to id,"engineId" to e,"processEpoch" to processEpoch,"ownerId" to "db_reset_observed","generation" to gen,"state" to "Held","deadlineElapsedMs" to elapsed()+30000,"origin" to "native_db_reset","actualReleaseConfirmed" to false)))
                }
                val neverEntered=p.text("state")=="Reserved"
                all("participant").forEach {revokeRow(it)}
                result(if(neverEntered)"Ended" else "Stopped")
            }
            "finishDriverWithoutPlan" -> {
                val p=participant(a,e);if(p.text("unit")!="driver")invalid()
                val outcome=a.text("outcome");if(outcome !in setOf("stopped","failed","yield"))invalid()
                if(!a.flag("resourcesEnded") || !canEnd(p))result("Busy")
                else {endRow(p,when(p.text("state")){"Reserved"->"never_entered";"Ended"->p.optString("endReason",outcome);else->outcome});result("Ended")}
            }
            else -> throw ControlError("Unsupported")
        }
    }
    @Synchronized fun bootstrapActualEnd(engine:String) {checkOwner();tx {
        val c=control()
        val b=c.optJSONObject("bootstrap")
        if(c.text("health")=="Recovering" && b?.optString("engineId")==engine) {c.remove("bootstrap");save(c)}
    } }
    /** ENGINE-ORPHAN 4.1 waiters of THIS ledger: woken only from committed bootstrap-row removals. */
    internal val bootstrapWaiters=BootstrapAvailabilityWaiters()
    /** Check the CURRENT row and register in the same ledger critical section (no lost transition). */
    @Synchronized internal fun registerBootstrapWaiter(session:NativeCompletionSession,waiterId:String,generation:Long,delivery:BootstrapAvailabilityWaiters.Delivery):JSONObject? {
        checkOwner()
        return tx {
            val b=control().optJSONObject("bootstrap")
            val releasedNow=b==null || b.optString("engineId")==session.engineId || bootstrapGate.drainedOrphan(b.text("id"),b.text("engineId"))
            bootstrapWaiters.register(session,waiterId,generation,b?.optString("id"),releasedNow,delivery)
        }
    }
    /** ENGINE-ORPHAN gate of THIS ledger (process memory). Storage reaches it through ControlBootstrapIo. */
    internal val bootstrapGate=BootstrapIoGate {engine,capability ->detachedBootstrapDrained(engine,capability);v2.sourceLostDispositionFor(engine)}
    /** Native DetachedBootstrapDrained: exact original row CAS after actual rundown. Not bootstrapActualEnd: no
     * request/receipt/ACK is created for the dead consumer and bound/reset/auth data is never written. */
    @Synchronized internal fun detachedBootstrapDrained(engine:String,capability:String) {checkOwner();tx {
        val c=control();val b=c.optJSONObject("bootstrap")
        if(c.text("health")=="Recovering" && b!=null && b.optString("id")==capability && b.optString("engineId")==engine &&
            bootstrapGate.drainedOrphan(capability,engine)) {c.remove("bootstrap");save(c);afterCommit {bootstrapGate.forget(capability);bootstrapWaiters.rowRemoved(capability)}}
    } }
    @Synchronized fun detached(engine:String) { checkOwner();tx { all("participant").filter {it.optString("engineId")==engine}.forEach {revokeRow(it)} } }
}
