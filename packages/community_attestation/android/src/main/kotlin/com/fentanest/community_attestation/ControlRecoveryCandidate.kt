package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import java.io.File
import java.security.MessageDigest

internal data class RecoveryCandidateArtifact(val recoveryId:String,val candidateEpoch:String,val stageBasename:String,val size:Long,val sha256:String)
/** Pre-publication only. The OWNER no-clobber entry/phase writer is deliberately not substituted. */
internal class ControlRecoveryCandidate(private val io:ControlRecoveryIo,private val journal:ControlRecoveryJournal,private val processEpoch:String) {
    private var poisoned=false
    internal var closeForTest:((SQLiteDatabase)->Unit)?=null
    private fun hash(file:File):String {
        val md=MessageDigest.getInstance("SHA-256")
        file.inputStream().use {input ->val chunk=ByteArray(65536);while(true){val n=input.read(chunk);if(n<0)break;md.update(chunk,0,n)}}
        return md.digest().joinToString(""){"%02x".format(it)}
    }
    private fun archive(plan:RecoveryPlan) {
        io.check()
        for(part in plan.inventory) {
            val original=io.file("campaign_control_v1.db${part.suffix}");require(!original.exists())
            val saved=io.file("campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}")
            if(part.present)require(saved.isFile && saved.length()==part.size && hash(saved)==part.sha256) else require(!saved.exists())
        }
    }
    private fun verify(file:File,plan:RecoveryPlan) {
        var db:SQLiteDatabase?=null
        try {
            db=SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            db.rawQuery("PRAGMA quick_check",null).use {require(it.moveToFirst() && it.getString(0)=="ok")}
            db.rawQuery("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='control'",null).use {require(it.moveToFirst());if(it.getLong(0)==0L)throw UnpublishedIncomplete()}
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {if(!it.moveToFirst())throw UnpublishedIncomplete();ControlRecoveryJson.objectFrom(it.getString(0).toByteArray(Charsets.UTF_8))}
            db.rawQuery("SELECT count(*) FROM control",null).use {require(it.moveToFirst() && it.getLong(0)==1L)}
            require(body.number("schemaVersion")==2L && body.text("ledgerEpoch")==plan.candidateEpoch && body.text("health")=="Recovering")
            val stamp=body.getJSONObject("recoveryCandidate");require(stamp.text("recoveryId")==plan.recoveryId && stamp.text("candidateEpoch")==plan.candidateEpoch && stamp.text("origin")==plan.origin.wire)
            val facts=plan.continuity ?: throw ControlError("Unsupported")
            require(body.optString("boundDbUuid").takeIf {it.isNotEmpty()}==facts.bound && body.text("resetState")==facts.resetState && body.optString("resetTargetUuid").takeIf {it.isNotEmpty()}==facts.resetTarget)
            for(table in CampaignLedger.tables.filter {it!="control"})db.rawQuery("SELECT count(*) FROM $table",null).use {require(it.moveToFirst() && it.getLong(0)==0L)}
        }finally {db?.let {try{closeForTest?.invoke(it) ?: it.close()}catch(e:Exception){throw CandidateCloseFailure(e)}}}
        io.check()
    }
    fun stage(plan:RecoveryPlan):RecoveryCandidateArtifact {
        if(poisoned)throw ControlError("Fault")
        try {
            io.check();requireRecoveryUuid(processEpoch)
            require(plan.phase==RecoveryJournalPhase.ARCHIVED && journal.read()==plan)
            if(plan.origin!=RecoveryOrigin.CONTROL || plan.continuity==null)throw ControlError("Unsupported") // creation origin input awaits the frozen QA source port
            archive(plan);val file=io.file(plan.stageBasename)
            // A complete original stage is reused byte-for-byte; only an owned unpublished partial may be rebuilt.
            if(file.exists()) {
                try {
                    val prefix=file.inputStream().use {input ->ByteArray(16).let {bytes ->val n=input.read(bytes);bytes.copyOf(maxOf(0,n))}}
                    if(file.length()<100 || !prefix.contentEquals("SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)))throw UnpublishedIncomplete()
                    verify(file,plan)
                }catch(failure:UnpublishedIncomplete) {
                    io.step("candidate_before_unpublished_rebuild")
                    require(journal.read()==plan);archive(plan)
                    for(suffix in RecoveryFamilyPart.SUFFIXES) {
                        val owned=io.file(plan.stageBasename+suffix)
                        if(owned.exists()){require(owned.isFile);require(owned.delete())}
                    }
                    io.syncDirectory()
                }
            }
            if(!file.exists()) {
                io.step("candidate_before_create")
                var db:SQLiteDatabase?=null
                try {
                    db=SQLiteDatabase.openOrCreateDatabase(file.path,null,android.database.DatabaseErrorHandler { })
                    io.step("candidate_opened");db.disableWriteAheadLogging()
                    CampaignLedger.forRecoveryStage(db,processEpoch,{android.os.SystemClock.elapsedRealtime()},{System.currentTimeMillis()},{io.check();true},plan)
                    io.step("candidate_after_sql_commit")
                    db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)",null).use {if(it.moveToFirst())require(it.getLong(0)==0L)}
                    io.step("candidate_before_close")
                }finally {db?.let {try{closeForTest?.invoke(it) ?: it.close()}catch(e:Exception){throw CandidateCloseFailure(e)}}}
                io.step("candidate_after_close")
            }
            verify(file,plan)
            require(RecoveryFamilyPart.SUFFIXES.drop(1).none {io.file(plan.stageBasename+it).exists()})
            io.syncFile(file);io.syncDirectory();archive(plan)
            io.step("candidate_stage_durable")
            return RecoveryCandidateArtifact(plan.recoveryId,plan.candidateEpoch,plan.stageBasename,file.length(),hash(file))
        }catch(error:Exception){poisoned=true;throw error}
    }
    private class CandidateCloseFailure(cause:Exception):RuntimeException(cause)
    private class UnpublishedIncomplete:RuntimeException()
}
