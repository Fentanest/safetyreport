package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.RecoveryFileIo
import com.fentanest.app_file_storage.RestartControlPort
import com.fentanest.app_file_storage.RestartEligibility
import com.fentanest.app_file_storage.RestartVerdict
import com.fentanest.app_file_storage.SharedHistoryCandidate
import com.fentanest.app_file_storage.SharedHistoryControlRead
import com.fentanest.app_file_storage.TransferQuarantine
import java.io.File

/** D274 R1: the native control owner's answer to OWNER's sharing-restart questions (I0-2). Every call runs inside the
 * [CampaignControl] monitor, the same object `get()` and `recover()` use (design §1.2.2-1). */
internal object RestartControlPortImpl : RestartControlPort {
    override fun eligibility(context:Context):RestartEligibility = CampaignControl.restartEligibility(context)
    override fun controlLineage(context:Context):List<String> = CampaignControl.restartControlLineage(context)
    override fun claimColdOwner(context:Context) = CampaignControl.claimColdOwner(context)
    override fun sharedFamilyForRestart(): List<String> = transferFamilyPaths.toList()
    override fun <T> withSharedHistoryRead(
        context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
    ): T = CampaignControl.withSharedHistoryRead(context, coldEngine, read)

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
        val io=RecoveryFileIo.openCacheSubdir(app,"restart-probe")
        for(name in io.root.list() ?: throw java.io.IOException("restart probe folder unreadable"))
            if(name.startsWith("campaign_control_probe-"))io.removeOwned(File(io.root,name))
        return io
    }

    private fun ne(reason:String)=RestartEligibility(RestartVerdict.NOT_ELIGIBLE,reason,null,null)
    private fun unreadable(reason:String)=RestartEligibility.unreadable(reason)
    private fun verdict(v:RestartVerdict)=RestartEligibility(v,null,null,null)
    private fun inProgress(plan:RecoveryPlan)=RestartEligibility(RestartVerdict.NOT_ELIGIBLE,"recovery_in_progress",plan.phase.wire,plan.continuity?.bound)

    /** An open ordinary ledger: its own control row only, no copy (§1.2.2-2). */
    internal fun fromOpenLedger(
        app: Context,
        io: ControlRecoveryIo,
        ledger: CampaignLedger,
        sharedHistory: ((SharedHistoryCandidate) -> Unit)? = null,
    ): RestartEligibility {
        val row = ledger.v2Read("control", "1") ?: throw ControlError("Fault")
        val resetState = row.text("resetState")
        val resetTarget = if (row.has("resetTargetUuid") && !row.isNull("resetTargetUuid")) row.text("resetTargetUuid") else null
        val result = resetVerdict(resetState, resetTarget)
        if (result == ne("healthy") && sharedHistory != null) {
            val boundDbUuid = if (row.has("boundDbUuid") && !row.isNull("boundDbUuid")) row.text("boundDbUuid") else null
            sharedHistory.invoke(
                inspectUnboundFresh(
                    app = app,
                    io = io,
                    controlPresent = true,
                    boundDbUuid = boundDbUuid,
                    resetState = resetState,
                    resetTargetUuid = resetTarget,
                ),
            )
        }
        return result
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
    internal fun fromFiles(
        app:Context, io:ControlRecoveryIo, copies:RecoveryFileIo, archive:ControlRecoveryArchive,
        sharedHistory: ((SharedHistoryCandidate) -> Unit)? = null,
    ):RestartEligibility {
        if(!com.fentanest.app_file_storage.TransferQuarantine.controlOpenAllowed(app))return ne("quarantine_unfinished")
        val names = try {lineage(app)}catch(_:IllegalArgumentException){return unreadable("lineage_unclassified")}
        val retained=try {ControlRecoveryJournal(io).read(promote=false)}catch(_:Exception){return unreadable("journal_unreadable")}
        if(retained!=null && retained.phase!=RecoveryJournalPhase.APPROVED) {
            if(retained.origin!=RecoveryOrigin.CONTROL) {
                sharedHistory?.invoke(inspectSharedHistory(app, io, names, retained) {
                    ControlRecoveryProbe(io, copies).inspect()
                })
                return ne("legacy_adoption_in_progress")
            }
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
                    val capture = sharedHistory?.let { ControlRecoveryInventory(app,io,probe).captureSharedHistory() }
                    val audit=stored?.audit ?: capture?.capture?.ordinary ?: ControlRecoveryInventory(app,io,probe).capture()
                    // ③ (family, journal absent; history present): adoption always refuses on the history, so
                    // "adoption in progress" is not a fact (D274-R1-BLANKS A, user decision D320: not a target).
                    if(ControlFamilyVerdict.freshGenesis(app,io,audit,stored!=null)) {
                        sharedHistory?.invoke(
                            inspectUnboundFresh(
                                app = app,
                                io = io,
                                controlPresent = false,
                                names = names,
                                original = probe,
                                storedPin = stored,
                                capturedAudit = capture,
                            ),
                        )
                        ne("healthy")
                    } else {
                        sharedHistory?.invoke(inspectSharedHistory(app, io, names, null, stored, capture) { probe })
                        ne("control_family_lost")
                    }
                }
            }
            RecoveryProbeKind.HEALTHY->{
                val stored=ControlRecoveryOriginAudit(io).load()
                val legacyRow=stored?.legacyRow ?: probe.legacyRow
                if(!approved && legacyRow=="v275_never_bound")ne("legacy_adoption_in_progress")
                else {
                    val facts=probe.continuity ?: return unreadable("probe_unexpected")
                    val result=resetVerdict(facts.resetState,facts.resetTarget)
                    if(!approved && result==ne("healthy") && sharedHistory!=null) {
                        sharedHistory.invoke(
                            inspectUnboundFresh(
                                app = app,
                                io = io,
                                controlPresent = true,
                                names = names,
                                boundDbUuid = facts.bound,
                                resetState = facts.resetState,
                                resetTargetUuid = facts.resetTarget,
                                storedPin = stored,
                            ),
                        )
                    }
                    result
                }
            }
        }
    }

    private val controlFamilyPattern = Regex("^no_backup/campaign_control_v1\\.db$SIDE$")

    private fun inspectUnboundFresh(
        app: Context,
        io: ControlRecoveryIo,
        controlPresent: Boolean,
        names: List<String>? = null,
        original: RecoveryProbeResult? = null,
        boundDbUuid: String? = null,
        resetState: String? = null,
        resetTargetUuid: String? = null,
        storedPin: OriginAuditPin? = null,
        capturedAudit: ControlRecoveryInventory.SharedHistoryRead? = null,
    ): SharedHistoryCandidate = try {
        classifyUnboundFresh(
            app = app,
            io = io,
            controlPresent = controlPresent,
            names = names,
            original = original,
            boundDbUuid = boundDbUuid,
            resetState = resetState,
            resetTargetUuid = resetTargetUuid,
            storedPin = storedPin,
            capturedAudit = capturedAudit,
        )
    } catch (_: Exception) {
        SharedHistoryCandidate.Unknown
    }

    private fun classifyUnboundFresh(
        app: Context,
        io: ControlRecoveryIo,
        controlPresent: Boolean,
        names: List<String>?,
        original: RecoveryProbeResult?,
        boundDbUuid: String?,
        resetState: String?,
        resetTargetUuid: String?,
        storedPin: OriginAuditPin?,
        capturedAudit: ControlRecoveryInventory.SharedHistoryRead?,
    ): SharedHistoryCandidate {
        val no = SharedHistoryCandidate.NotApplicable
        val unknown = SharedHistoryCandidate.Unknown
        if (ControlFamilyVerdict.quarantineStatus(app) != "clean" ||
            !TransferQuarantine.noRestartOrTransferHistory(app) ||
            TransferQuarantine.hasUserRestartHistory(app) ||
            ControlFamilyVerdict.historyNamePresent(app) ||
            ControlRecoveryJournal(io).read(promote = false) != null) return no

        val currentNames = names ?: lineage(app)
        val pin: OriginAuditPin?
        if (controlPresent) {
            if (currentNames.isEmpty() || !currentNames.all { controlFamilyPattern.matches(it) }) return no
            if (boundDbUuid != null || resetState != "Ready" || resetTargetUuid != null) return no
            val loadedPin = storedPin ?: ControlRecoveryOriginAudit(io).load() ?: return no
            if (loadedPin.legacyRow != null ||
                !ControlFamilyVerdict.allAbsent(loadedPin.audit) ||
                loadedPin.producerWorkLogs != NativeHistoryRead.ABSENT) return no
            pin = loadedPin
        } else {
            if (currentNames.isNotEmpty()) return no
            val probe = original ?: return no
            if (probe.kind != RecoveryProbeKind.NEEDS_SOURCE ||
                probe.emptyShape != "absent" ||
                probe.inventory.any { it.present }) return no
            if ((storedPin ?: ControlRecoveryOriginAudit(io).load()) != null) return no
            val current = capturedAudit ?: ControlRecoveryInventory(app, io, probe).captureSharedHistory()
            if (current.rejectedWork || current.probe.state == LegacyAttestationProbe.State.UNKNOWN) return unknown
            if (current.probe.state == LegacyAttestationProbe.State.OUTSTANDING) return SharedHistoryCandidate.Outstanding
            if (!ControlFamilyVerdict.allAbsent(current.capture.ordinary) ||
                current.capture.producerWorkLogs != NativeHistoryRead.ABSENT ||
                current.typedWork ||
                current.probe.state != LegacyAttestationProbe.State.IDLE ||
                current.probe.verifiedHistory ||
                current.probe.fileDigests.isNotEmpty()) return no
            pin = null
        }

        if (lineage(app) != currentNames ||
            ControlRecoveryOriginAudit(io).load() != pin ||
            ControlRecoveryJournal(io).read(promote = false) != null) return unknown

        val root = android.system.Os.stat(app.noBackupFilesDir.canonicalPath)
        val nativeRef = digest(canonical(obj(
            "kind" to "unbound_fresh",
            "install" to "${root.st_dev}:${root.st_ino}",
            "pin" to pin?.json(),
        )))
        return SharedHistoryCandidate.UnboundFreshFamily(currentNames, nativeRef)
    }

    private fun inspectSharedHistory(
        app: Context,
        io: ControlRecoveryIo,
        names: List<String>,
        plan: RecoveryPlan?,
        capturedPin: OriginAuditPin? = null,
        capturedAudit: ControlRecoveryInventory.SharedHistoryRead? = null,
        probe: () -> RecoveryProbeResult,
    ): SharedHistoryCandidate = try {
        classifySharedHistory(app, io, names, plan, capturedPin, capturedAudit, probe)
    } catch (_: Exception) {
        SharedHistoryCandidate.Unknown
    }

    private val planLineage = listOf("no_backup/campaign_control_recovery_v1.json")
    private val planEffects = setOf("file.control_history", "native.creation", "native.current_generation")
    private val typedAuditHistory = planEffects + setOf(
        "native.control_valid_row", "native.original_control_rows", "native.activation",
        "native.attestation_key", "native.sequence_inventory",
    )

    private fun classifySharedHistory(
        app: Context,
        io: ControlRecoveryIo,
        names: List<String>,
        plan: RecoveryPlan?,
        capturedPin: OriginAuditPin?,
        capturedAudit: ControlRecoveryInventory.SharedHistoryRead?,
        probe: () -> RecoveryProbeResult,
    ): SharedHistoryCandidate {
        val no = SharedHistoryCandidate.NotApplicable
        val unknown = SharedHistoryCandidate.Unknown
        if (names != if (plan == null) emptyList<String>() else planLineage) return no
        if (ControlFamilyVerdict.quarantineStatus(app) != "clean" ||
            !TransferQuarantine.noRestartOrTransferHistory(app)) return no
        val original = probe()
        if (original.kind != RecoveryProbeKind.NEEDS_SOURCE || original.emptyShape != "absent" ||
            original.inventory.any { it.present } || original.priorRowsStatus != "absent" ||
            original.continuity != null || original.controlMetadata != null) return no
        val pin = if (capturedAudit == null) ControlRecoveryOriginAudit(io).load() else capturedPin
        val current = capturedAudit ?: ControlRecoveryInventory(app, io, original).captureSharedHistory()
        if (pin != null && qualifyD370AliasSources(pin, current.capture) != null) return no
        if (plan == null && CampaignControl.canOpenD370UnboundLedger(app, current.capture, pin)) return no
        if (ControlFamilyVerdict.freshGenesis(app, io, pin?.audit ?: current.capture.ordinary, pin != null)) return no
        if (current.rejectedWork) return unknown
        val sources = current.capture.ordinary.json().getJSONObject("sources")
        val present = mutableSetOf<String>()
        for (key in sources.keys()) {
            when (sources.text(key)) {
                "absent" -> if (plan != null && key in planEffects) return unknown
                "present" -> {
                    if (key == "native.unclassified") return unknown
                    if (key in planEffects && plan == null) return unknown
                    if (key in typedAuditHistory && key !in planEffects) present += key
                }
                "malformed" -> if (key == "native.shared_worklogs" && current.validRetentionGap) {
                    present += key
                } else return unknown
                else -> return unknown
            }
        }
        if (current.probe.state == LegacyAttestationProbe.State.UNKNOWN) return unknown
        if (current.probe.state == LegacyAttestationProbe.State.OUTSTANDING) return SharedHistoryCandidate.Outstanding
        if (current.probe.verifiedHistory) present += "native.issuance_probe"
        if (current.typedWork) present += "typed_work"
        val pinned = pin?.audit?.json()?.getJSONObject("sources")
        val pinnedHistory = pinned?.keys()?.asSequence()?.filter { key ->
            val value = pinned.text(key)
            if (value !in setOf("absent", "present") ||
                (value == "present" && (key == "native.unclassified" ||
                    key == "native.issuance_probe" && !current.probe.verifiedHistory))) {
                throw IllegalArgumentException("restart_pin_unverified_source")
            }
            value == "present" && (key in typedAuditHistory ||
                key == "native.issuance_probe" && current.probe.verifiedHistory ||
                (key in setOf("native.shared_work", "native.shared_worklogs") && current.typedWork))
        }?.toSet().orEmpty()
        if (pin?.producerWorkLogs in setOf(NativeHistoryRead.MALFORMED, NativeHistoryRead.UNREADABLE)) return unknown
        if (plan != null) {
            if (pin == null || plan.origin != RecoveryOrigin.NONE || plan.phase != RecoveryJournalPhase.PLANNED ||
                plan.inventory.any { it.present } || plan.nativeAudit != pin.audit.encoded ||
                listOf(plan.continuity, plan.candidateHash, plan.approvalNonce, plan.verifiedRevision,
                    plan.legacyEvidence, plan.legacyProgram, plan.publication, plan.controlProgram).any { it != null } ||
                pinnedHistory.isEmpty()) return no
        } else if (pinnedHistory.isEmpty() && present.isEmpty()) {
            return no
        }
        // Repeat names and immutable slots after capturing independent readers. The owner repeats the decision
        // before publication under the cold claim. Neither the log counters nor live time enter the identity.
        if (lineage(app) != names || io.inventory().any { it.present } ||
            ControlRecoveryOriginAudit(io).load() != pin ||
            ControlRecoveryJournal(io).read(promote = false) != plan) return unknown
        val kind = if (plan == null) SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN
            else SharedHistoryCandidate.AbsentFamily.Kind.PLANNED_NONE
        val root = android.system.Os.stat(app.noBackupFilesDir.canonicalPath)
        val ref = digest(canonical(obj(
            "kind" to kind.wire, "install" to "${root.st_dev}:${root.st_ino}",
            "pin" to pin?.json(), "plan" to plan?.json(),
            "verifiedHistory" to if (pinnedHistory.isEmpty()) present.sorted().firstOrNull() else "pinned",
        )))
        return SharedHistoryCandidate.AbsentFamily(kind, names, ref, current.probe.fileDigests)
    }
    private fun sha256(file:File):String {
        val md=java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use {input ->val buffer=ByteArray(65536);while(true){val n=input.read(buffer);if(n<0)break;md.update(buffer,0,n)}}
        return md.digest().joinToString("") {"%02x".format(it)}
    }
}
