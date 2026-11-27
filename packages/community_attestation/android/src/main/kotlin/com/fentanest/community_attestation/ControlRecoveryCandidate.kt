package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.ControlPublishAuthorization
import com.fentanest.app_file_storage.FilePublishPhaseWriter
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.PublishEntry
import com.fentanest.app_file_storage.PublishOutcome
import com.fentanest.app_file_storage.PublishOwnerProofs
import com.fentanest.app_file_storage.PublishProgramRef
import com.fentanest.app_file_storage.publishNoReplace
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
            // A publication of THIS operation has begun: the stage now belongs to the publish
            // journal (re-entry goes through publish), never to a rebuild here.
            publicationJournal()?.let {if(it.op==plan.archiveOperation)throw ControlError("Fault")}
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
                        if(owned.exists())io.recovery.removeOwned(owned)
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
    /** The same writer syscalls OWNER's own product publication uses (`effectivePublishSyscalls`). */
    private fun writer()=io.file(ControlPublishNames.JOURNAL).let {f ->NativeStorage.publishSyscallsForTest?.let {FilePublishPhaseWriter(f,it)} ?: FilePublishPhaseWriter(f)}
    private fun publicationJournal()=try {writer().read()}catch(_:Exception){throw ControlError("Fault")}
    /** Publication-journal entry epoch for a new publication: allocated once by the native
     * coordinator under the held owner lock before PLANNED and pinned in the recovery journal
     * (CORRECTION-45 Q-b). Independent of candidateEpoch; a retry reuses the pinned value. */
    fun nextEntryEpoch():Long {io.check();return (publicationJournal()?.epoch ?: 0L).let {if(it==Long.MAX_VALUE)throw ControlError("Fault") else it+1}}
    /** No-clobber publication of the complete stage through OWNER's primitive. The authorization
     * is projected only from the held plan's pinned publication; re-entry repeats the same entry. */
    fun publish(app:Context,plan:RecoveryPlan,owner:CampaignOwnerLock) {
        if(poisoned)throw ControlError("Fault")
        try {
            io.check()
            require(plan.origin==RecoveryOrigin.CONTROL && plan.phase==RecoveryJournalPhase.CANDIDATE && journal.read()==plan)
            val pinned=plan.publication ?: throw ControlError("Fault")
            val ref=PublishProgramRef(plan.recoveryId,pinned.sourceCheckId,plan.candidateEpoch)
            val target=io.file(ControlPublishNames.TARGET)
            val entry=PublishEntry(op=plan.archiveOperation,stage=io.file(plan.stageBasename).path,target=target.path,expectedHash=pinned.stageSha256,epoch=pinned.entryEpoch,strategy=com.fentanest.app_file_storage.CONTROL_PUBLISH_STRATEGY,programRef=ref)
            val authorization=object:ControlPublishAuthorization {
                override val programRef=ref
                override val operationId=plan.archiveOperation
                override val publicationEpoch=pinned.entryEpoch
                override val stageSha256=pinned.stageSha256
            }
            val proof=PublishOwnerProofs.forControl(app,owner.storageProof(),authorization)
            val outcome=NativeStorage.publishNoReplace(app,entry,writer(),proof) {point ->io.step("publish_$point")}
            if(outcome!=PublishOutcome.Published)throw PublicationRefused((outcome as PublishOutcome.Refused).code)
            checkPublished(plan)
        }catch(error:Exception){poisoned=true;throw error}
    }
    /** The canonical name holds this operation's gated candidate (stamp, epoch, origin, gate not
     * opened) and no stage alias remains. Bytes are compared only before first use. */
    fun checkPublished(plan:RecoveryPlan,bytesUnused:Boolean=true) {
        io.check()
        val target=io.file(ControlPublishNames.TARGET)
        require(target.isFile && !io.file(plan.stageBasename).exists())
        if(bytesUnused)require(hash(target)==plan.publication!!.stageSha256)
        var db:SQLiteDatabase?=null
        try {
            db=SQLiteDatabase.openDatabase(target.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {require(it.moveToFirst());ControlRecoveryJson.objectFrom(it.getString(0).toByteArray(Charsets.UTF_8))}
            val stamp=body.getJSONObject("recoveryCandidate")
            require(body.text("ledgerEpoch")==plan.candidateEpoch && stamp.text("recoveryId")==plan.recoveryId && stamp.text("candidateEpoch")==plan.candidateEpoch && stamp.text("origin")==plan.origin.wire)
            require(body.text("recoveryGatePhase")!="approved" || plan.phase==RecoveryJournalPhase.APPROVING || plan.phase==RecoveryJournalPhase.APPROVED)
        }finally {db?.close()}
        io.check()
    }
    internal class PublicationRefused(val code:String):RuntimeException(code)
    private class CandidateCloseFailure(cause:Exception):RuntimeException(cause)
    private class UnpublishedIncomplete:RuntimeException()
}
