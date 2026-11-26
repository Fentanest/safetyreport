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
internal class ControlRecoveryIo(private val app:Context,directory:File,private val proof:()->Unit) {
    val root=directory.canonicalFile
    internal val recovery=RecoveryFileIo.open(app,root)
    internal var cutForTest:((String)->Unit)?=null
    fun check(){proof();require(root.isDirectory)}
    /** TORN-WRITES: the staging root of this root's atomic writes — ONE dedicated real sub-folder directly under this
     * root (same file system, so the move is a plain rename; a single folder name in the flat namespace, not a
     * `campaign_control*` name). Only [ControlRecoveryOriginAudit.store] uses it, under its process-wide lock. */
    fun atomicStaging():RecoveryFileIo {
        check()
        // The storage owner opens (and creates) the folder: link, escape and non-direct names are refused there.
        return recovery.ownedSubfolder(STAGING)
    }
    companion object {
        /** The atomic-write staging folder name under the native root (TORN-WRITES). */
        const val STAGING="control-recovery-tmp"
        internal val originMetadataLock = Any()
    }
    fun file(name:String):File {
        check();require(name.matches(Regex("[A-Za-z0-9_.-]{1,160}")) && name!="." && name!="..")
        return File(root,name).also {require(it.canonicalFile==it.absoluteFile && it.parentFile==root)}
    }
    fun step(point:String){check();cutForTest?.invoke(point);check()}
    fun read(file:File):ByteArray {check();require(file==this.file(file.name));require(file.isFile && file.length() in 1..16384);return file.readBytes().also {check()}}
    fun readNativeRecoveryMetadata(name: String): ByteArray? {
        check()
        require(name in setOf(ORIGIN_PIN, D370AliasReceipt.FILE_NAME))
        require(root == app.noBackupFilesDir.canonicalFile)
        val source = com.fentanest.app_file_storage.RecoveryReadStorage(app)
        val bytes = source.bytes(com.fentanest.app_file_storage.RecoveryReadStorage.Root.NO_BACKUP,
            name, 16384)
        check()
        return bytes
    }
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
    private fun sameOperation(a:RecoveryPlan,b:RecoveryPlan):Boolean = a.recoveryId==b.recoveryId && a.candidateEpoch==b.candidateEpoch && a.stageBasename==b.stageBasename && a.archiveOperation==b.archiveOperation && a.inventory==b.inventory && a.continuity==b.continuity
    /** TORN-WRITES: a `.new` that is an uncommitted write (empty, or a strict prefix — [ControlRecoveryJson.isTruncatedPrefix])
     * is removed here under the owner proof, then the directory is synced. A `.new` is never authoritative (a base wins;
     * a `.new` alone exists only when the first PLANNED commit stopped before its rename, after which nothing touched
     * the original family). Removed, not ignored: the native history capture parses every journal name and would pin
     * a torn `.new` as malformed for good. A complete `.new` in an unknown format is left alone (read() still faults).
     * Runs before any capture (get() and observe call it first). */
    fun discardUncommitted()=synchronized(journalLock) {
        io.check()
        val f=fresh
        if(!f.exists())return@synchronized
        if(java.nio.file.Files.isSymbolicLink(f.toPath()) || !f.isFile)throw ControlError("Fault")
        if(f.length()>16384)return@synchronized // longer than any plan: not a prefix of ours (read() faults)
        if(!ControlRecoveryJson.isTruncatedPrefix(f.readBytes()))return@synchronized
        io.recovery.removeOwned(f);io.syncDirectory()
    }
    fun read():RecoveryPlan? = synchronized(journalLock) {readLocked()}
    private fun readLocked():RecoveryPlan? {
        io.check()
        if(io.file("campaign_control_recovery_v1.json.bak").exists())throw ControlError("Fault")
        discardUncommitted()
        if(base.exists()) {
            val plan=decode(base)
            if(fresh.exists() && !sameOperation(plan,decode(fresh)))throw ControlError("Fault")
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
    /** One lock for every journal reader/writer of this process (get() and observe hold different monitors), so a
     * read's discard of an uncommitted `.new` never meets a commit that is writing it. */
    companion object {private val journalLock=Any()}
    fun commit(plan:RecoveryPlan)=synchronized(journalLock) {
        io.check();val previous=read()
        if(previous!=null && (!sameOperation(previous,plan) || plan.phase.ordinal<previous.phase.ordinal || (previous.origin!=RecoveryOrigin.NONE && previous.origin!=plan.origin) || (previous.approvalNonce!=null && previous.approvalNonce!=plan.approvalNonce)))throw ControlError("Fault")
        if(previous==null && plan.phase!=RecoveryJournalPhase.PLANNED)throw ControlError("Fault")
        val bytes=plan.json().toString().toByteArray(Charsets.UTF_8)
        RecoveryPlan.parse(ControlRecoveryJson.objectFrom(bytes))
        io.writeSynced(fresh,bytes);io.replaceJournal(fresh,base)
        if(decode(base)!=plan)throw ControlError("Fault")
    }
}
