package com.fentanest.community_attestation

import android.content.Context
import android.system.Os
import android.system.OsConstants
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.RecoveryFileIo
import com.fentanest.app_file_storage.SplitSyncPoints
import java.io.File
import java.security.MessageDigest

/** Limited to the fixed native control namespace; no public path or file-management ABI. */
internal class ControlRecoveryIo(app:Context,directory:File,private val proof:()->Unit) {
    val root=directory.canonicalFile
    internal val recovery=RecoveryFileIo.open(app,root)
    internal var cutForTest:((String)->Unit)?=null
    companion object {
        /** Null in production. A separate host process arms it to halt at a named durable step
         * (D221 plan v2 §7.2); it observes the step and never changes a recovery decision. */
        @Volatile internal var processCutForTest:((String)->Unit)?=null
    }
    fun check(){proof();require(root.isDirectory)}
    fun file(name:String):File {
        check();require(name.matches(Regex("[A-Za-z0-9_.-]{1,160}")) && name!="." && name!="..")
        return File(root,name).also {require(it.canonicalFile==it.absoluteFile && it.parentFile==root)}
    }
    fun step(point:String){check();cutForTest?.invoke(point);processCutForTest?.invoke(point);check()}
    fun read(file:File):ByteArray {check();require(file==this.file(file.name));require(file.isFile && file.length() in 1..16384);return file.readBytes().also {check()}}
    fun writeSynced(file:File,bytes:ByteArray) {
        check();require(file==this.file(file.name));require(bytes.size in 1..16384)
        recovery.writeSplitSynced(file,bytes,bytes.size/2,::step,SplitSyncPoints("journal_half_write","journal_before_file_fsync","journal_after_file_fsync","journal_after_close"))
    }
    fun syncFile(file:File){check();require(file==this.file(file.name));recovery.syncFd(file);step("file_fsync")}
    fun syncDirectory() {
        check();step("directory_before_fsync")
        val host=NativeStorage.systemCallsForTest
        if(host!=null)host.syncDirectory(root) else {
            val fd=Os.open(root.path,OsConstants.O_RDONLY,0)
            try{require(OsConstants.S_ISDIR(Os.fstat(fd).st_mode));Os.fsync(fd)}finally{Os.close(fd)}
        }
        step("directory_after_fsync")
    }
    /** Only the owned recovery metadata is replaceable. Candidate publish deliberately has no fallback here. */
    fun replaceJournal(from:File,to:File) {
        check();require(from==file("campaign_control_recovery_v1.json.new") && to==file("campaign_control_recovery_v1.json"))
        step("journal_before_rename");val host=NativeStorage.systemCallsForTest
        if(host!=null)host.rename(from,to) else Os.rename(from.path,to.path)
        step("journal_after_rename");syncDirectory();check()
    }
    fun inventory():List<RecoveryFamilyPart> = RecoveryFamilyPart.SUFFIXES.map {suffix ->
        val file=file("campaign_control_v1.db$suffix")
        if(!file.exists())RecoveryFamilyPart(suffix,false,null,null) else {
            require(file.isFile);val before=file.length();val md=MessageDigest.getInstance("SHA-256")
            file.inputStream().use {input ->val chunk=ByteArray(65536);while(true){val n=input.read(chunk);if(n<0)break;md.update(chunk,0,n)}}
            check();require(file.length()==before)
            RecoveryFamilyPart(suffix,true,before,md.digest().joinToString(""){"%02x".format(it)})
        }
    }
}
/** Journal phases are durable facts, never a proof that the current source remains verified. */
internal class ControlRecoveryJournal(private val io:ControlRecoveryIo) {
    private val base get()=io.file("campaign_control_recovery_v1.json")
    private val fresh get()=io.file("campaign_control_recovery_v1.json.new")
    private fun decode(file:File):RecoveryPlan=try {RecoveryPlan.parse(ControlRecoveryJson.objectFrom(io.read(file)))}catch(_:Exception){throw ControlError("Fault")}
    private fun sameOperation(a:RecoveryPlan,b:RecoveryPlan):Boolean = a.format==b.format && a.recoveryId==b.recoveryId && a.candidateEpoch==b.candidateEpoch && a.stageBasename==b.stageBasename && a.archiveOperation==b.archiveOperation && a.inventory==b.inventory && a.continuity==b.continuity
    /** Pinned once, never replaced (CORRECTION-45 Q-a/Q-b): a later commit keeps the recorded value. */
    private fun pinnedKept(previous:RecoveryPlan,plan:RecoveryPlan):Boolean =
        (previous.publication==null || previous.publication==plan.publication) && (previous.controlProgram==null || previous.controlProgram==plan.controlProgram) &&
        (previous.candidateHash==null || previous.candidateHash==plan.candidateHash)
    fun read():RecoveryPlan? {
        io.check()
        if(io.file("campaign_control_recovery_v1.json.bak").exists())throw ControlError("Fault")
        if(base.exists()) {
            val plan=decode(base)
            if(fresh.exists()) {
                val next=decode(fresh)
                // A crash inside migrateControlPlanToFormat2 leaves exactly the format-2 form of the base.
                val upgrade=plan.format==1 && next==plan.copy(format=2,stageBasename=RecoveryPlan.PUBLISH_STAGE)
                if(!sameOperation(plan,next) && !upgrade)throw ControlError("Fault")
            }
            return plan // a complete .new never supersedes an authoritative base, especially approval
        }
        if(!fresh.exists())return null
        val plan=decode(fresh)
        if(plan.phase!=RecoveryJournalPhase.PLANNED || plan.candidateHash!=null || plan.approvalNonce!=null || io.inventory()!=plan.inventory || io.file(plan.stageBasename).exists())throw ControlError("Fault")
        if(plan.inventory.any {io.file("campaign_control_v1.db${it.suffix}.corrupt.${plan.archiveOperation}").exists()})throw ControlError("Fault")
        // Sole allowed new-only recovery: original set untouched, no stage/archive publication.
        io.syncFile(fresh);io.replaceJournal(fresh,base)
        return decode(base).also {if(it!=plan)throw ControlError("Fault")}
    }
    /** A format-1 control-only plan (only unreleased builds wrote one) is still at planned with
     * nothing moved or staged: it continues as the same operation under format 2 (fixed OWNER
     * stage name). Any other format-1 control-only plan is not resumable. */
    fun migrateControlPlanToFormat2(old:RecoveryPlan):RecoveryPlan {
        io.check();require(read()==old)
        if(old.format!=1 || old.origin!=RecoveryOrigin.CONTROL || old.phase!=RecoveryJournalPhase.PLANNED || old.candidateHash!=null || old.approvalNonce!=null)throw ControlError("Fault")
        if(io.file(old.stageBasename).exists() || ControlPublishNames.ALL.any {io.file(it).exists()})throw ControlError("Fault")
        if(old.inventory.any {io.file("campaign_control_v1.db${it.suffix}.corrupt.${old.archiveOperation}").exists()})throw ControlError("Fault")
        val upgraded=old.copy(format=2,stageBasename=RecoveryPlan.PUBLISH_STAGE)
        val bytes=upgraded.json().toString().toByteArray(Charsets.UTF_8)
        io.writeSynced(fresh,bytes);io.replaceJournal(fresh,base)
        if(decode(base)!=upgraded)throw ControlError("Fault")
        return upgraded
    }
    fun commit(plan:RecoveryPlan) {
        io.check();val previous=read()
        if(previous!=null && (!sameOperation(previous,plan) || !pinnedKept(previous,plan) || plan.phase.ordinal<previous.phase.ordinal || (previous.origin!=RecoveryOrigin.NONE && previous.origin!=plan.origin) || (previous.approvalNonce!=null && previous.approvalNonce!=plan.approvalNonce)))throw ControlError("Fault")
        if(previous==null && plan.phase!=RecoveryJournalPhase.PLANNED)throw ControlError("Fault")
        val bytes=plan.json().toString().toByteArray(Charsets.UTF_8)
        RecoveryPlan.parse(ControlRecoveryJson.objectFrom(bytes))
        io.writeSynced(fresh,bytes);io.replaceJournal(fresh,base)
        if(decode(base)!=plan)throw ControlError("Fault")
    }
}
