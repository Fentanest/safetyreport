package com.fentanest.community_attestation

import android.content.Context
import org.json.JSONObject

/** Cold-owner orchestration. Publication/source application remains disabled until its actual OWNER port is bound. */
/** Distinguishes storage IO failures from typed control errors and programming
 * errors. IO/SQLite failures map to the given storage reason. ControlError is
 * mapped only when [mapControlError] is true (the live branch: an observed live
 * fault IS the signal); otherwise typed and unexpected errors propagate so a bug
 * is never labeled a storage failure. */
internal fun mapStorageFailure(e:Exception,storage:RecoveryReason,mapControlError:Boolean):RecoveryReason {
    if(e is ControlError) {if(mapControlError)return storage;throw e}
    if(e is java.io.IOException||e is android.database.SQLException||e is java.sql.SQLException)return storage
    throw e
}
internal class ControlRecoveryCoordinator(private val app:Context,private val owner:CampaignOwnerLock,private val published:()->CampaignLedger?) {
    @Volatile var blocksOrdinaryGet=true
        private set
    private val io=ControlRecoveryIo(app,app.noBackupFilesDir){owner.storageProof().check()}
    private val journal=ControlRecoveryJournal(io)
    private val originAudit=ControlRecoveryOriginAudit(io)
    private val archive=ControlRecoveryArchive(app,owner,io,journal,published)
    private var binding:ControlRecoveryBinding?=null
    private var plan:RecoveryPlan?=null
    private var failure:RecoveryReason?=null
    private var idle=false
    private var originalAudit:NativeRecoveryAudit?=null
    private val inspectedKeys=linkedMapOf<String,AttestationRuntime.ExistingSequence>()
    private val aliasTransition = D370AliasTransition(app, io)
    private val aliasReceipts = D370AliasReceiptStore(io)

    @Synchronized fun call(session:NativeCompletionSession,request:ControlRecoveryRequest, engine: Any? = null):JSONObject {
        if(session.closing || session.detached || session.scopeClosed)throw ControlError("CompletionUnavailable")
        return when(request.action) {
            RecoveryAction.OBSERVE->observe(session)
            RecoveryAction.D370_PRODUCER -> {
                val pin = originAudit.load()
                obj("kind" to "d370ProducerIntake", "nativeIntake" to pin?.producerIntake())
            }
            RecoveryAction.D370_PROPOSE, RecoveryAction.D370_SEAL -> {
                val bridge = engine ?: throw ControlError("CompletionMismatch")
                aliasCall(session, bridge, request)
            }
            RecoveryAction.INSPECT_SEQUENCE->{
                val b=binding ?: throw ControlError("CompletionUnavailable")
                b.checkInspection(session,request.payload);owner.storageProof().check()
                // No ledger monitor is held. The existing attestation lock is released before later ledger work.
                val scope=request.payload.text("scopeHash")
                val read=AttestationRuntime.get(app).inspectExistingSequence(scope)
                b.checkInspection(session,request.payload);owner.storageProof().check();inspectedKeys[scope]=read
                read.reply(b.recoveryId,scope)
            }
            RecoveryAction.SOURCE_VERIFIED,RecoveryAction.PENDING_RESOLVED->{
                val b=binding ?: throw ControlError("CompletionUnavailable")
                b.replayOrValidate(session,request.payload)?.let {return it}
                val p=plan ?: throw ControlError("Fault")
                return if(request.action==RecoveryAction.SOURCE_VERIFIED)sourceVerified(session,b,p,request.payload)
                else pendingResolved(session,b,p,request.payload)
            }
        }
    }
    private fun aliasCall(session: NativeCompletionSession, engine: Any, request: ControlRecoveryRequest): JSONObject {
        owner.storageProof().check()
        fun invoke(
            anchor: D370LedgerAnchor,
            sealable: Boolean = true,
            read: () -> D370NativeInventory,
        ): JSONObject {
            val value = if (request.action == RecoveryAction.D370_PROPOSE) {
                aliasTransition.propose(session, engine, request.payload.text("personalRole"), anchor, sealable, read)
            } else aliasTransition.seal(session, engine, request.payload, anchor, read)
            check(controlV2Matches(controlV2Schemas.getJSONObject("d370AliasReply"), value))
            return value
        }
        val live = published()
        if (live != null) {
            val attached = session.root ?: throw ControlError("CompletionMismatch")
            if (session.boundLedger !== live) throw ControlError("CompletionMismatch")
            return live.whileD370NeverBound(attached, requireBootstrap = request.action == RecoveryAction.D370_SEAL) { row ->
                val identity = com.fentanest.app_file_storage.RecoveryReadStorage(app).controlBaseIdentity()
                    ?: throw ControlError("CompletionMismatch")
                val epoch = row.text("ledgerEpoch").also(::requireRecoveryUuid)
                val anchor = D370LedgerAnchor.Live(epoch, digest("d370-control:$identity"))
                invoke(anchor, sealable = row.has("bootstrap")) {
                    val probe = RecoveryProbeResult(RecoveryProbeKind.HEALTHY, emptyList(),
                        RecoveryContinuity(row.number("schemaVersion"), epoch, null, "Ready", null),
                        RecoveryReason.NONE, controlMetadata = canonical(row), priorRowsStatus = "absent",
                        legacyRow = originAudit.load()?.legacyRow)
                    ControlRecoveryInventory(app, io, probe).captureForD370(ignoreOwnJournal = false)
                }
            }
        }

        val retained = plan ?: throw ControlError("CompletionMismatch")
        val active = binding ?: throw ControlError("CompletionMismatch")
        if (active.session !== session) throw ControlError("CompletionMismatch")
        val before = ControlRecoveryProbe(io).inspect()
        verifyD370HeldOriginal(retained, before)
        return invoke(d370HeldAnchor(retained)) {
            val read = ControlRecoveryInventory(app, io, before).captureForD370(ignoreOwnJournal = true)
            if (io.inventory() != retained.inventory) throw ControlError("CompletionMismatch")
            read
        }
    }

    private fun verifyD370Approval(session: NativeCompletionSession, evidence: ControlRecoveryEvidence, plan: RecoveryPlan) {
        SessionOperationFence.requireEngineHold(app.noBackupFilesDir, session.engineId)
        val receipt = aliasReceipts.load() ?: throw ControlError("CompletionMismatch")
        val pinBytes = io.readNativeRecoveryMetadata(ORIGIN_PIN) ?: throw ControlError("CompletionMismatch")
        val pin = OriginAuditPin.parse(ControlRecoveryJson.objectFrom(pinBytes))
        receipt.assertOriginal(pinBytes, pin)
        val value = evidence.json()
        if (receipt.anchor != d370HeldAnchor(plan) || receipt.digest != value.text("receiptDigest") ||
            receipt.operationId != value.text("legacyIntakeId") ||
            receipt.operationId != value.text("adoptionOperationId") ||
            receipt.installationId != value.text("creationScopeId") ||
            receipt.dbUuid != value.text("dbUuid") ||
            canonical(receipt.json().getJSONObject("intake").getJSONObject("readSet")) !=
                canonical(value.getJSONObject("intakeReadSet"))) throw ControlError("CompletionMismatch")
        val slot = receipt.requireOwnerSlot(app, "PUBLISHED", pin)
        receipt.requirePreparedSql(app, slot)
    }

    private fun checkNativeSource(session: NativeCompletionSession, evidence: ControlRecoveryEvidence, plan: RecoveryPlan) {
        if (evidence.isD370Alias) {
            verifyD370Approval(session, evidence, plan)
            return
        }
        val original = originalAudit?.intake() ?: throw ControlError("CompletionPending")
        val pin = originAudit.load()
        if (pin != null && pin.audit == originalAudit && evidence.json().getJSONObject("intakeReadSet").number("version") == 2L) {
            pin.producerIntake()?.let { producer ->
                evidence.checkOriginalNativeIntake(producer)
                return
            }
        }
        evidence.checkOriginalNativeIntake(original)
    }

    private fun reply(session:NativeCompletionSession):JSONObject {
        failure?.let {return ControlRecoveryReply.fault(session,it).json()}
        if(idle)return ControlRecoveryReply.idle(session).copy(nativeIntake=originalAudit?.intake()).json()
        val b=binding ?: throw ControlError("Fault");val p=plan ?: throw ControlError("Fault")
        return when(p.phase) {
            RecoveryJournalPhase.APPROVED->ControlRecoveryReply(session.describe(),RecoveryState.RECOVERED,RecoveryPhase.APPROVED,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,null,null,null,p.origin,originalAudit?.intake()).json()
            RecoveryJournalPhase.AWAITING_PENDING->ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_PENDING,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,b.challenge,b.consumer,b.sourceCheckId,p.origin,originalAudit?.intake()).json()
            else->ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_SOURCE,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,b.challenge,b.consumer,b.sourceCheckId,p.origin,originalAudit?.intake()).json()
        }
    }
    private fun observe(session:NativeCompletionSession):JSONObject {
        owner.storageProof().check()
        if(failure!=null)return reply(session)
        if (binding != null || idle) {
            val previous = binding?.session
            val retained = plan
            if (previous != null && previous !== session && (previous.detached || previous.scopeClosed) &&
                retained != null && retained.phase in setOf(RecoveryJournalPhase.PLANNED, RecoveryJournalPhase.AWAITING_PENDING) &&
                session.kind == "engine" && aliasReceipts.load()?.anchor == d370HeldAnchor(retained)) {
                binding = ControlRecoveryBinding(session, retained.recoveryId, retained.candidateEpoch)
            }
            return reply(session)
        }
        // K: pin the original intake first (first open/probe wins, never recomputed).
        // No pin for a mint-pending row (schema-1 continuity without the measured
        // fingerprint): the first current-native open still has to write it in the
        // same transaction as its upgrade, and a no-fingerprint verdict is never
        // proof. The live capture is still returned in this reply; the pin lands
        // once get() mints the fingerprint (pre-open heads carried over).
        val pin:OriginAuditPin?
        var freshProbe:RecoveryProbeResult?=null
        try {
            // TORN-WRITES: an uncommitted journal `.new` is gone before the capture below reads the journal names.
            journal.discardUncommitted()
            val existing=originAudit.load()
            if(existing!=null) {pin=existing;originalAudit=existing.audit}
            else {
                val probe=ControlRecoveryProbe(io).inspect()
                freshProbe=probe
                val (audit, producerWorkLogs) = ControlRecoveryInventory(app,io,probe).captureWithProducerReads()
                audit.intake()
                pin=if(mintPending(probe))null
                else originAudit.store(OriginAuditPin(audit,probe.legacyRow,producerWorkLogs))
                originalAudit=pin?.audit ?: audit
            }
        }
        // TORN-WRITES: a failed pin move left nothing at the final name; the next observe writes it again. Not a
        // coordinator failure (that stays for the whole process).
        catch(e:PinWriteFailed){throw ControlError("StorageWait")}
        catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.STORAGE_IO,mapControlError=false);return reply(session)}
        if(published()!=null) {
            // An already published ordinary instance can only be observed, never rebuilt in this process.
            try {published()!!.recoveryLiveObservation();idle=true;blocksOrdinaryGet=false}
            catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.LIVE_FAULT,mapControlError=true);return reply(session)}
            return reply(session)
        }
        try {
            val retained=journal.read()
            if(retained!=null) {
                val audit=retained.nativeAudit ?: throw ControlError("Fault")
                originalAudit=NativeRecoveryAudit(audit).also {it.intake()}
                resumeChecks(retained)
                if(failure!=null)return reply(session)
                plan=retained
                if(retained.phase==RecoveryJournalPhase.APPROVED)blocksOrdinaryGet=false
            }else if(pin!=null && isFreshGenesis(pin)) {
                // CREATION-SCOPE §5 row B (202): genuinely new full namespace with no
                // retained secure/exchange/history takes the NEW genesis record, never
                // legacy recovery. Distinct from the D228 empty (0-byte) file, which
                // still carries a present main and plans below.
                idle=true;blocksOrdinaryGet=false
                return reply(session)
            }else {
                val probe=freshProbe ?: ControlRecoveryProbe(io).inspect()
                when(probe.kind) {
                    RecoveryProbeKind.HEALTHY->{
                        if(pin?.legacyRow=="v275_never_bound") {
                            // D244/D246: adoption runs on the kept original row.
                            plan=RecoveryPlan.planned(probe.inventory,probe.continuity,RecoveryOrigin.LEGACY_EXCEPTION).copy(nativeAudit=originalAudit!!.encoded)
                            journal.commit(plan!!)
                        }else{idle=true;blocksOrdinaryGet=false;return reply(session)}
                    }
                    RecoveryProbeKind.FAULT->{failure=probe.reason;return reply(session)}
                    else->{
                        plan=RecoveryPlan.planned(probe.inventory,probe.continuity,if(probe.continuity!=null)RecoveryOrigin.CONTROL else RecoveryOrigin.NONE).copy(nativeAudit=originalAudit!!.encoded)
                        journal.commit(plan!!)
                    }
                }
            }
            val p=plan!!;binding=ControlRecoveryBinding(session,p.recoveryId,p.candidateEpoch)
            return reply(session)
        }catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.STORAGE_IO,mapControlError=false);return reply(session)}
    }
    /** Mint-pending: schema-1 continuity without the measured fingerprint. The
     * first current-native open still has to mint it; nothing is pinned until
     * then. A measured verdict (eligible or not) is already grounded. */
    private fun mintPending(probe:RecoveryProbeResult):Boolean {
        if(probe.continuity==null || probe.continuity.schema!=1L || probe.legacyRow!=null)return false
        return try {
            val row=probe.controlMetadata?.let {ControlRecoveryJson.objectFrom(it.toByteArray(Charsets.UTF_8))} ?: return false
            !row.has("legacyRowFingerprint")
        }catch(_:Exception){false}
    }
    /** Genuinely new namespace: the control family is entirely absent, the pinned
     * original audit observed nothing anywhere, and no lineage artifact (journal
     * already read as absent, stage, corrupt-archive or manifest; transient probe
     * copies ignored) claims history. A bare 0-byte file still carries a present
     * main and stays D228 input, never genesis. */
    private fun isFreshGenesis(pin:OriginAuditPin):Boolean {
        if(io.inventory().any {it.present})return false
        if(pin.audit.json().getJSONObject("sources").keys().asSequence().any {pin.audit.json().getJSONObject("sources").getString(it)!="absent"})return false
        val names=try {app.noBackupFilesDir.listFiles()?.map {it.name} ?: throw java.io.IOException("native inventory unavailable")}catch(_:SecurityException){throw ControlError("Fault")}
        return names.none {it.startsWith("campaign_control_recovery_v1.json") || it.contains(".stage-") || it.contains(".corrupt.") || it.contains(".manifest.json")}
    }
    private fun resumeChecks(retained:RecoveryPlan) {
        when(retained.origin) {
            RecoveryOrigin.LEGACY_EXCEPTION->when(retained.phase) {
                RecoveryJournalPhase.PLANNED,RecoveryJournalPhase.AWAITING_PENDING->{
                    if(io.inventory()!=retained.inventory && !archive.preservationComplete(retained)) {
                        // The verified original changed unexpectedly after verification.
                        failure=RecoveryReason.SOURCE_CHANGED;return
                    }
                }
                RecoveryJournalPhase.APPROVED->Unit // post-approval move/delete is the normal state; no inventory compare.
                else->{failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
            else->{
                if(retained.phase!=RecoveryJournalPhase.PLANNED || io.inventory()!=retained.inventory){failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
        }
    }
    /** K2 legacy source port. All inputs are the contract's typed fields only
     * (schema-validated by ControlRecoveryRequest.parse); anything the contract
     * rejects is a typed ControlError, never Unsupported. Non-legacy kinds need
     * the still-unwired preserve/candidate/approve flow and are rejected here. */
    private fun legacyNotice(value:JSONObject):Pair<ControlRecoveryEvidence,RecoveryProgram> {
        val evidenceRaw=try {value.getJSONObject("sourceEvidence")}catch(_:Exception){throw ControlError("Invalid")}
        val programRaw=try {value.getJSONObject("program")}catch(_:Exception){throw ControlError("Invalid")}
        val evidence=ControlRecoveryEvidence.parse(evidenceRaw)
        val program=RecoveryProgram.parse(programRaw)
        if(evidence.origin!=RecoveryOrigin.LEGACY_EXCEPTION)throw ControlError("CompletionMismatch")
        return evidence to program
    }
    private fun sourceVerified(session:NativeCompletionSession,binding:ControlRecoveryBinding,plan:RecoveryPlan,value:JSONObject):JSONObject {
        val (evidence,program)=legacyNotice(value)
        if(plan.origin!=RecoveryOrigin.NONE && plan.origin!=RecoveryOrigin.LEGACY_EXCEPTION)throw ControlError("CompletionMismatch")
        if(plan.phase!=RecoveryJournalPhase.PLANNED && plan.phase!=RecoveryJournalPhase.AWAITING_PENDING)throw ControlError("CompletionMismatch")
        evidence.checkProgram(program)
        evidence.checkIntakeRecord(plan.recoveryId,plan.candidateEpoch)
        checkNativeSource(session, evidence, plan)
        val identity=evidence.immutableIdentity()
        plan.legacyEvidence?.let {
            if(ControlRecoveryEvidence.parse(JSONObject(it)).immutableIdentity()!=identity)throw ControlError("CompletionMismatch")
        }
        plan.legacyProgram?.let {if(canonical(JSONObject(it))!=canonical(program.json()))throw ControlError("CompletionMismatch")}
        // The verified original must still be the current original: no bind, swap
        // or adoption-side write may have landed since observe pinned it.
        val current=ControlRecoveryProbe(io).inspect()
        if(plan.continuity==null) {
            if(current.kind!=RecoveryProbeKind.NEEDS_SOURCE)throw ControlError("CompletionMismatch")
        }else {
            if(current.legacyRow!="v275_never_bound")throw ControlError("CompletionMismatch")
        }
        if(io.inventory()!=plan.inventory){failure=RecoveryReason.SOURCE_CHANGED;return reply(session)}
        val committed=plan.copy(phase=RecoveryJournalPhase.AWAITING_PENDING,origin=RecoveryOrigin.LEGACY_EXCEPTION,
            legacyEvidence=canonical(evidence.json()),legacyProgram=canonical(program.json()))
        journal.commit(committed);this.plan=committed
        return binding.recordApplied(session,value) {nextChallenge,nextCheck ->
            ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_PENDING,RecoveryReason.NONE,
                binding.recoveryId,binding.candidateEpoch,nextChallenge,binding.consumer,nextCheck,RecoveryOrigin.LEGACY_EXCEPTION,originalAudit?.intake()).json()
        }
    }
    private fun pendingResolved(session:NativeCompletionSession,binding:ControlRecoveryBinding,plan:RecoveryPlan,value:JSONObject):JSONObject {
        val (evidence,program)=legacyNotice(value)
        evidence.checkFinal()
        evidence.checkProgram(program)
        evidence.checkIntakeRecord(plan.recoveryId,plan.candidateEpoch)
        checkNativeSource(session, evidence, plan)
        // K2 scope ends at the immutable-identity gate below; ControlRecoveryEvidenceTest
        // pins the replay and initial-record rules, and the crash-reentry tests below pin
        // the journal/lineage transitions. Current-transition validation beyond the native
        // namespace (same-adoption D/receipt/activation) is the OWNER/Dart side's job.
        if(plan.origin!=RecoveryOrigin.LEGACY_EXCEPTION || plan.phase!=RecoveryJournalPhase.AWAITING_PENDING)throw ControlError("CompletionMismatch")
        val identity=evidence.immutableIdentity()
        val stored=plan.legacyEvidence ?: throw ControlError("Fault")
        if(ControlRecoveryEvidence.parse(JSONObject(stored)).immutableIdentity()!=identity)throw ControlError("CompletionMismatch")
        if(plan.legacyProgram==null || canonical(JSONObject(plan.legacyProgram!!))!=canonical(program.json()))throw ControlError("CompletionMismatch")
        val current=ControlRecoveryProbe(io).inspect()
        if(plan.continuity==null) {
            if(current.kind!=RecoveryProbeKind.NEEDS_SOURCE)throw ControlError("CompletionMismatch")
        }else {
            if(current.legacyRow!="v275_never_bound")throw ControlError("CompletionMismatch")
        }
        if(io.inventory()!=plan.inventory){failure=RecoveryReason.SOURCE_CHANGED;return reply(session)}
        // Empty originals are preserved through the owner manifest; the kept D244/D246
        // row is never deleted or overwritten (CREATION-SCOPE §5.1 row R1/D244).
        // Manifest/IO failure throws (retryable: the binding is untouched until commit).
        if(plan.continuity==null)archive.preserveOriginals(plan)
        val approved=plan.copy(phase=RecoveryJournalPhase.APPROVED,approvalNonce=uuid(),verifiedRevision=value.text("sourceRevision"))
        journal.commit(approved);this.plan=approved
        blocksOrdinaryGet=false
        return binding.recordApplied(session,value) {_,_ ->
            ControlRecoveryReply(session.describe(),RecoveryState.RECOVERED,RecoveryPhase.APPROVED,RecoveryReason.NONE,
                binding.recoveryId,binding.candidateEpoch,null,null,null,RecoveryOrigin.LEGACY_EXCEPTION,originalAudit?.intake()).json()
        }
    }
}
