package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.QuarantineManifest

/** Pre-publication preservation through the original storage owner's manifest API.
 * This primitive neither verifies a Dart source nor approves/publishes a ledger. */
internal class ControlRecoveryArchive(private val app:Context,private val owner:CampaignOwnerLock,
    private val io:ControlRecoveryIo,private val journal:ControlRecoveryJournal,private val published:()->CampaignLedger?) {
    private fun hash(file:java.io.File):String {
        val digest=java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use {input ->val buffer=ByteArray(65536);while(true){val size=input.read(buffer);if(size<0)break;digest.update(buffer,0,size)}}
        return digest.digest().joinToString(""){"%02x".format(it)}
    }
    private fun cold() {owner.storageProof().check();io.check();if(published()!=null)throw ControlError("CompletionUnavailable")}
    private fun checkManifest(manifest:QuarantineManifest,plan:RecoveryPlan) {
        require(manifest.operation==plan.archiveOperation && manifest.database==io.file("campaign_control_v1.db"))
        require(manifest.entries.size==plan.inventory.size)
        manifest.entries.zip(plan.inventory).forEach {(entry,part) ->
            require(entry.suffix==part.suffix && entry.present==part.present && entry.size==part.size && entry.sha256==part.sha256)
            require(entry.destination==io.file("campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}"))
        }
    }
    private fun completed(plan:RecoveryPlan) {
        cold()
        for(part in plan.inventory) {
            require(!io.file("campaign_control_v1.db${part.suffix}").exists())
            val target=io.file("campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}")
            if(part.present)require(target.isFile && target.length()==part.size && hash(target)==part.sha256)
            else require(!target.exists())
        }
    }
    fun preserve(plan:RecoveryPlan):RecoveryPlan {
        cold();require(journal.read()==plan)
        if(plan.origin!=RecoveryOrigin.CONTROL || plan.continuity==null)throw ControlError("Unsupported")
        require(plan.phase in setOf(RecoveryJournalPhase.PLANNED,RecoveryJournalPhase.ARCHIVED))
        require(!io.file(plan.stageBasename).exists())
        moveToArchive(plan)
        return plan.copy(phase=RecoveryJournalPhase.ARCHIVED).also {journal.commit(it);cold()}
    }
    /** LEGACY_EXCEPTION empty-original preservation without candidate staging: the
     * coordinator commits APPROVED only after this returns. Idempotent: an
     * already-completed archive for this operation is a no-op, so a crash
     * between preservation and the APPROVED commit retries cleanly. A family
     * with nothing present completes trivially (nothing to preserve). */
    fun preserveOriginals(plan:RecoveryPlan) {
        cold();require(journal.read()==plan)
        if(plan.origin!=RecoveryOrigin.LEGACY_EXCEPTION || plan.continuity!=null)throw ControlError("Unsupported")
        require(plan.phase==RecoveryJournalPhase.AWAITING_PENDING)
        moveToArchive(plan);cold()
    }
    /** True only when the originals are already gone and the archive for this
     * operation is complete — the post-preservation crash state. */
    internal fun preservationComplete(plan:RecoveryPlan):Boolean {
        cold()
        return try {completed(plan);true}catch(_:Exception){false}
    }
    /** True when the checked archive of this operation still holds exactly the planned original
     * family (bytes and manifest). Unlike [completed] it does not require the canonical name to be
     * absent: after D221 publication the canonical name is the gated candidate. */
    internal fun archiveIntact(plan:RecoveryPlan):Boolean {
        cold()
        return try {
            for(part in plan.inventory) {
                val target=io.file("campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}")
                if(part.present)require(target.isFile && target.length()==part.size && hash(target)==part.sha256) else require(!target.exists())
            }
            val manifests=NativeStorage.quarantineFiles(app,io.file("campaign_control_v1.db").path).inspectBeforeOpen()
            require(manifests.status in setOf("clean","clean_with_archive"))
            if(plan.inventory.any {it.present}) {
                val manifest=manifests.operations.single {it.operation==plan.archiveOperation}
                checkManifest(manifest,plan);require(manifest.phase=="complete")
            }
            true
        }catch(e:ControlError){throw e}catch(_:Exception){false}
    }
    /** The planned move already has a manifest for this operation (a crash after capture). */
    internal fun operationStarted(plan:RecoveryPlan):Boolean {
        cold()
        return NativeStorage.quarantineFiles(app,io.file("campaign_control_v1.db").path).inspectBeforeOpen().operations.any {it.operation==plan.archiveOperation}
    }
    private fun moveToArchive(plan:RecoveryPlan) {
        if(plan.inventory.none {it.present}) {completed(plan);return}
        require(!io.file(plan.stageBasename).exists())
        val facade=NativeStorage.quarantineFiles(app,io.file("campaign_control_v1.db").path)
        var inspected=facade.inspectBeforeOpen()
        if(inspected.status=="blocked_manifest")throw ControlError("Fault")
        val matching=inspected.operations.filter {it.operation==plan.archiveOperation}
        require(matching.size<=1)
        // Never resume another pending move just because it shares this directory.
        require(inspected.operations.none {it.operation!=plan.archiveOperation && it.file.exists()})
        if(matching.isEmpty()) {
            require(io.inventory()==plan.inventory)
            require(plan.inventory.any {it.present})
            val destinations=plan.inventory.map {io.file("campaign_control_v1.db${it.suffix}.corrupt.${plan.archiveOperation}")}
            val captured=facade.captureForOwner(plan.archiveOperation,destinations,owner.storageProof())
            checkManifest(captured,plan);cold();require(io.inventory()==plan.inventory)
            facade.persistForOwner(captured,owner.storageProof())
            io.step("archive_manifest_committed")
        }else checkManifest(matching.single(),plan)
        cold();facade.resumeForOwner(owner.storageProof());cold()
        inspected=facade.inspectBeforeOpen()
        require(inspected.status=="clean_with_archive")
        val manifest=inspected.operations.single {it.operation==plan.archiveOperation}
        checkManifest(manifest,plan);require(manifest.phase=="complete")
        completed(plan)
    }
}
