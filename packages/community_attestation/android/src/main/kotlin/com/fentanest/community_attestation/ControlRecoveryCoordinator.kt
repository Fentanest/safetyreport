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
    @Synchronized fun call(session:NativeCompletionSession,request:ControlRecoveryRequest):JSONObject {
        if(session.closing || session.detached || session.scopeClosed)throw ControlError("CompletionUnavailable")
        return when(request.action) {
            RecoveryAction.OBSERVE->observe(session)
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
        if(binding!=null || idle)return reply(session)
        // K: pin the original intake first (first open/probe wins, never recomputed).
        // No pin for a mint-pending row (schema-1 continuity without the measured
        // fingerprint): the first current-native open still has to write it in the
        // same transaction as its upgrade, and a no-fingerprint verdict is never
        // proof. The live capture is still returned in this reply; the pin lands
        // once get() mints the fingerprint (pre-open heads carried over).
        val pin:OriginAuditPin?
        var freshProbe:RecoveryProbeResult?=null
        try {
            val existing=originAudit.load()
            if(existing!=null) {pin=existing;originalAudit=existing.audit}
            else {
                val probe=ControlRecoveryProbe(io).inspect()
                freshProbe=probe
                val audit=ControlRecoveryInventory(app,io,probe).capture().also {it.intake()}
                pin=if(mintPending(probe))null
                else originAudit.store(OriginAuditPin(audit,probe.legacyRow))
                originalAudit=pin?.audit ?: audit
            }
        }catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.STORAGE_IO,mapControlError=false);return reply(session)}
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
                        // A family without an original bound DB still becomes this cold owner's plan
                        // (case 51); required supplement A is enforced where approval is decided:
                        // the source notice can never match a missing bound (K1b), so it is never
                        // read as a new install. The originals stay preserved in the archive.
                        plan=RecoveryPlan.planned(probe.inventory,probe.continuity,if(probe.continuity!=null)RecoveryOrigin.CONTROL else RecoveryOrigin.NONE).copy(nativeAudit=originalAudit!!.encoded)
                        journal.commit(plan!!)
                    }
                }
            }
            val p=plan!!;val b=ControlRecoveryBinding(session,p.recoveryId,p.candidateEpoch);binding=b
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
    /** Genuinely new namespace: the control family is entirely absent, the pinned
     * original audit observed nothing anywhere, and no lineage artifact (journal
     * already read as absent, stage, corrupt-archive or manifest; transient probe
     * copies ignored) claims history. A bare 0-byte file still carries a present
     * main and stays D228 input, never genesis. */
    private fun isFreshGenesis(pin:OriginAuditPin):Boolean {
        if(io.inventory().any {it.present})return false
        if(pin.audit.json().getJSONObject("sources").keys().asSequence().any {pin.audit.json().getJSONObject("sources").getString(it)!="absent"})return false
        val names=try {app.noBackupFilesDir.listFiles()?.map {it.name} ?: throw java.io.IOException("native inventory unavailable")}catch(_:SecurityException){throw ControlError("Fault")}
        return names.none {it.startsWith("campaign_control_recovery_v1.json") || it.contains(".stage-") || it.contains(".corrupt.") || it.contains(".manifest.json") || it in ControlPublishNames.ALL}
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
                RecoveryJournalPhase.AWAITING_SOURCE->{
                    if(!archive.archiveIntact(retained)){failure=RecoveryReason.ARCHIVE_MISMATCH;return}
                    if(!candidatePublished(retained)){failure=RecoveryReason.CANONICAL_INVALID;return}
                }
                // Source notices and approval of control-only recovery are not wired yet (K1b).
                else->{failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
            else->{
                if(retained.phase!=RecoveryJournalPhase.PLANNED || io.inventory()!=retained.inventory){failure=RecoveryReason.UNSUPPORTED_SOURCE;return}
            }
        }
    }
    private fun candidatePublished(plan:RecoveryPlan)=try {ControlRecoveryCandidate(io,journal,uuid()).checkPublished(plan);true}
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
            failure=if(e.code==com.fentanest.app_file_storage.PublishRefusal.OWNER_DETACHED)RecoveryReason.STORAGE_IO else RecoveryReason.CANONICAL_INVALID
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
        evidence.checkOriginalNativeIntake(originalAudit?.intake() ?: throw ControlError("CompletionPending"))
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
        evidence.checkOriginalNativeIntake(originalAudit?.intake() ?: throw ControlError("CompletionPending"))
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
