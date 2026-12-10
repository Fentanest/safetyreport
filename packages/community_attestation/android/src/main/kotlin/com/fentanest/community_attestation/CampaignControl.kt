package com.fentanest.community_attestation

import android.app.Application
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.system.Os
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.HeldStateLock
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/** Deliberately has no release/delete API. Only process death releases ownership. */
internal class CampaignOwnerLock(private val file:File, private val identity:(File)->String) {
    private val descriptor:NativeFileLocks.Handle
    private val inode:String
    init {
        val held=try {NativeFileLocks.tryAcquire(file.parentFile!!,file.name)}catch(_:Exception){null}
            ?:throw ControlError("Unavailable")
        try {inode=identity(file);descriptor=held}
        catch(e:Exception){held.close();throw ControlError("Unavailable")}
    }
    fun valid():Boolean=descriptor.valid() && file.exists() && runCatching {identity(file)==inode}.getOrDefault(false)
    fun storageProof():HeldStateLock {check(valid());return descriptor.stateProof()}

}

/** One application-process instance, shared by every Flutter engine. Sticky boot failure. */
internal object CampaignControl {
    val io=Executors.newCachedThreadPool()
    val engineIdentity=ThreadLocal<String>()
    val completionContext=ThreadLocal<NativeCompletionSession>()
    private val sessionBindings=java.util.WeakHashMap<BinaryMessenger,NativeCompletionSession>()
    internal fun sessionFor(messenger:BinaryMessenger):NativeCompletionSession=synchronized(sessionBindings) {
        val injected=completionContext.get()
        sessionBindings[messenger]?.let {if(injected!=null && injected !== it)throw ControlError("CompletionMismatch");return@synchronized it}
        (injected ?: NativeCompletionSession.engine(engineIdentity.get() ?: uuid())).also {
            sessionBindings[messenger]=it
            // ENGINE-ORPHAN B1: immutable messenger→engine binding for storage's first admission (leaf, no session lock).
            BootstrapIoGate.bindEngine(messenger,it.engineId)
        }
    }
    private fun engineBinding(engine: String): Any? = synchronized(sessionBindings) {
        sessionBindings.entries.singleOrNull { (_, session) ->
            session.engineId == engine && !session.detached && !session.closing && !session.scopeClosed
        }?.key
    }

    internal fun releaseSession(messenger:BinaryMessenger,session:NativeCompletionSession)=synchronized(sessionBindings) {
        if(sessionBindings[messenger] === session && (session.scopeClosed || !session.rootWasEverAttached) && session.pendingCalls<=1)sessionBindings.remove(messenger)
    }
    @Volatile private var instance:CampaignLedger?=null
    /** D221 K1b: [instance] is the gated recovery candidate opened by the coordinator for the restricted
     * program (plan v2 §7.3), not an ordinary ledger. Ordinary work stays refused by its closed gate. */
    @Volatile private var recoveryInstance=false
    /** The ordinary published ledger only; a gated recovery candidate is not "already published". */
    internal fun ordinaryInstance():CampaignLedger?=instance.takeIf {!recoveryInstance}
    @Synchronized internal fun publishRecoveryInstance(ledger:CampaignLedger) {
        if(instance!=null || failed!=null)throw ControlError("Fault")
        // Ordinary admission stays closed until BOTH approvals are durable, even when the candidate already
        // carries its approval stamp (a crash after the candidate commit, before the journal commit).
        ledger.v2.holdRecovery()
        instance=ledger;recoveryInstance=true
        com.fentanest.app_file_storage.ControlBootstrapIo.gate=ledger.bootstrapGate
    }
    internal fun recoveryInstance():CampaignLedger?=instance.takeIf {recoveryInstance}
    /** Both approval commits are durable and matching: the same ledger continues as the ordinary instance. */
    @Synchronized internal fun recoveryInstanceApproved(ledger:CampaignLedger) {
        if(instance!==ledger || !recoveryInstance)throw ControlError("Fault")
        ledger.v2.releaseRecoveryHold()
        recoveryInstance=false
    }
    private var recovery:ControlRecoveryCoordinator?=null
    private var owner:CampaignOwnerLock?=null
    private var failed:String?=null
    internal var beforeGetForTest:(()->Unit)?=null
    internal var afterOwnerForTest:(()->Unit)?=null
    internal var afterOpenForTest:((SQLiteDatabase)->Unit)?=null
    internal var closeForTest:((SQLiteDatabase)->Unit)?=null
    val runningWorkers=ConcurrentHashMap<String,Any>()
    fun recover(context:Context,session:NativeCompletionSession,args:JSONObject, engine: Any? = null):JSONObject {
        val request=ControlRecoveryRequest.parse(args)
        if(android.os.Build.VERSION.SDK_INT<28 || Application.getProcessName()!=context.applicationContext.packageName)throw ControlError("UnsupportedProcess")
        val coordinator=synchronized(this) {
            // D274 V4-3 (v4.3 F-2): first in the monitor, before `recovery ?: run`, so a process whose coordinator
            // already exists refuses too. Non-sticky: nothing is recorded.
            if(ControlFamilyVerdict.openRefused(context.applicationContext))throw ControlError("StorageWait")
            recovery ?: run {
                val app=context.applicationContext
                val held=owner ?: CampaignOwnerLock(File(app.noBackupFilesDir,"campaign_owner.lock")){f ->Os.stat(f.path).let {"${it.st_dev}:${it.st_ino}"}}.also {
                    owner=it
                    // First owner of this process: dead processes' probe copies are swept before any probe of ours.
                    ControlRecoveryProbe.sweepDeadProcessCopies(ControlRecoveryIo(app,app.noBackupFilesDir){it.storageProof().check()})
                }
                held.storageProof().check()
                ControlRecoveryCoordinator(app,held,::ordinaryInstance).also {
                    recovery=it
                    // ENGINE-ORPHAN §7: recovery-source owners exist before any ledger (pre-candidate I/O).
                    com.fentanest.app_file_storage.ControlBootstrapIo.recoverySourceGate=it.sourceGate
                }
            }
        }
        return coordinator.call(session,request,engine)
    }
    private fun supportedProcess(context:Context) {
        if(android.os.Build.VERSION.SDK_INT<28 || Application.getProcessName()!=context.applicationContext.packageName)throw ControlError("UnsupportedProcess")
    }
    /** The owner lock of this process, taken here when nobody took it yet. Every first owner sweeps the probe copies
     * of dead processes before any probe of ours (D274 owner-lock table). */
    private fun ownerFor(app:Context):CampaignOwnerLock = owner ?: CampaignOwnerLock(File(app.noBackupFilesDir,"campaign_owner.lock")) {f ->Os.stat(f.path).let {"${it.st_dev}:${it.st_ino}"}}.also {
        owner=it
        ControlRecoveryProbe.sweepDeadProcessCopies(ControlRecoveryIo(app,app.noBackupFilesDir){it.storageProof().check()})
    }
    /** D274 §2.3 ② (owner-lock table): the restart step of main() takes the owner first. A process that already took
     * it (any get()/recover()/port before) yields: the restart is not applied in this process. */
    private var restartColdOwner: CampaignOwnerLock? = null

    @Synchronized internal fun claimColdOwner(context:Context) {
        supportedProcess(context)
        if(owner!=null)throw com.fentanest.app_file_storage.RestartClaimRefused("control_already_open")
        restartColdOwner = ownerFor(context.applicationContext)
    }
    /** D274 §1.2.2 verdict port: read only, never refused by the restart record (the re-judge runs while it is
     * `requested`), reuses the claim's owner. */
    @Synchronized internal fun restartEligibility(context:Context):com.fentanest.app_file_storage.RestartEligibility {
        return readRestartEligibility(context)
    }

    @Synchronized internal fun <T> withSharedHistoryRead(
        context: Context,
        coldEngine: Any?,
        read: (com.fentanest.app_file_storage.SharedHistoryControlRead) -> T,
    ): T {
        val checkCommitLease: (() -> Unit)? = coldEngine?.let { binding ->
            check(owner != null && owner === restartColdOwner && instance == null && recovery == null) {
                "restart_cold_owner_changed"
            }
            val engine = binding as BinaryMessenger
            val session = synchronized(sessionBindings) { checkNotNull(sessionBindings[engine]) }
            val root = context.applicationContext.noBackupFilesDir
            val authLease = SessionOperationFence.requireEngineHold(root, session.engineId)
            val proof = checkNotNull(owner).storageProof()
            val verify: () -> Unit = {
                check(SessionOperationFence.requireEngineHold(root, session.engineId) == authLease)
                proof.check()
            }
            verify
        }
        var candidate: com.fentanest.app_file_storage.SharedHistoryCandidate =
            com.fentanest.app_file_storage.SharedHistoryCandidate.NotApplicable
        val eligibility = try {
            readRestartEligibility(context) { candidate = it }
        } catch (_: Exception) {
            candidate = com.fentanest.app_file_storage.SharedHistoryCandidate.Unknown
            com.fentanest.app_file_storage.RestartEligibility.unreadable("port_threw")
        }
        return read(com.fentanest.app_file_storage.SharedHistoryControlRead(eligibility, candidate, checkCommitLease))
    }

    private fun readRestartEligibility(
        context: Context,
        sharedHistory: ((com.fentanest.app_file_storage.SharedHistoryCandidate) -> Unit)? = null,
    ): com.fentanest.app_file_storage.RestartEligibility {
        supportedProcess(context)
        val app=context.applicationContext
        instance?.let {ledger ->
            if(!recoveryInstance) {
                if(!com.fentanest.app_file_storage.TransferQuarantine.controlOpenAllowed(app)) {
                    return com.fentanest.app_file_storage.RestartEligibility(
                        com.fentanest.app_file_storage.RestartVerdict.NOT_ELIGIBLE,
                        "quarantine_unfinished",
                        null,
                        null,
                    )
                }
                val held=owner ?: throw ControlError("Fault")
                val io=ControlRecoveryIo(app,app.noBackupFilesDir){held.storageProof().check()}
                return RestartControlPortImpl.fromOpenLedger(app,io,ledger,sharedHistory)
            }
            val held=owner ?: throw ControlError("Fault")
            return RestartControlPortImpl.fromRecoveryInstance(ControlRecoveryIo(app,app.noBackupFilesDir){held.storageProof().check()})
        }
        val lock=ownerFor(app)
        val io=ControlRecoveryIo(app,app.noBackupFilesDir){lock.storageProof().check()}
        val copies=RestartControlPortImpl.cacheCopies(app)
        return RestartControlPortImpl.fromFiles(app,io,copies,ControlRecoveryArchive(app,lock,io,ControlRecoveryJournal(io),::ordinaryInstance), sharedHistory)
    }
    @Synchronized internal fun restartControlLineage(context:Context):List<String> = RestartControlPortImpl.lineage(context.applicationContext)
    @Synchronized fun get(context:Context):CampaignLedger {
        beforeGetForTest?.invoke()
        // No directory, SQLite, WM or owner-lock access before this check.
        if(android.os.Build.VERSION.SDK_INT<28 || Application.getProcessName()!=context.applicationContext.packageName) throw ControlError("UnsupportedProcess")
        val app=context.applicationContext
        // D274 V4-3 / K1 Q5 (owner-lock table): a confirmed-but-unapplied sharing restart, an unreadable restart record
        // or an unfinished userRestart move refuses BEFORE the owner lock and outside the sticky try, so the restart
        // step of main() is the first owner of this process and a later call opens once it is applied.
        if(ControlFamilyVerdict.openRefused(app))throw ControlError("StorageWait")
        failed?.let {throw ControlError(it)}
        instance?.let {return it}
        if(recovery?.blocksOrdinaryGet==true)throw ControlError("BootstrapRequired")
        val firstOwner=owner==null
        val lock=try {owner ?: CampaignOwnerLock(File(app.noBackupFilesDir,"campaign_owner.lock")) { f -> Os.stat(f.path).let {"${it.st_dev}:${it.st_ino}"} }.also {owner=it}}
        catch(_:Exception){failed="Unavailable";throw ControlError("Unavailable")}
        owner=lock
        afterOwnerForTest?.invoke()
        val recoveryIo=ControlRecoveryIo(app,app.noBackupFilesDir){lock.storageProof().check()}
        // Routing refusals are state-dependent and never sticky: approval/journal
        // progress must be able to unblock a later call in this same process.
        // Everything else (integrity verdicts, storage failures) is sticky.
        var bypassSticky=false
        fun holdRouting():Nothing {
            bypassSticky=true
            throw ControlError("BootstrapRequired")
        }
        try {
            // First owner of this process: dead processes' probe copies are swept before any probe of ours. A lost
            // owner is the same preserved Fault as the read-only pre-check gives (never "Unavailable").
            if(firstOwner) {
                if(!lock.valid())throw ControlError("Fault")
                ControlRecoveryProbe.sweepDeadProcessCopies(recoveryIo)
            }
            // A retained recovery plan owns the original family and its own archive operation:
            // route to observe BEFORE any read of the original or of a quarantine manifest. Even a
            // read-only open rewrites SQLite's -shm, which the plan's recorded inventory must still
            // match after a restart, and the plan's in-progress move is resumed only by observe
            // (never another operation). Only an approved D228 plan continues to the open below.
            val retained=try {ControlRecoveryJournal(recoveryIo).read()}catch(e:ControlError){throw e}catch(_:Exception){throw ControlError("Fault")}
            if(retained!=null && !(retained.phase==RecoveryJournalPhase.APPROVED && (retained.origin==RecoveryOrigin.LEGACY_EXCEPTION ||
                    (retained.origin==RecoveryOrigin.CONTROL && controlApprovalMatches(recoveryIo,retained)))))holdRouting()
            // Quarantine next: a disputed directory is refused before any probe or
            // pin write touches it (interrupted manifests stay byte-identical).
            val controlFile = try { recoveryIo.file("campaign_control_v1.db") }
            catch (_: Exception) { throw ControlError("Fault") }
            if(!ControlFamilyVerdict.quarantineClean(app))throw ControlError("Fault")
            if(!controlFile.exists() && listOf("-wal","-shm","-journal").any {File(controlFile.path+it).exists()})throw ControlError("Fault")
            // TORN-WRITES: an uncommitted journal `.new` is gone before the capture below reads the journal names.
            // Same mapping as the journal read below: a lost owner or an unreadable journal name is the preserved Fault.
            try {ControlRecoveryJournal(recoveryIo).discardUncommitted()}catch(e:ControlError){throw e}catch(_:Exception){throw ControlError("Fault")}
            // Read-only integrity verdict before any pin or open: a corrupt family is
            // refused without writing anything. A 0-byte main with empty/absent
            // sidecars is not corruption (D228 empty input); it skips the open check.
            val skippableEmpty=controlFile.exists() && controlFile.length()==0L &&
                listOf("-wal","-shm","-journal").all {suffix ->val side=File(controlFile.path+suffix);!side.exists() || side.length()==0L}
            // D274 C: this restart's interrupted genesis continues in place; its catalog has no control table yet, so
            // the read-only row check below (which would refuse it) is not its verdict.
            val resumeRestartGenesis=retained==null && controlFile.exists() &&
                ControlFamilyVerdict.restartGenesisResumable(app,ControlRecoveryOriginAudit(recoveryIo).load()!=null) {ControlRecoveryProbe(recoveryIo).inspect()}
            if(controlFile.exists() && !skippableEmpty && !resumeRestartGenesis)inspectExistingControlReadOnly(controlFile,lock)
            // Pre-open probe and capture. The pin is stored only after the open below,
            // once a possibly minted fingerprint is known (P1-2 (a)).
            val preProbe=ControlRecoveryProbe(recoveryIo).inspect()
            val preCapture=if(preProbe.kind==RecoveryProbeKind.FAULT)null
            else try {ControlRecoveryInventory(app,recoveryIo,preProbe).captureWithProducerReads().also {it.first.intake()}}
            catch(e:ControlError){throw e}
            catch(e:java.io.IOException){throw ControlError("Fault")}
            catch(e:android.database.SQLException){throw ControlError("Fault")}
            catch(e:java.sql.SQLException){throw ControlError("Fault")}
            val preAudit = preCapture?.first
            val preFp=measuredFingerprintPresent(preProbe.controlMetadata)
            // The damage verdict applies on EVERY open, also over a retained approved plan (RV-D221-K1 P2-1:
            // a completed recovery keeps its approved journal, and a second damage must never be opened
            // ordinarily). Without a plan, damage routes to cold recovery; over a finished plan the journal
            // namespace already holds that operation, so the damaged family is preserved as a sticky Fault
            // (automatic second recovery is a pending user decision).
            when(preProbe.kind) {
                // The probe could not prove the control row: the original stays preserved.
                RecoveryProbeKind.FAULT->throw ControlError("Fault")
                // D221: a readable control row with damaged auxiliary rows/pages is cold recovery
                // input, never an ordinary open (init would clear the damaged process tables
                // without preserving them). Same verdict as recoverControl observe.
                RecoveryProbeKind.CONTROL_ONLY->if(retained==null)holdRouting() else throw ControlError("Fault")
                // Empty (0-byte or eligible-shape) control input routes to observe first;
                // a genuinely absent family is fresh genesis and opens normally.
                RecoveryProbeKind.NEEDS_SOURCE->if(preProbe.inventory.any {it.present}) {
                        if(retained!=null)throw ControlError("Fault")
                        // D274 C: this restart's interrupted genesis continues in place (never a NONE plan).
                        if(!resumeRestartGenesis)holdRouting()
                    }
                    else if(retained==null) {
                        // §2.5 (K1 Q1): an absent family is a new install only under the shared rule; with native
                        // history it routes to observe exactly as observe plans it (never an unconditional genesis).
                        val stored=ControlRecoveryOriginAudit(recoveryIo).load()
                        val audit=stored?.audit ?: preAudit ?: throw ControlError("Fault")
                        if(!ControlFamilyVerdict.freshGenesis(app,recoveryIo,audit,stored!=null) &&
                            !canOpenD370UnboundLedger(app,recoveryIo,preProbe,stored))holdRouting()
                        // D274 C: the first genesis after a completed user restart is announced before its first byte.
                        if(com.fentanest.app_file_storage.TransferQuarantine.completeUserRestart(app))RestartGenesisMarks.markStarted(app)
                    }
                RecoveryProbeKind.HEALTHY->Unit
            }
            val file=controlFile
            var opened:SQLiteDatabase?=null
            fun openLedger():CampaignLedger {
                check(lock.valid())
                // Android's default corruption handler deletes the family
                // before its caller can preserve it. Only our owner-proven
                // closed-family manifest workflow may move these bytes.
                val db=SQLiteDatabase.openOrCreateDatabase(file.path,null,android.database.DatabaseErrorHandler { })
                opened=db
                afterOpenForTest?.invoke(db)
                val inode=Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}
                return CampaignLedger(db,uuid(),SystemClock::elapsedRealtime,System::currentTimeMillis) {
                    lock.valid() && file.exists() && runCatching {Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}==inode}.getOrDefault(false)
                }
            }
            val ledger=try {openLedger()}catch(failure:Exception) {
                // Preserve the original family. No move/reset/fresh second open on any failure.
                try {opened?.let {db ->closeForTest?.invoke(db) ?: db.close()}}catch(_:Exception){throw ControlError("Fault")}
                throw (failure as? ControlError ?: ControlError("Fault"))
            }
            // P1-2 (a): the first open wrote the upgrade and the fingerprint in one
            // transaction. A measured never-bound row waits for adoption (or first
            // bind) instead of ordinary use. The pin lands now, with the measured
            // verdict; the pre-open capture already preserved any prior rows.
            val openRow=try {ledger.v2Read("control","1")}catch(_:Exception){throw ControlError("Fault")} ?: throw ControlError("Fault")
            val measuredVerdict=legacyRowStatus(openRow)
            val minted=!preFp && openRow.has("legacyRowFingerprint")
            if(ControlRecoveryOriginAudit(recoveryIo).load()==null && preAudit!=null) {
                val finalAudit=if(minted) {
                    val fixed=linkedMapOf<String,NativeHistoryRead>()
                    val stored=JSONObject(preAudit.encoded).getJSONObject("sources")
                    stored.keys().forEach {key ->fixed[key]=NativeHistoryRead.entries.single {it.wire==stored.getString(key)}}
                    fixed["native.control_valid_row"]=if(measuredVerdict=="v275_never_bound")NativeHistoryRead.ABSENT else NativeHistoryRead.PRESENT
                    NativeRecoveryAudit.fromStatuses(fixed)
                }else preAudit
                try {ControlRecoveryOriginAudit(recoveryIo).store(OriginAuditPin(finalAudit,measuredVerdict ?: preProbe.legacyRow,checkNotNull(preCapture).second))}
                catch(e:PinWriteFailed) {
                    // TORN-WRITES: nothing reached the final name; a later call (or the next start) writes the pin
                    // again. Never a sticky Fault, never an in-place write.
                    try {closeForTest?.invoke(opened!!) ?: opened!!.close()}catch(_:Exception){throw ControlError("Fault")}
                    bypassSticky=true;throw ControlError("StorageWait")
                }
            }
            if(measuredVerdict=="v275_never_bound" && !(retained?.origin==RecoveryOrigin.LEGACY_EXCEPTION && retained?.phase==RecoveryJournalPhase.APPROVED)) {
                try {closeForTest?.invoke(opened!!) ?: opened!!.close()}catch(_:Exception){throw ControlError("Fault")}
                holdRouting()
            }
            ledger.aliasFirstBinding = { epoch, d, engine ->
                verifyD370FirstBind(app, recoveryIo, epoch, d, engine) { engineBinding(engine) }
            }
            // D274 C: the restart's genesis is consumed once its family is durable and its pin stored (also when a
            // kill fell after the genesis or after the pin: the next open finishes it here).
            if(com.fentanest.app_file_storage.TransferQuarantine.completeUserRestart(app) && RestartGenesisMarks.started(app))RestartGenesisMarks.markConsumed(app)
            instance=ledger
            // ENGINE-ORPHAN 3.2: storage binds community bootstrap leases to THIS ledger's capability gate.
            com.fentanest.app_file_storage.ControlBootstrapIo.gate=ledger.bootstrapGate
            return ledger
        } catch(e:Exception) {
            if(bypassSticky && e is ControlError && e.code in setOf("BootstrapRequired","StorageWait"))throw e
            failed=(e as? ControlError)?.code ?: "Unavailable";throw ControlError(failed!!)
        }
    }
    /**
     * D419 can open a never-bound ledger so the original OWNER can complete the existing first-bind protocol.
     * This is reserved for the positively qualified sources that protocol supports.
     */
    private fun canOpenD370UnboundLedger(app: Context, io: ControlRecoveryIo, probe: RecoveryProbeResult, pin: OriginAuditPin?): Boolean {
        if (ControlFamilyVerdict.historyNamePresent(app) ||
            com.fentanest.app_file_storage.TransferQuarantine.hasUserRestartHistory(app)
        ) return false
        val current = ControlRecoveryInventory(app, io, probe).captureForD370(ignoreOwnJournal = false)
        return canOpenD370UnboundLedger(app, current, pin)
    }

    internal fun canOpenD370UnboundLedger(app: Context, current: D370NativeInventory, pin: OriginAuditPin?): Boolean {
        if (ControlFamilyVerdict.historyNamePresent(app) ||
            com.fentanest.app_file_storage.TransferQuarantine.hasUserRestartHistory(app)
        ) return false
        if (pin != null) return qualifyD370AliasSources(pin, current) != null
        val ordinary = current.ordinary.json().getJSONObject("sources")
        if (ordinary.text("native.shared_worklogs") != "malformed" ||
            current.producerWorkLogs != NativeHistoryRead.PRESENT
        ) return false
        val producer = current.producerAudit().json().getJSONObject("sources")
        return producer.keys().asSequence().all { producer.text(it) in setOf("absent", "present") }
    }

    /** A control-only plan opens ordinarily only when BOTH approval records exist and agree (plan v2 §1.2-7):
     * the journal's approved nonce/revision and the canonical candidate's approval stamp. A mismatch is a Fault,
     * never a fresh ledger. Reads the canonical candidate read-only (rollback-journal mode: no -shm). */
    private fun controlApprovalMatches(io:ControlRecoveryIo,plan:RecoveryPlan):Boolean {
        val file=io.file(ControlPublishNames.TARGET);if(!file.isFile)throw ControlError("Fault")
        var db:SQLiteDatabase?=null
        try {
            db=SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            val c=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {if(!it.moveToFirst())throw ControlError("Fault");ControlRecoveryJson.objectFrom(it.getString(0).toByteArray(Charsets.UTF_8))}
            val approval=c.optJSONObject("recoveryApproval")
            if(c.optString("recoveryGatePhase")!="approved" || approval==null || c.text("ledgerEpoch")!=plan.candidateEpoch ||
                approval.text("recoveryId")!=plan.recoveryId || approval.text("approvalNonce")!=plan.approvalNonce || approval.text("verifiedRevision")!=plan.verifiedRevision)throw ControlError("Fault")
            return true
        }catch(e:ControlError){throw e}catch(_:Exception){throw ControlError("Fault")}
        finally {db?.let {try {closeForTest?.invoke(it) ?: it.close()}catch(_:Exception){throw ControlError("Fault")}}}
    }
    private fun inspectExistingControlReadOnly(file:File,lock:CampaignOwnerLock) {
        if(!lock.valid())throw ControlError("Fault")
        var probe:SQLiteDatabase?=null
        try {
            probe=SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            // Only the control row decides here. Whole-file integrity (quick_check) is the probe's
            // verdict on a work copy: auxiliary damage is control-only recovery input (D221), not a
            // sticky Fault before routing.
            val count=probe.rawQuery("SELECT count(*) FROM control",null).use {it.moveToFirst();it.getLong(0)}
            if(count!=1L)throw ControlError("Fault")
            val c=probe.rawQuery("SELECT body FROM control WHERE id='1'",null).use {if(!it.moveToFirst())throw ControlError("Fault");JSONObject(it.getString(0))}
            if(c.number("schemaVersion") !in 1L..2L || c.text("resetState") !in setOf("Ready","InProgress"))throw ControlError("Fault")
            fun validUuid(value:String) {if(runCatching {java.util.UUID.fromString(value).toString()==value}.getOrDefault(false).not())throw ControlError("Fault")}
            validUuid(c.text("ledgerEpoch"))
            if(c.has("boundDbUuid") && !c.isNull("boundDbUuid"))validUuid(c.text("boundDbUuid"))
            if(c.has("resetTargetUuid"))validUuid(c.text("resetTargetUuid"))
            if(!lock.valid())throw ControlError("Fault")
        }catch(_:Exception) {throw ControlError("Fault")}
        finally {
            probe?.let {db ->try {closeForTest?.invoke(db) ?: db.close()}catch(_:Exception){throw ControlError("Fault")}}
        }
    }
    @Synchronized fun detached(engine:String) { instance?.detached(engine) }

}

internal class CampaignControlChannel(private val app:Context, private val messenger:BinaryMessenger) {
    val completionSession=CampaignControl.sessionFor(messenger)
    val engineId=completionSession.engineId
    private val legacyChannel=MethodChannel(messenger,"com.fentanest.mysafetyreport/campaign_control_v1")
    private val channel=MethodChannel(messenger,"com.fentanest.mysafetyreport/campaign_control_v2")
    private val main=Handler(Looper.getMainLooper())
    @Volatile private var detached=false
    private val detachDrain = java.util.concurrent.CompletableFuture<Unit>()
    fun afterDetachDrain(action: () -> Unit) { detachDrain.thenRun(action) }
    private var attachment:CampaignAttachment?=null
    internal var ledgerForTest:(()->CampaignLedger)?=null
    private fun ledger()=ledgerForTest?.invoke() ?: CampaignControl.get(app)
    init {
        // Weak transport binding does not keep a dead engine/messenger alive.
        // Root closure is deliberately not a transport-unregistration signal.
        val weak=java.lang.ref.WeakReference(this);val handler=main
        completionSession.bindCompletionProgress(object:CompletionDeliveryScheduler {
            override fun post(action:()->Unit){handler.post {action()}}
            override fun after(delayMs:Long,action:()->Unit):CompletionDeliveryCancellation {
                val task=Runnable {action()};handler.postDelayed(task,delayMs)
                return CompletionDeliveryCancellation {handler.removeCallbacks(task)}
            }
        },object:CompletionDeliverySink {
            override fun available()=weak.get()?.detached==false
            override fun send(event:JSONObject,ack:(JSONObject?)->Unit) {
                val target=weak.get();if(target==null || target.detached){ack(null);return}
                target.channel.invokeMethod("completionProgress",codec(event),object:MethodChannel.Result {
                    override fun success(result:Any?){ack((result as? Map<*,*>)?.let {JSONObject(it)})}
                    override fun error(code:String,message:String?,details:Any?){ack(null)}
                    override fun notImplemented(){ack(null)}
                })
            }
        })
        legacyChannel.setMethodCallHandler { _,result ->
            try {rejectLegacyControlV1()}catch(e:ControlError) {result.error(e.code,e.code,codec(controlV2ErrorEnvelope(e.code)))}
        }
        channel.setMethodCallHandler { call,result ->
        // ENGINE-ORPHAN 4.1: deferred, wake-only waiter; never waits inside the session serial.
        if(call.method=="awaitBootstrapAvailability") {val args=(call.arguments as? Map<*,*>)?.let {m ->if(m.keys.all {it is String})JSONObject(m) else null} ?: JSONObject();awaitBootstrapAvailability(completionSession,::ledger,args,{main.post(it)}) {v,code ->if(v!=null)result.success(codec(v)) else result.error(code!!,code,codec(controlV2ErrorEnvelope(code,true)))};return@setMethodCallHandler}
        val input=try {
            val args=call.arguments as? Map<*,*> ?: invalid()
            if(args.keys.any {it !is String})invalid()
            JSONObject(args).also {validateControlV2Input(call.method,it)}
        }catch(e:Exception) {
            val code=(e as? ControlError)?.code ?: "Invalid"
            result.error(code,code,codec(controlV2ErrorEnvelope(code,call.method in setOf("finishOwnedScope","recoverControl"))));return@setMethodCallHandler
        }
        completionSession.submit {
            var callbackEffect:CampaignControlV2.Callback?=null
            var callbackLedger:CampaignLedger?=null
            try {
                if(detached)throw ControlError("Foreign")
                if(call.method=="recoverControl") {
                    val value=CampaignControl.recover(app,completionSession,input,messenger)
                    main.post {result.success(codec(value))}
                    return@submit
                }
                if(call.method=="finishOwnedScope") {
                    val value=completionSession.finishOwnedScope(input)
                    main.post {result.success(codec(value))}
                    return@submit
                }
                completionSession.assertOrdinary(call.method,input)
                if(completionSession.root==null && call.method !in setOf("status","processIncarnation"))throw ControlError("CompletionUnavailable")
                val ledger=completionSession.boundLedger ?: ledger()
                val createdAttachment=attachment==null
                val owner=attachment ?: run {
                    completionSession.markAttachAttempt()
                    ledger.v2.attach(engineId,completionSession).also {attachment=it}
                }
                val effect=ledger.v2.beginCallback(owner,createdAttachment);callbackEffect=effect;callbackLedger=ledger
                val value=ledger.v2.call(owner,call.method,input)
                val observation=call.method in setOf("status","processIncarnation","laneSnapshot")
                ledger.v2.completeCallbackExecution(effect,observation,completionSession.cachedTaskReply())
                main.post {try {result.success(codec(value))}finally {ledger.v2.endCallback(effect)}}
            }catch(e:Exception) {
                callbackEffect?.let {callbackLedger!!.v2.classifyFailedCallback(it,completionSession.cachedTaskReply())}
                val code=(e as? ControlError)?.code ?: "Fault"
                main.post {try {result.error(code,code,codec(controlV2ErrorEnvelope(code,call.method in setOf("finishOwnedScope","recoverControl"))))}finally {callbackEffect?.let {callbackLedger!!.v2.endCallback(it)}}}
            }
        }
    } }
    fun detach() {
        if(detached)return
        detached=true
        channel.setMethodCallHandler(null)
        legacyChannel.setMethodCallHandler(null)
        completionSession.submit {
            completionSession.sealDetached()
            CampaignControl.releaseSession(messenger,completionSession)
            completionSession.submitBookkeeping { detachDrain.complete(Unit) }
            completionSession.releaseSerialIfTerminal()
        }
    }
}

internal fun codec(v:Any?):Any?=when(v) {
    null,JSONObject.NULL -> null
    is JSONObject -> v.keys().asSequence().associateWith {codec(v.get(it))}
    is org.json.JSONArray -> (0 until v.length()).map {codec(v.get(it))}
    else -> v
}
