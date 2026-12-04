package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import com.fentanest.app_file_storage.ControlPublishAuthorization
import com.fentanest.app_file_storage.FilePublishPhaseWriter
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.PublishEntry
import com.fentanest.app_file_storage.PublishOutcome
import com.fentanest.app_file_storage.PublishOwnerProofs
import com.fentanest.app_file_storage.PublishProgramRef
import com.fentanest.app_file_storage.PublishSyscalls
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
    private fun journalMode(db: SQLiteDatabase, mode: String) {
        db.rawQuery("PRAGMA journal_mode=$mode", null).use {
            require(it.moveToFirst() && it.getString(0).equals(mode, ignoreCase = true))
        }
    }
    private fun openStage(file: File, flags: Int, mode: String): SQLiteDatabase {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) throw ControlError("UnsupportedProcess")
        // An implicit compatibility WAL open can rewrite the main header and
        // leave WAL/SHM at a cut before the caller can set a rollback mode.
        val params = SQLiteDatabase.OpenParams.Builder()
            .setOpenFlags(SQLiteDatabase.OPEN_READWRITE or flags)
            .setJournalMode(mode)
            .setErrorHandler { }
            .build()
        return SQLiteDatabase.openDatabase(file, params)
    }
    private fun close(db: SQLiteDatabase?) {
        if (db == null) return
        try {
            closeForTest?.invoke(db) ?: db.close()
        } catch (error: Exception) {
            throw CandidateCloseFailure(error)
        }
    }
    private fun requireNoWal(file: File) {
        for (suffix in listOf("-wal", "-shm")) {
            require(io.recovery.singleLinkIdentity(io.file(file.name + suffix)) == null)
        }
    }

    /** A prior Android TRUNCATE commit can leave an empty journal on a verified,
     * unpublished stage. SQLite retires the journal under its own DB lock. */
    private fun retireEmptyRollbackJournal(
        file: File,
        plan: RecoveryPlan,
        mainIdentity: PublishSyscalls.Identity,
        rollback: File,
        rollbackIdentity: PublishSyscalls.Identity,
    ) {
        require(journal.read() == plan && publicationJournal() == null)
        archive(plan)
        requireNoWal(file)
        require(io.recovery.singleLinkIdentity(file) == mainIdentity)
        require(io.recovery.singleLinkIdentity(rollback, expectedSize = 0L) == rollbackIdentity)
        val before = hash(file)
        var db: SQLiteDatabase? = null
        try {
            db = openStage(file, SQLiteDatabase.NO_LOCALIZED_COLLATORS, "TRUNCATE")
            journalMode(db, "TRUNCATE")
            journalMode(db, "DELETE")
        } finally {
            close(db)
        }
        io.check()
        require(io.recovery.singleLinkIdentity(file) == mainIdentity && hash(file) == before)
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
        }finally {close(db)}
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
            val mainIdentity = io.recovery.singleLinkIdentity(file)
            val rollback = io.file(plan.stageBasename + "-journal")
            val rollbackIdentity = io.recovery.singleLinkIdentity(rollback)
            requireNoWal(file)
            require(mainIdentity != null || rollbackIdentity == null)
            // A complete original stage is reused byte-for-byte; only an owned unpublished partial may be rebuilt.
            if(mainIdentity != null) {
                try {
                    val prefix=file.inputStream().use {input ->ByteArray(20).let {bytes ->val n=input.read(bytes);bytes.copyOf(maxOf(0,n))}}
                    if(file.length()<100 || !prefix.copyOf(16).contentEquals("SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)))throw UnpublishedIncomplete()
                    if (rollbackIdentity != null) {
                        // Both SQLite file-format versions must be rollback-mode
                        // before we open a stage with an old rollback journal.
                        require(prefix.size == 20 && prefix[18] == 1.toByte() && prefix[19] == 1.toByte())
                    }
                    verify(file,plan)
                }catch(failure:UnpublishedIncomplete) {
                    io.step("candidate_before_unpublished_rebuild")
                    require(journal.read()==plan);archive(plan)
                    // WAL and SHM were refused above. Keep the partial main
                    // in place until the rollback journal removal is durable.
                    if (rollbackIdentity != null) {
                        io.recovery.removeOwned(rollback)
                        io.syncDirectory()
                    }
                    io.recovery.removeOwned(file)
                    io.syncDirectory()
                }
                if (file.exists() && rollbackIdentity != null) {
                    retireEmptyRollbackJournal(file, plan, mainIdentity, rollback, rollbackIdentity)
                }
            }
            if(!file.exists()) {
                io.step("candidate_before_create")
                var db:SQLiteDatabase?=null
                try {
                    db = openStage(file, SQLiteDatabase.CREATE_IF_NECESSARY, "DELETE")
                    io.step("candidate_opened")
                    journalMode(db, "DELETE")
                    CampaignLedger.forRecoveryStage(db,processEpoch,{android.os.SystemClock.elapsedRealtime()},{System.currentTimeMillis()},{io.check();true},plan)
                    io.step("candidate_after_sql_commit")
                    db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)",null).use {if(it.moveToFirst())require(it.getLong(0)==0L)}
                    io.step("candidate_before_close")
                }finally {close(db)}
                io.step("candidate_after_close")
            }
            require(RecoveryFamilyPart.SUFFIXES.drop(1).all {
                io.recovery.singleLinkIdentity(io.file(plan.stageBasename + it)) == null
            })
            verify(file,plan)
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
