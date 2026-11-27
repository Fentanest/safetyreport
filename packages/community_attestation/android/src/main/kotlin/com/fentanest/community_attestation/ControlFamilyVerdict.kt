package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.TransferQuarantine
import java.io.File

/** Native control-family judgments shared by every entry point (CampaignControl.get(), recoverControl observe and the
 * read-only restart verdict port — D274 v4 Q1, §1.2.2-6, §2.5). One rule, so two entry points never answer differently. */
internal object ControlFamilyVerdict {
    /** The original storage owner's quarantine directory verdict (OWNER `QuarantineManifest` statuses). */
    fun quarantineStatus(app:Context):String =
        NativeStorage.quarantineFiles(app,File(app.noBackupFilesDir.canonicalFile,"campaign_control_v1.db").path).inspectBeforeOpen().status
    /** Anything but clean (an interrupted or invalid manifest, an archive without its manifest) is a disputed directory
     * that nobody may probe, pin or open. */
    fun quarantineClean(app:Context):Boolean = quarantineStatus(app) in setOf("clean","clean_with_archive")

    /** D274 V4-3 and K1 Q5: while the user's sharing restart is confirmed but not applied (or its record cannot be
     * read), or an OWNER userRestart move is unfinished, the native control does not open. OWNER answers both; native
     * never reads their formats. The caller refuses with the non-sticky `StorageWait`. */
    fun openRefused(app:Context):Boolean =
        TransferQuarantine.restartRequestPending(app) || !TransferQuarantine.controlOpenAllowed(app)

    /** Root names that claim native control history (journal, archive, stage, manifest, publication). Transient probe
     * copies and the owner lock are not history. */
    fun historyNamePresent(app:Context):Boolean {
        val names=try {app.noBackupFilesDir.list() ?: throw java.io.IOException("native inventory unavailable")}catch(_:SecurityException){throw ControlError("Fault")}
        return names.any {it.startsWith("campaign_control_recovery_v1.json") || it.contains(".stage-") || it.contains(".corrupt.") ||
            it.contains(".manifest.json") || it in ControlPublishNames.ALL || it.startsWith(ControlPublishNames.STAGE) || it == D370AliasReceipt.FILE_NAME}
    }
    private fun allAbsent(audit:NativeRecoveryAudit):Boolean {
        val sources=audit.json().getJSONObject("sources")
        return sources.keys().asSequence().all {sources.getString(it)=="absent"}
    }

    /** §2.5 `freshGenesisAllowed`, the same for get(), observe and the port. [audit] is the stored pin's audit, or the
     * capture taken now when no pin is stored ([pinStored] false). The completed user restart counts only while no pin
     * is stored: the restart moved the pin, and the first genesis open writes a new one, so a later loss of the family
     * meets a pin with history and is never a second new install. */
    fun freshGenesis(app:Context,io:ControlRecoveryIo,audit:NativeRecoveryAudit,pinStored:Boolean):Boolean {
        if(io.inventory().any {it.present} || historyNamePresent(app))return false
        if(allAbsent(audit))return true
        return !pinStored && TransferQuarantine.completeUserRestart(app)
    }
    /** True only when [freshGenesis] holds through the completed-restart branch (history present). observe does not
     * store such a capture as the pin: get()'s genesis open writes the pin after the new family is durable. */
    fun freshByUserRestart(app:Context,io:ControlRecoveryIo,audit:NativeRecoveryAudit,pinStored:Boolean):Boolean =
        !allAbsent(audit) && freshGenesis(app,io,audit,pinStored)

    /** The family shapes a genesis killed between its writes leaves. `android_metadata_only_business_tables_zero` is
     * measured at every write of the actual genesis (`RestartGenesisCutShapesTest`: open, synchronous, each CREATE
     * TABLE, the control write; from the commit on the family is HEALTHY). `zero_bytes` (the file created, nothing
     * written) and `literal_catalog_tables_zero` (WAL header page, no table) lie inside openOrCreateDatabase where no
     * seam exists: they are CONSTRUCTED shapes, and the genesis run again on each reaches the uninterrupted end state
     * (`constructedPreCommitShapesRerunToTheUninterruptedGenesis`). Nothing else is in this list. */
    val INTERRUPTED_GENESIS_SHAPES=setOf("android_metadata_only_business_tables_zero","zero_bytes","literal_catalog_tables_zero")
    /** D274-R1-BLANKS C (v2): "this restart's interrupted genesis" — the genesis continues in place instead of a NONE
     * plan. All must hold: no pin stored, no other lineage name, a completed restart whose genesis record is `started`,
     * an interrupted-genesis shape. The OWNER record is asked only after the cheap facts, so an ordinary phone never
     * reaches it; the probe (a work copy, the original is never opened) runs last. */
    fun restartGenesisResumable(app:Context,pinStored:Boolean,probe:()->RecoveryProbeResult):Boolean =
        !pinStored && !historyNamePresent(app) && TransferQuarantine.completeUserRestart(app) && RestartGenesisMarks.started(app) &&
            probe().let {it.kind==RecoveryProbeKind.NEEDS_SOURCE && it.emptyShape in INTERRUPTED_GENESIS_SHAPES}
}
