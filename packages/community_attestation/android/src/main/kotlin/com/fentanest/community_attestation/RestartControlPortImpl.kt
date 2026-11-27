package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.RecoveryFileIo
import com.fentanest.app_file_storage.RestartControlPort
import com.fentanest.app_file_storage.RestartEligibility
import com.fentanest.app_file_storage.RestartVerdict
import java.io.File

/** D274 R1: the native control owner's answer to OWNER's sharing-restart questions (I0-2). Every call runs inside the
 * [CampaignControl] monitor, the same object `get()` and `recover()` use (design §1.2.2-1). */
internal object RestartControlPortImpl : RestartControlPort {
    override fun eligibility(context:Context):RestartEligibility = CampaignControl.restartEligibility(context)
    override fun controlLineage(context:Context):List<String> = CampaignControl.restartControlLineage(context)
    override fun claimColdOwner(context:Context) = CampaignControl.claimColdOwner(context)

    /** The exact root names the native control writes (ControlRecoveryJournal/Archive/Candidate/Probe,
     * ControlPublishNames, QuarantineManifest + CheckedAtomicState). The same names OWNER's userRestart accepts. */
    private const val U="[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    private const val SIDE="(?:-wal|-shm|-journal)?"
    internal val lineageNames=listOf(
        Regex("campaign_control_v1\\.db$SIDE"),
        Regex("campaign_control_recovery_v1\\.json(?:\\.new|\\.bak)?"),
        Regex("campaign_control_v1\\.db$SIDE\\.corrupt\\.$U"),
        Regex("campaign_control[A-Za-z0-9_.:-]*\\.manifest\\.json[A-Za-z0-9_.:-]*"),
        Regex("campaign_control_v1\\.db\\.stage-$U$SIDE"),
        Regex("campaign_control_v1\\.db\\.publish-stage$SIDE"),
        Regex("campaign_control_v1\\.db\\.publish-(?:journal|journal\\.tmp|lock)"),
        Regex("campaign_control_probe-$U\\.db$SIDE"),
    )
    internal fun isLineageName(name:String)=lineageNames.any {it.matches(name)}
    /** `campaign_control*` names of the root, each a regular file with a known name; anything else throws. */
    internal fun lineage(app:Context):List<String> {
        val root=app.noBackupFilesDir.canonicalFile
        val files=root.listFiles() ?: throw java.io.IOException("native control directory unreadable")
        return files.filter {it.name.startsWith("campaign_control") || it.name == D370AliasReceipt.FILE_NAME}.map {f ->
            if(!isLineageName(f.name) && f.name != D370AliasReceipt.FILE_NAME)throw IllegalArgumentException("restart_lineage_unclassified")
            if(!f.isFile || f.canonicalFile!=f.absoluteFile)throw IllegalArgumentException("restart_lineage_not_file")
            "no_backup/${f.name}"
        }.sorted()
    }

    /** §1.2.2-3 (v4.3 F-3): the port's own work-copy folder. Only the port (inside the monitor) uses it, so every copy
     * left at the start of a port call belongs to a dead process. */
    internal fun cacheCopies(app:Context):RecoveryFileIo {
        val dir=File(app.cacheDir,"restart-probe")
        if(!dir.isDirectory && !dir.mkdirs())throw java.io.IOException("restart probe folder")
        val io=RecoveryFileIo.open(app,dir)
        for(name in dir.list() ?: throw java.io.IOException("restart probe folder unreadable"))
            if(name.startsWith("campaign_control_probe-"))io.removeOwned(File(io.root,name))
        return io
    }

    private fun ne(reason:String)=RestartEligibility(RestartVerdict.NOT_ELIGIBLE,reason,null,null)
    private fun unreadable(reason:String)=RestartEligibility.unreadable(reason)
    private fun verdict(v:RestartVerdict)=RestartEligibility(v,null,null,null)
    private fun inProgress(plan:RecoveryPlan)=RestartEligibility(RestartVerdict.NOT_ELIGIBLE,"recovery_in_progress",plan.phase.wire,plan.continuity?.bound)

    /** An open ordinary ledger: its own control row only, no copy (§1.2.2-2). */
    internal fun fromOpenLedger(ledger:CampaignLedger):RestartEligibility {
        val row=ledger.v2Read("control","1") ?: throw ControlError("Fault")
        return resetVerdict(row.text("resetState"),if(row.has("resetTargetUuid") && !row.isNull("resetTargetUuid"))row.text("resetTargetUuid") else null)
    }
    private fun resetVerdict(state:String,target:String?)=
        if(state=="InProgress" && target==null)verdict(RestartVerdict.RESET_WITHOUT_WORKFLOW) else ne("healthy")

    /** A gated recovery candidate is open (answer (b)): the retained journal, read only, decides. */
    internal fun fromRecoveryInstance(io:ControlRecoveryIo):RestartEligibility {
        val plan=try {ControlRecoveryJournal(io).read(promote=false)}catch(_:Exception){return unreadable("journal_unreadable")}
            ?: return unreadable("journal_unreadable")
        return if(plan.phase==RecoveryJournalPhase.APPROVED)ne("healthy") else inProgress(plan)
    }

    /** No instance in this process: the §1.2 table from the files, writes 0 to the family, journal, pin, plan, archive
     * and OWNER manifest. [archive] checks a retained plan's archive bytes (read only). */
    internal fun fromFiles(app:Context,io:ControlRecoveryIo,copies:RecoveryFileIo,archive:ControlRecoveryArchive):RestartEligibility {
        if(!com.fentanest.app_file_storage.TransferQuarantine.controlOpenAllowed(app))return ne("quarantine_unfinished")
        try {lineage(app)}catch(_:IllegalArgumentException){return unreadable("lineage_unclassified")}
        val retained=try {ControlRecoveryJournal(io).read(promote=false)}catch(_:Exception){return unreadable("journal_unreadable")}
        if(retained!=null && retained.phase!=RecoveryJournalPhase.APPROVED) {
            if(retained.origin!=RecoveryOrigin.CONTROL)return ne("legacy_adoption_in_progress")
            if(retained.continuity?.bound==null)return verdict(RestartVerdict.UNBOUND_DAMAGE)
            if(retained.phase!=RecoveryJournalPhase.PLANNED && !archive.archiveIntact(retained))return ne("archive_or_candidate_mismatch")
            // Before the first open of the candidate its bytes are the pinned stage bytes (a file hash, no open).
            if(retained.phase==RecoveryJournalPhase.AWAITING_SOURCE) {
                val target=io.file(ControlPublishNames.TARGET)
                if(!target.isFile || sha256(target)!=retained.publication?.stageSha256)return ne("archive_or_candidate_mismatch")
            }
            return inProgress(retained)
        }
        // D274-R1-BLANKS D: the control archive mover's directory, without an in-progress plan of ours.
        when(ControlFamilyVerdict.quarantineStatus(app)) {
            "clean","clean_with_archive"->Unit
            // The same physical fact as the probe's main_absent_with_sidecars (no main, only its sidecars).
            "blocked_orphan_sidecars"->return verdict(if(retained!=null)RestartVerdict.DAMAGED_AFTER_RECOVERY else RestartVerdict.CONTROL_ROW_UNREADABLE)
            // An archive move nobody owns (only a plan's observe resumes one): our defect, never "wait".
            "needs_recovery","needs_manifest_recovery"->return ne("archive_orphan")
            "blocked_manifest"->return unreadable("quarantine_manifest_invalid")
            else->return unreadable("probe_unexpected")
        }
        val probe=try {ControlRecoveryProbe(io,copies).inspect()}
            catch(_:ProbeOriginalChanged){return unreadable("probe_changed_while_reading")}
            catch(_:Exception){return unreadable("probe_unexpected")}
        val approved=retained!=null
        return when(probe.kind) {
            RecoveryProbeKind.FAULT->when {
                probe.reason==RecoveryReason.UNSUPPORTED_SCHEMA->ne("unsupported_schema")
                probe.readFailure==ProbeReadFailure.ROW_INVALID || probe.readFailure==ProbeReadFailure.MAIN_ABSENT_WITH_SIDECARS->
                    verdict(if(approved)RestartVerdict.DAMAGED_AFTER_RECOVERY else RestartVerdict.CONTROL_ROW_UNREADABLE)
                probe.readFailure==ProbeReadFailure.IO_FAILED->unreadable("probe_io_failed")
                probe.readFailure==ProbeReadFailure.CHANGED_WHILE_READING->unreadable("probe_changed_while_reading")
                else->unreadable("probe_unexpected")
            }
            RecoveryProbeKind.CONTROL_ONLY->when {
                approved->verdict(RestartVerdict.DAMAGED_AFTER_RECOVERY)
                probe.continuity?.bound==null->verdict(RestartVerdict.UNBOUND_DAMAGE)
                // Answer (a)①: observe plans a CONTROL recovery on the next open; no journal phase exists yet.
                else->ne("recovery_pending")
            }
            RecoveryProbeKind.NEEDS_SOURCE->when {
                probe.inventory.any {it.present}->when {
                    approved->verdict(RestartVerdict.DAMAGED_AFTER_RECOVERY)
                    // This restart's interrupted genesis: the next get() completes it.
                    ControlFamilyVerdict.restartGenesisResumable(app,ControlRecoveryOriginAudit(io).load()!=null) {probe}->ne("healthy")
                    else->ne("legacy_adoption_in_progress")
                }
                // A finished D228 adoption opens a new ledger next; a finished control recovery without its
                // candidate is the candidate mismatch get() refuses.
                approved->if(retained!!.origin==RecoveryOrigin.CONTROL)ne("archive_or_candidate_mismatch") else ne("healthy")
                else->{
                    val stored=ControlRecoveryOriginAudit(io).load()
                    val audit=stored?.audit ?: ControlRecoveryInventory(app,io,probe).capture()
                    // ③ (family, journal absent; history present): adoption always refuses on the history, so
                    // "adoption in progress" is not a fact (D274-R1-BLANKS A, user decision D320: not a target).
                    if(ControlFamilyVerdict.freshGenesis(app,io,audit,stored!=null))ne("healthy") else ne("control_family_lost")
                }
            }
            RecoveryProbeKind.HEALTHY->{
                val legacyRow=ControlRecoveryOriginAudit(io).load()?.legacyRow ?: probe.legacyRow
                if(!approved && legacyRow=="v275_never_bound")ne("legacy_adoption_in_progress")
                else {
                    val facts=probe.continuity ?: return unreadable("probe_unexpected")
                    resetVerdict(facts.resetState,facts.resetTarget)
                }
            }
        }
    }
    private fun sha256(file:File):String {
        val md=java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use {input ->val buffer=ByteArray(65536);while(true){val n=input.read(buffer);if(n<0)break;md.update(buffer,0,n)}}
        return md.digest().joinToString("") {"%02x".format(it)}
    }
}
