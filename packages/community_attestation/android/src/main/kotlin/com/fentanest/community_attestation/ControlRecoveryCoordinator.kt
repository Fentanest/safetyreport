package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.SystemClock
import android.system.Os
import com.fentanest.app_file_storage.PublishRefusal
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

    /** ENGINE-ORPHAN §7 recovery-source owners, one per native-issued sourceCheckId (plan v2 §7.4). */
    internal val sourceGate=RecoverySourceGate()
    /** A control-only source notice was applied by THIS process's binding. A new process or a new session
     * re-verifies the current source before the retained pending/approving phase continues (Sol §4.1). */
    private var verifiedHere=false
    private fun bind(session:NativeCompletionSession,p:RecoveryPlan):ControlRecoveryBinding =
        ControlRecoveryBinding(session,p.recoveryId,p.candidateEpoch).also {binding=it;sourceGate.issue(it.sourceCheckId,session)}
    /** The applied step's owner is sealed (no new I/O for that id) and the next issued id gets its owner. */
    private fun rotated(session:NativeCompletionSession,previous:String,b:ControlRecoveryBinding) {
        sourceGate.seal(previous);if(b.sourceCheckId!=previous)sourceGate.issue(b.sourceCheckId,session)
    }
    @Synchronized fun call(session:NativeCompletionSession,request:ControlRecoveryRequest, engine: Any? = null):JSONObject {
        if(session.closing || session.detached || session.scopeClosed)throw ControlError("CompletionUnavailable")
        try {return dispatch(session,request,engine)}
        finally {if(failure!=null)sourceGate.sealAll()}
    }
    private fun dispatch(session:NativeCompletionSession,request:ControlRecoveryRequest, engine: Any?):JSONObject {
        return when(request.action) {
            RecoveryAction.OBSERVE->observe(session)
            RecoveryAction.D370_PRODUCER -> {
                val pin = originAudit.load()
                obj("kind" to "d370ProducerIntake", "nativeIntake" to pin?.producerIntake())
            }
            RecoveryAction.D370_PROPOSE, RecoveryAction.D370_SEAL -> {
                val bridge = engine ?: throw ControlError("CompletionMismatch")
                // Recovery publication also takes the CampaignControl monitor from this coordinator.
                synchronized(CampaignControl) { aliasCall(session, bridge, request) }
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
                if(p.origin==RecoveryOrigin.CONTROL) {
                    val previous=b.sourceCheckId
                    val result=if(request.action==RecoveryAction.SOURCE_VERIFIED)controlSourceVerified(session,b,p,request.payload)
                    else controlPendingResolved(session,b,p,request.payload)
                    rotated(session,previous,b)
                    return result
                }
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
            RecoveryJournalPhase.AWAITING_PENDING,RecoveryJournalPhase.APPROVING->ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,
                if(p.origin==RecoveryOrigin.CONTROL && !verifiedHere)RecoveryPhase.AWAITING_SOURCE else RecoveryPhase.AWAITING_PENDING,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,b.challenge,b.consumer,b.sourceCheckId,p.origin,originalAudit?.intake()).json()
            else->ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_SOURCE,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,b.challenge,b.consumer,b.sourceCheckId,p.origin,originalAudit?.intake()).json()
        }
    }
    private fun observe(session:NativeCompletionSession):JSONObject {
        owner.storageProof().check()
        if(failure!=null)return reply(session)
        // Engine/session lost after the binding was issued (ENGINE-ORPHAN §7 last paragraph): the SAME recovery
        // continues for the next session only after every source owner of the old session drained; the pinned
        // publication check never changes, and the new session re-verifies before any pending/approval step.
        binding?.let {held ->
            if(held.session!==session && (held.session.detached || held.session.closing || held.session.scopeClosed)) {
                sourceGate.sealSession(held.session)
                if(!sourceGate.drained(held.session))throw ControlError("CompletionPending")
                val retained=plan ?: throw ControlError("Fault")
                if (retained.origin != RecoveryOrigin.CONTROL) {
                    // Preserve the original D419 engine-only re-entry for a sealed alias.
                    if (session.kind != "engine" ||
                        retained.phase !in setOf(RecoveryJournalPhase.PLANNED, RecoveryJournalPhase.AWAITING_PENDING) ||
                        aliasReceipts.load()?.anchor != d370HeldAnchor(retained)
                    ) return reply(session)
                }
                bind(session,retained);verifiedHere=false
                return reply(session)
            }
        }
        if(binding!=null || idle)return reply(session)
        // Same directory verdict as CampaignControl.get(): with no retained plan of our own (whose interrupted move
        // observe resumes), a disputed quarantine directory is refused before any probe or pin write touches it.
        try {
            synchronized(CampaignControl) {
                if(published()==null)ControlFamilyVerdict.clearPersonalWorkFalsePositive(app,io)
            }
            journal.discardUncommitted()
            val planRetained=io.file("campaign_control_recovery_v1.json").exists() || io.file("campaign_control_recovery_v1.json.new").exists()
            if(!planRetained && !ControlFamilyVerdict.quarantineClean(app)){failure=RecoveryReason.ARCHIVE_MISMATCH;return reply(session)}
        }catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.STORAGE_IO,mapControlError=false);return reply(session)}
        // K: pin the original intake first (first open/probe wins, never recomputed).
        // No pin for a mint-pending row (schema-1 continuity without the measured
        // fingerprint): the first current-native open still has to write it in the
        // same transaction as its upgrade, and a no-fingerprint verdict is never
        // proof. The live capture is still returned in this reply; the pin lands
        // once get() mints the fingerprint (pre-open heads carried over).
        val pin:OriginAuditPin?
        var freshProbe:RecoveryProbeResult?=null
        // §2.5: a completed user restart moved the pin; the capture taken now carries the history the restart kept
        // (sequence, work). That capture is never pinned here: get()'s genesis open pins after the new family is durable.
        var freshAfterRestart=false
        try {
            val existing=originAudit.load()
            if(existing!=null) {pin=existing;originalAudit=existing.audit}
            else {
                val probe=ControlRecoveryProbe(io).inspect()
                freshProbe=probe
                val (audit, producerWorkLogs) = ControlRecoveryInventory(app,io,probe).captureWithProducerReads()
                audit.intake()
                // No journal: its names are history. This restart's interrupted genesis is get()'s to continue.
                freshAfterRestart=ControlFamilyVerdict.freshByUserRestart(app,io,audit,pinStored=false) ||
                    ControlFamilyVerdict.restartGenesisResumable(app,pinStored=false) {probe}
                pin=if(mintPending(probe) || freshAfterRestart)null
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
            val retained=journal.read()?.let {if(it.format==1 && it.origin==RecoveryOrigin.CONTROL)journal.migrateControlPlanToFormat2(it) else it}
            if(retained!=null) {
                val audit=retained.nativeAudit ?: throw ControlError("Fault")
                originalAudit=NativeRecoveryAudit(audit).also {it.intake()}
                resumeChecks(retained)
                if(failure!=null)return reply(session)
                plan=retained
                if(retained.phase==RecoveryJournalPhase.APPROVED)blocksOrdinaryGet=false
            }else if(freshAfterRestart || (pin!=null && ControlFamilyVerdict.freshGenesis(app,io,pin.audit,pinStored=true))) {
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
                        // A family without an original bound DB still becomes this cold owner's plan
                        // (case 51); required supplement A is enforced where approval is decided:
                        // the source notice can never match a missing bound (K1b), so it is never
                        // read as a new install. The originals stay preserved in the archive.
                        plan=RecoveryPlan.planned(probe.inventory,probe.continuity,if(probe.continuity!=null)RecoveryOrigin.CONTROL else RecoveryOrigin.NONE).copy(nativeAudit=originalAudit!!.encoded)
                        journal.commit(plan!!)
                    }
                }
            }
            val p=plan!!;val b=bind(session,p)
            if(p.origin==RecoveryOrigin.CONTROL)advanceControl(b)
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
    private fun resumeChecks(retained:RecoveryPlan) {
        when(retained.origin) {
            RecoveryOrigin.LEGACY_EXCEPTION->when(retained.phase) {
                RecoveryJournalPhase.PLANNED,RecoveryJournalPhase.AWAITING_PENDING->{
                    if(io.inventory()!=retained.inventory && !archive.preservationComplete(retained)) {
                        // The verified original changed unexpectedly after verification.
                        failure=RecoveryReason.SOURCE_CHANGED;return
                    }
                }
                // Post-approval move/delete is the normal state; no inventory compare. A damaged family found
                // over the finished adoption is a preserved fault, never an ordinary open (RV-D221-K1 P2-1).
                RecoveryJournalPhase.APPROVED->afterApprovalDamage()
                else->{failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
            RecoveryOrigin.CONTROL->when(retained.phase) {
                // Before the move: the original family must be the planned one, unless this
                // operation's own move already started (the manifest then resumes it).
                RecoveryJournalPhase.PLANNED->if(io.inventory()!=retained.inventory && !archive.operationStarted(retained)){failure=RecoveryReason.SOURCE_CHANGED;return}
                RecoveryJournalPhase.ARCHIVED->{
                    if(!archive.archiveIntact(retained)){failure=RecoveryReason.ARCHIVE_MISMATCH;return}
                    if(io.inventory().any {it.present}){failure=RecoveryReason.CANONICAL_INVALID;return}
                }
                // Publication in progress: OWNER's publish journal decides the re-entry.
                RecoveryJournalPhase.CANDIDATE->if(!archive.archiveIntact(retained)){failure=RecoveryReason.ARCHIVE_MISMATCH;return}
                // Before the first open of the candidate (the journal records awaiting_pending BEFORE that open)
                // its bytes are still the published stage bytes.
                RecoveryJournalPhase.AWAITING_SOURCE->{
                    if(!archive.archiveIntact(retained)){failure=RecoveryReason.ARCHIVE_MISMATCH;return}
                    if(!candidatePublished(retained)){failure=RecoveryReason.CANONICAL_INVALID;return}
                }
                RecoveryJournalPhase.AWAITING_PENDING,RecoveryJournalPhase.APPROVING->{
                    if(!archive.archiveIntact(retained)){failure=RecoveryReason.ARCHIVE_MISMATCH;return}
                    if(!candidatePublished(retained,bytesUnused=false)){failure=RecoveryReason.CANONICAL_INVALID;return}
                }
                // Both approvals are checked by CampaignControl.get() before the ordinary open. A damage found
                // after the completed recovery is a preserved fault (RV-D221-K1 P2-1), never a silent open.
                RecoveryJournalPhase.APPROVED->afterApprovalDamage()
            }
            else->{
                if(retained.phase!=RecoveryJournalPhase.PLANNED || io.inventory()!=retained.inventory){failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
        }
    }
    /** The same damage verdict CampaignControl.get() applies over a retained approved plan. */
    private fun afterApprovalDamage() {
        val probe=ControlRecoveryProbe(io).inspect()
        when(probe.kind) {
            RecoveryProbeKind.FAULT->failure=probe.reason
            RecoveryProbeKind.CONTROL_ONLY->failure=RecoveryReason.CANONICAL_INVALID
            RecoveryProbeKind.NEEDS_SOURCE->if(probe.inventory.any {it.present})failure=RecoveryReason.CANONICAL_INVALID
            RecoveryProbeKind.HEALTHY->Unit
        }
    }
    private fun candidatePublished(plan:RecoveryPlan,bytesUnused:Boolean=true)=try {ControlRecoveryCandidate(io,journal,uuid()).checkPublished(plan,bytesUnused);true}
        catch(e:ControlError){throw e}catch(e:java.io.IOException){throw e}catch(_:Exception){false}
    /** D221 control-only cold path inside one observe (plan v2 §1.2-2): checked archive of the
     * original family, complete gated stage, publication authorization pinned in the journal,
     * no-clobber publication. Every step is idempotent and re-entered from the journal phase. */
    private fun advanceControl(b:ControlRecoveryBinding) {
        var p=plan!!
        try {
            if(p.phase==RecoveryJournalPhase.PLANNED){p=archive.preserve(p);plan=p}
            if(p.phase==RecoveryJournalPhase.ARCHIVED) {
                val candidate=ControlRecoveryCandidate(io,journal,uuid())
                val artifact=candidate.stage(p)
                p=p.copy(phase=RecoveryJournalPhase.CANDIDATE,candidateHash=artifact.sha256,publication=RecoveryPublication(b.sourceCheckId,candidate.nextEntryEpoch(),artifact.sha256))
                journal.commit(p);plan=p
                io.step("candidate_publication_pinned")
            }
            if(p.phase==RecoveryJournalPhase.CANDIDATE) {
                ControlRecoveryCandidate(io,journal,uuid()).publish(app,p,owner)
                io.step("candidate_published")
                p=p.copy(phase=RecoveryJournalPhase.AWAITING_SOURCE);journal.commit(p);plan=p
            }
        }catch(e:ControlRecoveryCandidate.PublicationRefused) {
            failure=when(e.code) {
                PublishRefusal.UNSUPPORTED, PublishRefusal.OWNER_DETACHED -> RecoveryReason.STORAGE_IO
                else -> RecoveryReason.CANONICAL_INVALID
            }
        }
    }
    /** K2 legacy source port. All inputs are the contract's typed fields only
     * (schema-validated by ControlRecoveryRequest.parse); anything the contract
     * rejects is a typed ControlError, never Unsupported. Non-legacy kinds need
     * the still-unwired preserve/candidate/approve flow and are rejected here. */
    private fun legacyNotice(value:JSONObject)=notice(value,RecoveryOrigin.LEGACY_EXCEPTION)
    private fun notice(value:JSONObject,origin:RecoveryOrigin):Pair<ControlRecoveryEvidence,RecoveryProgram> {
        val evidenceRaw=try {value.getJSONObject("sourceEvidence")}catch(_:Exception){throw ControlError("Invalid")}
        val programRaw=try {value.getJSONObject("program")}catch(_:Exception){throw ControlError("Invalid")}
        val evidence=ControlRecoveryEvidence.parse(evidenceRaw)
        val program=RecoveryProgram.parse(programRaw)
        if(evidence.origin!=origin)throw ControlError("CompletionMismatch")
        return evidence to program
    }
    /** Q3 (plan v2 §1.2-4): the program the original source built must agree with the native continuity.
     * Returns the fault reason, or null when consistent. Required supplement A: a missing original bound DB has
     * nothing the source's DB could be checked against, so it is never read as a new install. */
    private fun programMismatch(facts:RecoveryContinuity,program:RecoveryProgram):RecoveryReason? {
        val bound=facts.bound ?: return RecoveryReason.UNSUPPORTED_SOURCE
        if(program.dbUuid!=bound)return RecoveryReason.UNSUPPORTED_SOURCE
        return when(facts.resetState) {
            "Ready"->if(program.kind==RecoveryProgramKind.DB_RESET)RecoveryReason.UNSUPPORTED_SOURCE else null
            else->when {
                facts.resetTarget==null->RecoveryReason.RESET_TARGET_UNKNOWN
                program.kind!=RecoveryProgramKind.DB_RESET || program.targetDbUuid!=facts.resetTarget->RecoveryReason.UNSUPPORTED_SOURCE
                else->null
            }
        }
    }
    /** Opens the published gated candidate as the restricted recovery instance (plan v2 §7.3), once per process. */
    private fun recoveryLedger(p:RecoveryPlan):CampaignLedger? {
        CampaignControl.recoveryInstance()?.let {return it}
        if(published()!=null)throw ControlError("CompletionUnavailable")
        val file=io.file(ControlPublishNames.TARGET)
        var db:SQLiteDatabase?=null
        try {
            db=SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READWRITE,android.database.DatabaseErrorHandler { })
            val inode=Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}
            val ledger=CampaignLedger(db,uuid(),SystemClock::elapsedRealtime,System::currentTimeMillis) {
                owner.valid() && file.exists() && runCatching {Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}==inode}.getOrDefault(false)
            }
            val c=ledger.v2Read("control","1") ?: throw ControlError("Fault")
            val stamp=c.optJSONObject("recoveryCandidate")
            if(stamp==null || stamp.text("recoveryId")!=p.recoveryId || c.text("ledgerEpoch")!=p.candidateEpoch || c.optString("recoveryGatePhase").isEmpty()){failure=RecoveryReason.CANONICAL_INVALID;db.close();return null}
            CampaignControl.publishRecoveryInstance(ledger)
            return ledger
        }catch(e:Exception){db?.close();throw e}
    }
    private fun controlSourceVerified(session:NativeCompletionSession,b:ControlRecoveryBinding,p:RecoveryPlan,value:JSONObject):JSONObject {
        // verified_control_only evidence is `{kind}` only (RECOVERY-QA Q1): the independent-source verification itself
        // is the Dart source's (D1); native checks only what it owns — binding, continuity/program, archive, candidate.
        val (_,program)=notice(value,RecoveryOrigin.CONTROL)
        if(p.phase !in setOf(RecoveryJournalPhase.AWAITING_SOURCE,RecoveryJournalPhase.AWAITING_PENDING,RecoveryJournalPhase.APPROVING))throw ControlError("CompletionMismatch")
        val facts=p.continuity ?: throw ControlError("Fault")
        programMismatch(facts,program)?.let {failure=it;return reply(session)}
        // The source of a retained phase continues the SAME original program (RECOVERY-QA: the source durably
        // stores its original first; a new process validates that retained original plus its expected
        // transition). A different program is an explained pending fault, never a silently new program.
        p.controlProgram?.let {if(it!=canonical(program.json())){failure=RecoveryReason.PENDING_INCONSISTENT;return reply(session)}}
        if(!archive.archiveIntact(p)){failure=RecoveryReason.ARCHIVE_MISMATCH;return reply(session)}
        if(!candidatePublished(p,bytesUnused=p.phase==RecoveryJournalPhase.AWAITING_SOURCE)){failure=RecoveryReason.CANONICAL_INVALID;return reply(session)}
        // Recorded BEFORE the candidate's first open, so awaiting_source always means "bytes still as published".
        val committed=if(p.phase==RecoveryJournalPhase.AWAITING_SOURCE)p.copy(phase=RecoveryJournalPhase.AWAITING_PENDING,controlProgram=canonical(program.json())).also {journal.commit(it)} else p
        plan=committed
        val ledger=recoveryLedger(committed) ?: return reply(session)
        ledger.v2.installRecoveryProgram(ControlRecoveryGate(session,b.consumer,program))
        verifiedHere=true
        io.step("source_verified_applied")
        return b.recordApplied(session,value) {nextChallenge,nextCheck ->
            ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_PENDING,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,nextChallenge,b.consumer,nextCheck,RecoveryOrigin.CONTROL,originalAudit?.intake()).json()
        }
    }
    private fun controlPendingResolved(session:NativeCompletionSession,b:ControlRecoveryBinding,p:RecoveryPlan,value:JSONObject):JSONObject {
        val (evidence,program)=notice(value,RecoveryOrigin.CONTROL)
        evidence.checkFinal()
        if(!verifiedHere || p.phase !in setOf(RecoveryJournalPhase.AWAITING_PENDING,RecoveryJournalPhase.APPROVING))throw ControlError("CompletionMismatch")
        if(p.controlProgram!=canonical(program.json()))throw ControlError("CompletionMismatch")
        val ledger=CampaignControl.recoveryInstance() ?: throw ControlError("Fault")
        // Every resource of the restricted original program actually ended; otherwise the source waits.
        if(!ledger.v2.recoveryChainSettled())throw ControlError("CompletionPending")
        // RECOVERY-QA: key fingerprint and sequence rechecked stable outside the ledger lock before approval.
        for((scope,read) in inspectedKeys)if(AttestationRuntime.get(app).inspectExistingSequence(scope)!=read){failure=RecoveryReason.SOURCE_CHANGED;return reply(session)}
        if(!archive.archiveIntact(p)){failure=RecoveryReason.ARCHIVE_MISMATCH;return reply(session)}
        // Approval identity is fixed once (approving), so a crash between the two commits re-applies the SAME one.
        val approving=if(p.phase==RecoveryJournalPhase.AWAITING_PENDING)
            p.copy(phase=RecoveryJournalPhase.APPROVING,approvalNonce=uuid(),verifiedRevision=value.text("sourceRevision")).also {journal.commit(it)} else p
        plan=approving
        io.step("approval_journal_approving")
        ledger.v2.recordRecoveryApproval(approving.recoveryId,approving.candidateEpoch,approving.approvalNonce!!,approving.verifiedRevision!!)
        io.step("approval_candidate_committed")
        val approved=approving.copy(phase=RecoveryJournalPhase.APPROVED);journal.commit(approved);plan=approved
        io.step("approval_journal_committed")
        CampaignControl.recoveryInstanceApproved(ledger)
        blocksOrdinaryGet=false
        return b.recordApplied(session,value) {_,_ ->
            ControlRecoveryReply(session.describe(),RecoveryState.RECOVERED,RecoveryPhase.APPROVED,RecoveryReason.NONE,
                b.recoveryId,b.candidateEpoch,null,null,null,RecoveryOrigin.CONTROL,originalAudit?.intake()).json()
        }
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
