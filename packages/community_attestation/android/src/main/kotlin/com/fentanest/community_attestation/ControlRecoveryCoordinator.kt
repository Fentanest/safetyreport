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
                // No fake checked callback: no stage publication or source approval until the typed port is wired.
                throw ControlError("Unsupported")
            }
        }
    }
    private fun reply(session:NativeCompletionSession):JSONObject {
        failure?.let {return ControlRecoveryReply.fault(session,it).json()}
        if(idle)return ControlRecoveryReply.idle(session).copy(nativeIntake=originalAudit?.intake()).json()
        val b=binding ?: throw ControlError("Fault");val p=plan ?: throw ControlError("Fault")
        return ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_SOURCE,RecoveryReason.UNSUPPORTED_SOURCE,
            b.recoveryId,b.candidateEpoch,b.challenge,b.consumer,b.sourceCheckId,p.origin,originalAudit?.intake()).json()
    }
    private fun observe(session:NativeCompletionSession):JSONObject {
        owner.storageProof().check()
        if(failure!=null)return reply(session)
        if(binding==null)published()?.let {ledger ->
            // An already published ordinary instance can only be observed, never rebuilt in this process.
            try {ledger.recoveryLiveObservation();idle=true;blocksOrdinaryGet=false}
            catch(e:Exception){failure=mapStorageFailure(e,RecoveryReason.LIVE_FAULT,mapControlError=true);return reply(session)}
            return reply(session)
        }
        if(binding!=null || idle)return reply(session)
        try {
            val retained=journal.read()
            if(retained!=null) {
                // Resuming later physical phases requires the approved typed publication entry, not a fresh fallback.
                if(retained.phase!=RecoveryJournalPhase.PLANNED || io.inventory()!=retained.inventory){failure=RecoveryReason.UNSUPPORTED_SOURCE;return reply(session)}
                val audit=retained.nativeAudit ?: throw ControlError("Fault")
                originalAudit=NativeRecoveryAudit(audit).also {it.intake()}
                plan=retained
            }else {
                val probe=ControlRecoveryProbe(io).inspect()
                originalAudit=ControlRecoveryInventory(app,io,probe).capture().also {it.intake()}
                when(probe.kind) {
                    RecoveryProbeKind.HEALTHY->{idle=true;blocksOrdinaryGet=false;return reply(session)}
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
}
