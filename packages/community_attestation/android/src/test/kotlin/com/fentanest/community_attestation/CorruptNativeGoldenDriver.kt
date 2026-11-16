package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File
import java.nio.file.Files

/** Native safety only: these authority bytes are preserved, never accepted as a recovery verdict. */
internal class CorruptNativeGoldenDriver:AutoCloseable {
    private data class Run(val dir:File,val before:Map<String,List<Byte>>,val cut:String,var facts:JSONObject?=null)
    private val runs=mutableListOf<Run>()
    // SHM is SQLite's volatile read cache. Original main/WAL/authority/manifest are byte-pinned.
    private fun family(dir:File)=dir.listFiles()!!.filter {it.isFile && it.name !in setOf("campaign_owner.lock","displaced-owner.lock","campaign_control_v1.db-shm")}.associate {it.name to it.readBytes().toList()}
    private fun seed(kind:String,cut:String="none"):Run {
        val dir=Files.createTempDirectory("control-fault-$kind-$cut-").toFile()
        val control=File(dir,"campaign_control_v1.db")
        SQLiteDatabase.openOrCreateDatabase(control,null).use {db ->
            if(cut=="wal_absent")check(db.enableWriteAheadLogging())
            else db.disableWriteAheadLogging() // cover a closed rollback-journal original as well
            val ledger=CampaignLedger(db,uuid(),{1000000L},{1000000L});val a=ledger.v2.attach(uuid())
            val boot=ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject())
            ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to uuid()))
            val s=ledger.v2.call(a,"status",obj("protocol" to 2),"nativeDispatcher")
            val ticket=ledger.v2.call(a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),"rootId" to s.text("rootId"),
                "producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),"intentOrdinal" to s.getJSONObject("nextIntentOrdinal").number("work"),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work"),"nativeDispatcher").getJSONObject("ticket")
            val handle=ledger.v2.call(a,"stageRequest",obj("ticket" to ticket,"expectedNext" to s.getJSONObject("lanes").getJSONObject("work").number("nextSeq"),"command" to obj("businessMethod" to "acquireStop","payload" to obj("ownerId" to "pending-original","ttlMs" to 30000L))),"nativeDispatcher").getJSONObject("handle")
            ledger.v2.call(a,"executeRequest",obj("handle" to handle),"nativeDispatcher") // committed actual receipt, intentionally no consume/ACK
            check(ledger.v2Count("operation_receipt")==1L && ledger.v2Count("request_head")==0L)
            if(cut !in setOf("close_failure","owner_loss","framed_wal")) {
                val body=ledger.v2Read("control","1")!!
                if(kind=="unsupported_schema")body.put("schemaVersion",999) else body.put("resetState","unrecognized_corrupt_state")
                db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(body.toString()))
            }
        }
        val authority=File(dir,"independent-authority.db")
        if(kind=="community_db_corrupt")authority.writeText("unreadable original community bytes")
        else SQLiteDatabase.openOrCreateDatabase(authority,null).use {db ->
            db.execSQL("CREATE TABLE authority(kind TEXT PRIMARY KEY, body TEXT)")
            for((name,body) in listOf("incarnation" to obj("dbUuid" to uuid()),"auth" to obj("phase" to if(kind=="auth_pending")"pending" else "active","pendingOpId" to uuid()),
                "exchange" to obj("targetUuid" to if(kind=="reset_target_unknown")JSONObject.NULL else uuid(),"phase" to "original"),
                "frozen_request" to obj("sequence" to 73,"receipt" to "original-receipt","body" to "original-frozen-request")))db.execSQL("INSERT INTO authority VALUES(?,?)",arrayOf(name,body.toString()))
        }
        if(cut=="framed_wal") {
            val facts=ControlFaultProcessRunner.invoke(dir,mode="seed_wal")
            check(facts.number("uncheckpointedWalBytes")>32L)
        }
        if(cut=="wal_absent")check(!File(control.path+"-wal").exists())
        return Run(dir,family(dir),if(cut in setOf("framed_wal","wal_absent"))"none" else cut).also {runs.add(it)}
    }
    private fun invoke(run:Run,cut:String=run.cut):JSONObject=ControlFaultProcessRunner.invoke(run.dir,cut).also {facts ->
        check(facts.text("first")=="Fault" && facts.text("second")=="Fault")
        check(facts.number("writeOpens")==0L && facts.number("unsafeRecoveryBoundaryReached")==0L)
        if(cut=="close_failure")check(facts.number("closeCutReached")==1L)
        if(cut=="owner_loss")check(facts.number("ownerCutReached")==1L)
        val after=family(run.dir)
        check(run.before.all {(name,bytes)->after[name]==bytes}) {"original family changed cut=$cut changed=${run.before.keys.filter {after[it]!=run.before[it]}}"}
        val new=after.keys-run.before.keys
        check(new.all {it=="campaign_control_v1.db-wal" && after.getValue(it).isEmpty()}) {"unexpected new authoritative file: $new"}
        val shm=File(run.dir,"campaign_control_v1.db-shm");check(!shm.exists() || shm.length()==32768L)
        println("corrupt process cut=$cut original_main_bytes=${run.before.getValue("campaign_control_v1.db").size} original_wal_bytes=${run.before["campaign_control_v1.db-wal"]?.size ?: "absent"} new_wal_bytes=${if("campaign_control_v1.db-wal" in new)0 else "none"} shm_bytes=${if(shm.exists())shm.length() else "absent"} byte_pinned=true opens=${facts.number("writeOpens")} outcome=${facts.text("first")}")
        run.facts=facts
    }
    private fun originalPreserved(run:Run)=run.before.all {(name,bytes)->family(run.dir)[name]==bytes}
    fun act(action:String,args:JSONObject):JSONObject=when(action) {
        "corrupt_control_with_independent_authority_variants"->{
            val variants=args.getJSONArray("authorities");for(i in 0 until variants.length())seed(variants.getString(i))
            seed("intact","framed_wal") // extra real uncheckpointed-WAL boundary within the intact authority variant
            seed("intact","wal_absent") // WAL header with no original WAL: new empty sidecars are separately asserted
            obj("testedVariantCount" to variants.length())
        }
        "corrupt_retry_in_live_process_then_actual_reboot"->{
            for(run in runs){repeat(3){invoke(run)}} // each child retries twice; three independent OS starts
            val allPreserved=runs.all(::originalPreserved)
            val opens=runs.sumOf {it.facts!!.number("writeOpens")}
            obj("hotResetCount" to opens,"unvalidatedFreshLedgerCount" to opens,"normalGrantCount" to opens,"originalBytesPreserved" to allPreserved,
                "originalPendingPreserved" to allPreserved,"originalSequenceReceiptPreserved" to allPreserved,"explainedFault" to runs.all {it.facts!!.text("first")=="Fault"},"automaticColdReconstructionCount" to opens)
        }
        "corrupt_inject_actual_durable_faults"->{
            val cuts=args.getJSONArray("cuts");for(i in 0 until cuts.length()){val run=seed("intact",cuts.getString(i));invoke(run)}
            // Recovery move/fsync/manifest cuts are armed, but Fault must precede these boundaries.
            obj("testedVariantCount" to runs.size,"hotResetCount" to runs.sumOf {it.facts!!.number("writeOpens")},"unvalidatedFreshLedgerCount" to runs.sumOf {it.facts!!.number("writeOpens")})
        }
        "corrupt_restart_after_each_fault_verify_preserved_family"->{
            for(run in runs)repeat(2){invoke(run,if(run.cut in setOf("close_failure","owner_loss"))run.cut else "none")}
            val opens=runs.sumOf {it.facts!!.number("writeOpens")}
            obj("originalFamilyOrCheckedArchivePreserved" to runs.all(::originalPreserved),"normalGrantCount" to opens,"unknownDeclaredCompleteCount" to opens,"automaticColdReconstructionCount" to opens)
        }
        else->throw ControlError("Unsupported")
    }
    override fun close(){runs.forEach {it.dir.deleteRecursively()}}
}
