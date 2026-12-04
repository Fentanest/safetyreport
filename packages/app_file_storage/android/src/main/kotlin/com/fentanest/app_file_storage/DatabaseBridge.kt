package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.Closeable
import java.util.UUID

/** Dart connection lifetimes use C1's existing coordinator. No native business
 * journal/sequence/owner lock is migrated. A lease is released only by the Dart
 * SQLite-close ACK (dbRelease). Engine detach is NOT a close ACK: sqflite_common_ffi
 * runs SQLite in a helper isolate that can outlive the engine's root isolate with an
 * open handle/transaction, so a destroyed engine's leases stay held (fail-closed for
 * exchange) until the process dies. [detach] only marks them as left by a destroyed
 * engine for diagnostics. Ordinary opens take only shared connection leases, so such
 * an orphan does not stop another engine from opening the DB (LocalDbService._open).
 */
/** Typed refusal from journaled no-clobber publication. Every byte is preserved. */
class PublishRefused(val code: String) : IllegalStateException("publish_refused:$code")

internal object DatabaseBridge {
    /** [parent]: for a write, the connection token it was taken on; for an exchange, its drain.
     * [tag] — connection: "handle:<helperHostId>:<helper db id>" (set by dbTag after the open reply),
     * "activity:<helperHostId>:<workerId>" for a readActivity guard of a raw worker that helper manages (B2-2),
     * plain "activity" for any other readActivity guard (unprovable), null while an open is in flight.
     * A write is only as provable as its parent connection. */
    private data class Held(val path: File,val value: Closeable,var owner:String,val at:Long,var tag:String?=null,val parent:String?=null,
                            /** ENGINE-ORPHAN 3.2: the native bootstrap capability this record fences (community family only). */
                            val bootstrap:String?=null,
                            /** D221-O1: true when [bootstrap] is a recovery sourceCheckId (fences the original source I/O). */
                            val recoverySource:Boolean=false)
    /** B2-3: a handle opened inside an exchange scope (no lease of its own), recorded under that exchange so a
     * dead scope's borrowed handles are known and must be proven closed before the exchange is handed over. */
    private class Borrowed : Closeable { override fun close() {} }
    private val held=mutableMapOf<String,Held>()
    private val attached=mutableSetOf<String>()
    private fun kind(value:Closeable)=when(value){is DatabaseCoordinator.Connection->"connection";is DatabaseCoordinator.Write->"write";is DatabaseCoordinator.Drain->"drain";is DatabaseCoordinator.Exchange->"exchange";else->"other"}
    /** Each live owner's engine BinaryMessenger object (identity), the first-admission proof of ENGINE-ORPHAN B1. */
    private val bindings=mutableMapOf<String,Any>()
    private val workerDrains = mutableMapOf<String, () -> Unit>()
    @Synchronized fun attach(owner:String,engineBinding:Any?=null,workerDrained: (() -> Unit)? = null) {
        attached.add(owner)
        engineBinding?.let { bindings[owner]=it }
        workerDrained?.let { workerDrains[owner] = it }
    }

    private fun checkWorkerDrained(owner: String) {
        if (owner !in attached && held.values.none { it.owner == owner }) {
            workerDrains.remove(owner)?.let { drained ->
                TransferQuarantine.workerStorageReclaimed(owner)
                drained()
            }
        }
    }
    /** The engine is being destroyed. Nothing is released (no close ACK); returns how many
     * leases it leaves behind, which later Busy diagnostics report as `*_detached`. A reclaim claim it
     * held stays (its operation id is handed over to the next claimant). */
    @Synchronized fun detach(owner:String):Int {
        attached.remove(owner)
        bindings.remove(owner)
        detaching.remove(owner)
        val remaining = held.values.count { it.owner==owner }
        if (remaining != 0 && owner in workerDrains) TransferQuarantine.workerStorageOrphaned(owner)
        checkWorkerDrained(owner)
        return remaining
    }
    /** Engines destroyed whose detach still waits behind their queued file/DB calls ([detachAfterQueue]). */
    private val detaching=mutableSetOf<String>()
    @Synchronized private fun markDetaching(owner:String) { if(owner in attached) detaching.add(owner) }
    /** File-queue barrier (B2-3, Astra 4.5): the engine's file/DB calls run one at a time on [queue]. Detach is
     * queued behind them, so the owner stays attached — and no reclaim, finish or exchange handover can touch
     * it — until every call it already queued (a publish, a move, a copy of an exchange) has finished. The
     * queue then takes no more work ([queue] is shut down by the caller). */
    fun detachAfterQueue(queue:java.util.concurrent.Executor,owner:String,report:(Int)->Unit={}) {
        markDetaching(owner)
        queue.execute { report(runCatching { detach(owner) }.getOrDefault(-1)) }
    }
    /** Live-engine check for publication ownership (optlink-4.1 Q2). The owner
     * is the plugin channel identity, never a caller-supplied string. */
    @Synchronized fun isAttached(owner:String)=owner in attached
    @Synchronized fun requireOwnerExchange(target: File, engine: Any): String {
        val (id, entry) = held.entries.singleOrNull { (_, row) ->
            row.path == target && bindings[row.owner] === engine &&
                row.owner in attached && row.owner !in detaching && row.value is DatabaseCoordinator.Exchange
        } ?: throw IllegalStateException("owner_exchange_changed")
        (entry.value as DatabaseCoordinator.Exchange).checkFor(target)
        return id
    }

    /** A held-exchange token binds the publication to actual registry state:
     * it must name a live Exchange owned by [owner]. False refuses. */
    @Synchronized fun checkPublishExchange(owner:String,token:String):Boolean {
        val h=held[token]?:return false
        return h.owner==owner&&h.value is DatabaseCoordinator.Exchange
    }

    /** Helper hosts any lease still names (Reviewer(sol) b24-62b8e296 P2) — of every owner, attached or not, every
     * family, borrowed records under an exchange included — plus how many destroyed engines still wait at
     * their file-queue barrier (their queued calls may still name a host) and how many reclaim claims run.
     * An exited helper's evidence may be dropped only when no lease names its host, nobody waits at a barrier
     * and no claim runs: "not in a detached list" is never that proof. */
    @Synchronized fun referencedHosts():Map<String,Any> = mapOf(
        "hosts" to held.values.mapNotNull { h -> h.tag?.split(":")?.takeIf { it.size==3 }?.get(1) }.distinct(),
        "detaching" to detaching.size,
        "claims" to claims.size)

    // --- Process-wide reclaim claim per family (B2-1). A timeout never releases anything. ---------------
    private data class Claim(val id:String,val operationId:String,val claimant:String)
    private val claims=mutableMapOf<File,Claim>()
    private val results=mutableMapOf<File,Map<String,Any>>()
    /** A claim for [family]; Busy while a live engine holds it. If the claimant engine is gone, the claim is
     * taken over with the SAME operation id, so the helper's stored receipt answers the repeat. */
    @Synchronized fun claim(family:File,owner:String):Map<String,Any> {
        val current=claims[family]
        if(current!=null && current.claimant in attached && current.claimant!=owner) throw DatabaseCoordinator.Busy(-1)
        if(current!=null && current.claimant==owner) throw DatabaseCoordinator.Busy(-1)
        val next=Claim(UUID.randomUUID().toString(),current?.operationId ?: UUID.randomUUID().toString(),owner)
        claims[family]=next
        return mapOf("claimId" to next.id,"operationId" to next.operationId,"takeover" to (current!=null))
    }
    private fun currentClaim(claimId:String):Pair<File,Claim> =
        claims.entries.firstOrNull { it.value.id==claimId }?.toPair() ?: throw IllegalStateException("database_claim_stale")
    /** Ends the claim; the family's result is kept for engines that waited on it (not for a run-less claim). */
    @Synchronized fun claimDone(claimId:String,released:Int) {
        val (family,claim)=claims.entries.firstOrNull { it.value.id==claimId }?.toPair() ?: return
        claims.remove(family)
        // A negative count: the claimant only waited for another caller and ran nothing; that caller's
        // result stays the family's result (Reviewer(sol) b21-c97b3db0 P2).
        // Each finished run raises the family's revision; releasedTotal only grows, so a waiter compares its
        // snapshot (taken before it asked for the claim) and sees any recovery in between.
        if(released>=0) { val previous=results[family]
            results[family]=mapOf("operationId" to claim.operationId,"released" to released,"at" to System.currentTimeMillis(),
                "revision" to ((previous?.get("revision") as Int?) ?: 0)+1,
                "releasedTotal" to ((previous?.get("releasedTotal") as Int?) ?: 0)+released) }
    }
    @Synchronized fun claimResult(family:File):Map<String,Any>? = results[family]

    /** Is this lease (with its parent chain) a helper-tracked resource a receipt can prove closed:
     * a SQLite handle ("handle:host:id") or a managed raw worker ("activity:host:id")? */
    private val provableKinds=setOf("handle","activity","pending","scope")
    private fun handleOf(h:Held):String? = when(h.value) {
        is DatabaseCoordinator.Connection, is Borrowed -> h.tag?.takeIf { t -> t.split(":").let { it.size==3 && it[0] in provableKinds } }
        is DatabaseCoordinator.Write -> h.parent?.let { held[it] }?.let { if(it.value is DatabaseCoordinator.Connection) handleOf(it) else null }
        else -> null
    }
    private fun tagged(h:Held,prefix:String)=(h.value is DatabaseCoordinator.Connection || h.value is Borrowed) && h.tag?.startsWith("$prefix:")==true &&
        h.tag!!.split(":").size==3
    /** Destroyed engines that still hold leases on [family]. `handles` are the (host, id) SQLite handles a
     * helper receipt can prove closed; `remaining` counts what no receipt here can prove (activity guards
     * and their writes, opens in flight, drain/exchange). */
    @Synchronized fun detachedOwners(family:File):List<Map<String,Any>> {
        val byOwner=held.values.filter { it.path==family && it.owner !in attached }.groupBy { it.owner }
        return byOwner.map { (owner,leases) ->
            val handles=leases.filter { tagged(it,"handle") }.map { it.tag!!.split(":").let { p -> mapOf("host" to p[1],"id" to p[2].toInt()) } }
            val workers=leases.filter { tagged(it,"activity") }.map { it.tag!!.split(":").let { p -> mapOf("host" to p[1],"id" to p[2].toInt()) } }
            // ENGINE-ORPHAN 3.3/3.4: a bootstrap/recovery record is proven only by its helper body scope's
            // quiescence or the helper's exit — never by its open reservation's disposition.
            val reservations=leases.filter { it.bootstrap==null && (tagged(it,"pending") || tagged(it,"scope")) }.map { it.tag!!.split(":").let { p -> mapOf("host" to p[1],"id" to p[2].toInt()) } }.distinct()
            val scopes=leases.filter { it.bootstrap!=null && tagged(it,"scope") }.map { it.tag!!.split(":").let { p -> mapOf("host" to p[1],"id" to p[2].toInt()) } }.distinct()
            val exchange=leases.any { it.value is DatabaseCoordinator.Exchange }
            val drainOnly=!exchange && leases.any { it.value is DatabaseCoordinator.Drain }
            val unproven=leases.filter { handleOf(it)==null && !(it.value is DatabaseCoordinator.Drain || it.value is DatabaseCoordinator.Exchange) }
            mapOf("owner" to owner,"handles" to handles,"workers" to workers,"reservations" to reservations,"scopes" to scopes,
                "exchange" to exchange,"drainOnly" to drainOnly,"borrowed" to leases.count { it.value is Borrowed },
                "remaining" to mapOf(
                    "activity" to unproven.count { it.tag=="activity" || (it.parent?.let { p -> held[p]?.tag }=="activity") },
                    "open_in_flight" to unproven.count { it.value is DatabaseCoordinator.Connection && it.tag==null },
                    "exchange" to unproven.count { it.value is DatabaseCoordinator.Drain || it.value is DatabaseCoordinator.Exchange },
                    "other" to unproven.count { it.value is DatabaseCoordinator.Write && it.parent?.let { p -> held[p] }==null }),
                "provable" to ((handles.isNotEmpty() || workers.isNotEmpty() || reservations.isNotEmpty() || scopes.isNotEmpty()) && unproven.isEmpty() && !exchange))
        }
    }
    /** With a current claim, release only what [hostId]'s receipt proves: for each handle id the helper reports
     * closed, that connection lease and the writes taken on it. Nothing else (activity, opens in flight,
     * drain/exchange, other hosts' handles) is touched. Live owners are refused. Returns tokens released. */
    @Synchronized fun finish(claimId:String,target:String,family:File,hostId:String,closedIds:Collection<Int>,closedWorkers:Collection<Int> = emptyList(),
                             closedReservations:Collection<Int> = emptyList(),closedScopes:Collection<Int> = emptyList()):Int {
        val (claimed,_)=currentClaim(claimId)
        check(claimed==family){"database_claim_family"}
        if(target in attached) throw IllegalStateException("database_owner_attached")
        var released=0
        val connections=held.filter { (_,h) -> h.owner==target && h.path==family && (h.value is DatabaseCoordinator.Connection || h.value is Borrowed) &&
            h.tag?.split(":")?.let { p -> p.size==3 && p[1]==hostId &&
                (if(h.bootstrap!=null) (p[0]=="scope" && p[2].toIntOrNull() in closedScopes) else
                ((p[0]=="handle" && p[2].toIntOrNull() in closedIds) || (p[0]=="activity" && p[2].toIntOrNull() in closedWorkers) ||
                    ((p[0]=="pending" || p[0]=="scope") && p[2].toIntOrNull() in closedReservations))) }==true }
        for((connId,_) in connections) {
            for((wid,w) in held.filter { it.value.parent==connId && it.value.value is DatabaseCoordinator.Write }) {
                w.value.close();held.remove(wid);released++
            }
            val record=held.remove(connId)!!;record.value.close();released++
            // Released on its own helper's close/exit evidence (ENGINE-ORPHAN 3.3.2).
            notifyReleased(record,connId)
        }
        // A drain without an exchange never started file work (the body runs only after the exchange), and a
        // detached owner's file queue has drained (detach runs as the last task of its executor).
        val leases=held.filterValues { it.owner==target && it.path==family }
        if(leases.values.none { it.value is DatabaseCoordinator.Exchange })
            for((id,h) in leases) if(h.value is DatabaseCoordinator.Drain) { h.value.close();held.remove(id);released++ }
        checkWorkerDrained(target)
        return released
    }
    /** B2-3: hand a dead owner's exchange (drain + exchange leases) over to [claimant] instead of releasing it,
     * so the next step — recovering the exchange record — runs in a protected scope and nothing slips in
     * between. Only when every borrowed handle of that scope is already proven closed (released by finish). */
    @Synchronized fun adopt(claimId:String,target:String,family:File,claimant:String):Map<String,String> {
        val (claimed,_)=currentClaim(claimId)
        check(claimed==family){"database_claim_family"}
        if(target in attached) throw IllegalStateException("database_owner_attached")
        check(claimant in attached){"database_claimant_detached"}
        val mine=held.filterValues { it.owner==target && it.path==family }
        check(mine.values.none { it.value is Borrowed }){"database_borrowed_open"}
        val exchange=mine.entries.singleOrNull { it.value.value is DatabaseCoordinator.Exchange } ?: throw IllegalStateException("database_no_exchange")
        val drainId=exchange.value.parent ?: throw IllegalStateException("database_no_drain")
        val drain=held[drainId] ?: throw IllegalStateException("database_no_drain")
        check(mine.size==2){"database_orphan_unprovable"}
        exchange.value.owner=claimant;drain.owner=claimant
        checkWorkerDrained(target)
        return mapOf("drain" to drainId,"exchange" to exchange.key)
    }
    /** ENGINE-ORPHAN 3.3: report an admissible release to the gate that admitted it. A source lease
     * goes to the recovery gate; a bootstrap lease to the bootstrap gate. Unknown gates (null) are
     * not an error: the lease itself is already gone. */
    private fun notifyReleased(record:Held,id:String) {
        val capability=record.bootstrap ?: return
        if(record.recoverySource) ControlBootstrapIo.recoverySourceGate?.released(capability,id)
        else ControlBootstrapIo.gate?.released(capability,id)
    }
    /** Identifier-free picture of who holds leases, for the Busy diagnostic. */
    @Synchronized fun holders(owner:String):Map<String,Any> {
        val now=System.currentTimeMillis()
        val out=linkedMapOf<String,Any>()
        for(h in held.values) {
            val who=when { h.owner==owner -> "self"; h.owner in attached -> "other"; else -> "detached" }
            val key="${kind(h.value)}_$who"
            out[key]=((out[key] as? Int) ?: 0)+1
            val age="${key}_max_age_s"
            out[age]=maxOf((out[age] as? Long) ?: 0L,(now-h.at)/1000)
        }
        return out
    }
    private val names=listOf("standalone_reports.db","standalone_reports_demo.db")
    /** ENGINE-ORPHAN 3.2: recognized ONLY for bootstrap-fenced records and their reclaim; never for personal
     * exchange/drain/restore (those keep [names]). Ordinary community opens stay unmanaged as before. */
    private val controlNames=listOf("community.db")
    /** A rebuild backup is one file (and its sidecars/temporary copies), not a new private root. */
    private fun rebuildBackupBase(name:String):String? =
        Regex("^(pre-rebuild-.+?\\.db)(?:\\..*|-(?:wal|shm|journal)(?:\\..*)?)?$").matchEntire(name)?.groupValues?.get(1)
    private fun dbRoot(context:Context)=context.getDatabasePath(names.first()).parentFile!!.canonicalFile
    private fun backupsDir(context:Context)=File(dbRoot(context),"backups")
    private fun isBackupFamily(context:Context,file:File)=
        file.parentFile?.canonicalFile==backupsDir(context) && rebuildBackupBase(file.name)!=null
    /** The backup's own coordinator (its lock file lives beside the backup, never at the personal DB root). */
    private fun backupCoordinator(context:Context,file:File):DatabaseCoordinator {
        val backups=backupsDir(context)
        require(file.parentFile?.canonicalFile==backups && rebuildBackupBase(file.name)!=null){"database_backup_scope"}
        return DatabaseCoordinator(StoragePaths.within(dbRoot(context),File(file.path+".file-storage-connection.lock")))
    }
    /** `backups/` is a shared directory: it has no static family. While a rebuild destination is exchanged,
     * its live lease is the only writer allowed to create that directory; resolving the directory to the
     * destination family is what makes Dart attach that lease to the directory's write validation. */
    private fun backupDirectoryFamily(context:Context,requested:File):File? {
        val backups=backupsDir(context)
        if(requested.canonicalFile!=backups)return null
        StoragePaths.within(dbRoot(context),requested)
        return held.values.filter { it.value is DatabaseCoordinator.Exchange && isBackupFamily(context,it.path) }
            .map { it.path }.distinct().singleOrNull()
    }
    private fun family(context:Context,path:String,control:Boolean=false):File? {
        val requested=File(path).absoluteFile
        val root=dbRoot(context)
        val known=if(control) names+controlNames else names
        val looksManaged=known.any { requested.name==it || requested.name.startsWith("$it.") || requested.name in listOf("$it-wal","$it-shm","$it-journal") }
        if(requested.parentFile?.canonicalFile==root && looksManaged) StoragePaths.within(root,requested)
        val file=requested.canonicalFile
        if(file.parentFile==root) return known.firstOrNull { file.name==it || file.name.startsWith("$it.") || file.name in listOf("$it-wal","$it-shm","$it-journal") }?.let { File(root,it) }
        return if (control) null else rebuildBackupFamily(context, requested)
    }

    private fun rebuildBackupFamily(context: Context, requested: File): File? {
        val root = dbRoot(context)
        val backups = backupsDir(context)
        val parent = requested.parentFile ?: return null
        if (parent.name != "backups" || parent.parentFile?.canonicalFile != root) return null
        val base = rebuildBackupBase(requested.name) ?: return null
        StoragePaths.within(root, requested)
        return File(backups, base)
    }

    private fun reclaimFamily(context: Context, requested: File): File =
        family(context, requested.path, control = true)
            ?: rebuildBackupFamily(context, requested)
            ?: error("database_scope")
    /** ENGINE-ORPHAN 3.2: a lock-free record lease fencing the original bootstrap I/O body (role activity with the
     * helper's scope reservation). Admission happens BEFORE the record exists; a failure after admission rolls it
     * back exactly. It never opens a file or takes a coordinator range. */
    private fun bootstrapRecord(context:Context,args:Map<*,*>,owner:String):String {
        val capability=args["controlBootstrap"] as? String ?: error("database_bootstrap_unprovable")
        require(runCatching { UUID.fromString(capability).toString()==capability }.getOrDefault(false)) {"database_bootstrap_unprovable"}
        val p=family(context,(args["path"] as String).let { File(it).absolutePath },control=true)
        if(p==null || p.name !in controlNames || args["role"]!="activity" || args["scopeReservation"]==null || args["hostId"]==null)
            throw IllegalStateException("database_bootstrap_unprovable")
        val tag=activityTag(args)
        val gate=ControlBootstrapIo.gate ?: throw IllegalStateException("database_bootstrap_foreign")
        val binding=bindings[owner] ?: throw IllegalStateException("database_bootstrap_foreign")
        if(owner !in attached) throw IllegalStateException("database_bootstrap_sealed")
        val id=UUID.randomUUID().toString()
        gate.admit(capability,owner,id,binding)
        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability) }
        catch(e:Throwable) { gate.abortAdmit(capability,id);throw e }
        return id
    }
    /** D221-O1 (ENGINE-ORPHAN §7): the same bound-record lease as [bootstrapRecord], fenced to the
     * original recovery source I/O instead of the bootstrap body. Same admission, engine proof,
     * atomicity and release rules; mutual exclusion with `controlBootstrap` is enforced at dispatch.
     * Community AND personal families are allowed (R1 table); anything else is unprovable. */
    private fun sourceRecord(context:Context,args:Map<*,*>,owner:String):String {
        val capability=args["controlRecoverySource"] as? String ?: error("database_bootstrap_unprovable")
        require(runCatching { UUID.fromString(capability).toString()==capability }.getOrDefault(false)) {"database_bootstrap_unprovable"}
        val p=family(context,(args["path"] as String).let { File(it).absolutePath },control=true)
        if(p==null || p.name !in names+controlNames || args["role"]!="activity" || args["scopeReservation"]==null || args["hostId"]==null)
            throw IllegalStateException("database_bootstrap_unprovable")
        val tag=activityTag(args)
        val gate=ControlBootstrapIo.recoverySourceGate ?: throw IllegalStateException("database_bootstrap_foreign")
        val binding=bindings[owner] ?: throw IllegalStateException("database_bootstrap_foreign")
        if(owner !in attached) throw IllegalStateException("database_bootstrap_sealed")
        val id=UUID.randomUUID().toString()
        gate.admit(capability,owner,id,binding)
        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability,recoverySource=true) }
        catch(e:Throwable) { gate.abortAdmit(capability,id);throw e }
        return id
    }
    /** A managed raw worker's guard names its helper and worker (set atomically with the lease, no gap). */
    private fun activityTag(args:Map<*,*>):String {
        val host=args["hostId"] as String? ?: return "activity"
        require(host.matches(Regex("[0-9a-f]{8,64}")))
        args["scopeReservation"]?.let { return "scope:$host:"+(it as Number).toInt() }
        return "activity:$host:"+(args["workerId"] as Number).toInt()
    }
    private fun pendingTag(args:Map<*,*>):String? {
        val host=args["hostId"] as String? ?: return null
        require(host.matches(Regex("[0-9a-f]{8,64}")))
        return "pending:$host:"+(args["reservation"] as Number).toInt()
    }
    @Synchronized fun call(context:Context,method:String,args:Map<*,*>,owner:String=""):Any? {
        // Dart file kernels await path validation before creating a part file.
        StartupPartCleanup.process.ensure(context)
        fun add(path:File,value:Closeable,parent:String?=null):String=UUID.randomUUID().toString().also { held[it]=Held(path,value,owner,System.currentTimeMillis(),parent=parent) }
        fun path()=File(args["path"] as String).absoluteFile
        fun token()=held[args["token"] as? String ?: error("database_lease_missing")] ?: error("database_lease_missing")
        return when(method) {
            "dbIdentity" -> {
                val requested = path()
                if (requested.name in setOf("community.db", "standalone_reports.db", "standalone_reports_demo.db")) {
                    RecoveryReadStorage(context).ownerDbIdentity(requested)
                } else {
                    val file = StoragePaths.withinAny(StoragePaths.privateRoots(context) +
                        listOf(context.getDatabasePath(names.first()).parentFile!!), requested)
                    android.system.Os.stat(file.path).let { "${it.st_dev}:${it.st_ino}" }
                }
            }
            "dbResolve" -> {
                val file=path()
                val control=args["controlBootstrap"]!=null || args["controlRecoverySource"]!=null || owner in workerDrains
                val family=family(context,file.path,control=control) ?: if(!control) backupDirectoryFamily(context,file) else null
                mapOf("path" to file.canonicalPath,"family" to (family?.path?:""))
            }
            "dbConnect" -> {
                val hasBootstrap=args.containsKey("controlBootstrap")
                val hasSource=args.containsKey("controlRecoverySource")
                if(hasBootstrap && hasSource) throw IllegalStateException("database_bootstrap_unprovable")
                if(hasSource) sourceRecord(context,args,owner)
                else if(hasBootstrap) bootstrapRecord(context,args,owner)
                else {val p=family(context,path().path,control=owner in workerDrains)?:error("database_scope")
                if (p.name in controlNames) {
                    // The community connection has no personal exchange lock. Its actual helper must
                    // still close before this worker can stop fencing the foreground's byte snapshot.
                    add(p, Borrowed()).also { held[it]!!.tag = if (args["role"] == "activity") activityTag(args) else pendingTag(args) }
                } else {
                val backup=isBackupFamily(context,p)
                val connection=if(backup) backupCoordinator(context,p).openConnection()
                               else NativeStorage.personalDatabaseCoordinator(context,p.name).openConnection()
                try {
                    // A brand-new backup has no personal quarantine state to recover.
                    if(!backup) NativeStorage.quarantineFiles(context,p.path).beforeOpen(connection)
                    add(p,connection).also { if(args["role"]=="activity") held[it]!!.tag=activityTag(args) else if(args["role"]=="pending") held[it]!!.tag=pendingTag(args) }
                } catch(e:Exception){connection.close();throw e}}
                }
            }
            "dbTag" -> {val t=token();val role=args["role"] as String? ?: "handle"
                // An open's pending tag becomes its handle tag (same helper) once the reply names the handle.
                check(t.owner==owner && (t.tag==null || (role=="handle" && t.tag!!.startsWith("pending:")))){"database_tag"}
                t.tag=when(role) {
                    "handle" -> {check(t.value is DatabaseCoordinator.Connection || t.value is Borrowed){"database_tag"}
                        val host=(args["hostId"] as String).also { require(it.matches(Regex("[0-9a-f]{8,64}"))) }
                        t.tag?.let { old -> check(old.split(":")[1]==host){"database_tag_host"} }
                        "handle:$host:"+(args["sqliteId"] as Number).toInt()}
                    "txn","activity","cursor" -> {check(t.value is DatabaseCoordinator.Write){"database_tag"};role}
                    else -> error("database_tag")
                };null}
            "dbReclaimClaim" -> claim(reclaimFamily(context, path()), owner)
            "dbReclaimDone" -> {claimDone(args["claimId"] as String,(args["released"] as Number?)?.toInt() ?: 0);null}
            "dbReclaimResult" -> claimResult(reclaimFamily(context, path()))
            "dbReclaimFinish" -> {val p=reclaimFamily(context, path())
                fun ints(k:String)=((args[k] as List<*>?) ?: emptyList<Any>()).map { (it as Number).toInt() }
                finish(args["claimId"] as String,args["owner"] as String,p,args["hostId"] as String,ints("closedIds"),ints("closedWorkers"),ints("closedReservations"),ints("closedScopes"))}
            "dbExchangeAdopt" -> {val p=family(context,path().path)?:error("database_scope");adopt(args["claimId"] as String,args["owner"] as String,p,owner)}
            "dbBorrow" -> {if(args.containsKey("controlBootstrap") || args.containsKey("controlRecoverySource")) throw IllegalStateException("database_bootstrap_unprovable")
                val t=token();check(t.owner==owner && t.value is DatabaseCoordinator.Exchange){"database_borrow"}
                // An open (pending:<host>:<rid>), a raw/activity guard (activity:<host>:<worker> or scope:<host>:<rid>),
                // or — without a helper identity — an unprovable record that only its live owner can release.
                val tag=if(args["role"]=="activity") activityTag(args) else pendingTag(args) ?: "borrowed"
                add(t.path,Borrowed(),args["token"] as String).also { held[it]!!.tag=tag }}
            // Fixed no-backup root for the Dart creation-scope resolver
            // (optlink-4.9 P2): Dart never estimates this path itself.
            "dbNoBackupRoot" -> context.applicationContext.noBackupFilesDir.absolutePath
            // OWNER 12th review P1: a new install's community open must create the app's databases directory.
            // `ensurePrivateDirectory` refuses it (not a private root), so this DB-only entry creates exactly that
            // one directory (compared canonically) and refuses every other path. Private roots are not widened.
            "dbEnsureDatabaseParent" -> {
                val requested=path().canonicalFile
                val dbRoot=context.getDatabasePath(names.first()).parentFile!!.canonicalFile
                if(requested!=dbRoot) throw SecurityException("database_parent_outside_db_root")
                if(!dbRoot.isDirectory && !dbRoot.mkdirs() && !dbRoot.isDirectory) throw java.io.IOException("database_parent_create_failed")
                true
            }
            "dbPublishNoReplace" -> {
                // journal은 target에서 파생된 고정 경로만 받는다. 임의 sibling
                // journal 경로는 존재할 수 없으므로(계약 4.7 namespace),
                // 다르면 거절한다.
                val journalArg=File(args["journal"] as String)
                val targetArg=File(args["target"] as String)
                check(journalArg.parentFile==targetArg.parentFile){"publish_journal_scope"}
                check(journalArg.path==targetArg.path+".publish-journal"){"publish_journal_scope"}
                val refArg=args["programRef"]
                // The channel path is personal-only: it never carries a program
                // binding. A ref here is rejected, not inferred or dropped.
                if (refArg != null) throw IllegalArgumentException("publish_program_ref")
                // Original-creation binding (optlink-4.9): the creationOp minted
                // at genesis. Null is allowed through the bridge; the primitive
                // refuses it on every personal path (fail-closed).
                val creationOp=args["creationOp"] as? String
                val proof = PublishOwnerProofs.forOriginalCreator(context, owner, targetArg, creationOp)
                val outcome=NativeStorage.publishNoReplace(
                    context,
                    PublishEntry(
                        op=args["op"] as String,
                        stage=args["stage"] as String,
                        target=args["target"] as String,
                        expectedHash=args["expectedHash"] as String,
                        epoch=(args["epoch"] as Number).toLong(),
                        strategy=(args["strategy"] as String?) ?: "link_then_unlink",
                        exchangeToken=args["exchangeToken"] as String?,
                        programRef=null,
                        creationOp=creationOp,
                    ),
                    FilePublishPhaseWriter(
                        File(args["journal"] as String),
                        NativeStorage.effectivePublishSyscalls(),
                    ),
                    proof,
                )
                when(outcome){
                    is PublishOutcome.Published -> "published"
                    is PublishOutcome.Refused -> throw PublishRefused(outcome.code)
                }
            }
            "dbOwner" -> owner
            "dbDetachedOwners" -> detachedOwners(reclaimFamily(context, path()))
            "dbReferencedHosts" -> referencedHosts()
            "dbCheckExclusiveOpen" -> {val t=token();(t.value as DatabaseCoordinator.Exchange).checkFor(t.path)
                if(!isBackupFamily(context,t.path)) {
                    val decision=NativeStorage.quarantineFiles(context,t.path.path).recoverBeforeOpen(t.value)
                    check(decision.status in setOf("clean","clean_with_archive")){decision.status}
                };null}
            "dbDrain" -> {val p=family(context,path().path)?:error("database_scope")
                add(p,(if(isBackupFamily(context,p)) backupCoordinator(context,p) else NativeStorage.personalDatabaseCoordinator(context,p.name)).beginDrain())}
            "dbExchange" -> {val t=token();add(t.path,(t.value as DatabaseCoordinator.Drain).tryExchange(),args["token"] as String)}
            "dbWrite" -> {val t=token()
                if (t.value is Borrowed && t.parent == null && t.owner == owner && owner in workerDrains && t.bootstrap == null && t.path.name in controlNames) null
                else add(t.path,if(args["exclusive"]==true)(t.value as DatabaseCoordinator.Connection).exclusiveWrites() else (t.value as DatabaseCoordinator.Connection).beginWrite(),args["token"] as String)}
            "dbCheck" -> {val t=token();when(val v=t.value){is DatabaseCoordinator.Connection->v.checkFor(t.path);is DatabaseCoordinator.Exchange->v.checkFor(t.path);
                is Borrowed->check(t.owner==owner && (t.bootstrap!=null || (t.parent == null && t.path.name in controlNames && owner in workerDrains))){"database_check_kind"};else->error("database_check_kind")};null}
            "dbRelease" -> {val id=args["token"] as String;val t=held[id];if(t!=null){
                if((t.recoverySource || (t.value is Borrowed && t.parent == null && t.owner in workerDrains)) && t.owner!=owner) throw IllegalStateException("database_bootstrap_foreign")
                t.value.close();held.remove(id)
                // The live original consumer released it after its raw body joined (ENGINE-ORPHAN 3.3.1).
                notifyReleased(t,id);checkWorkerDrained(t.owner)};null}
            "dbValidateFile" -> {
                val requested=path();val roots=StoragePaths.privateRoots(context)+listOf(context.getDatabasePath(names.first()).parentFile!!)
                val file=if(args["read"]==true)requested.canonicalFile.also { require(it.isFile) }else StoragePaths.withinAny(roots,requested)
                require(args["read"]==true||StoragePaths.privateRoots(context).none { it.canonicalFile==file })
                val dbRoot=context.getDatabasePath(names.first()).parentFile!!.canonicalFile
                if(args["read"]!=true&&(file==dbRoot||file.path.startsWith(dbRoot.path+"/"))) {
                    val t=token();(t.value as DatabaseCoordinator.Exchange).checkFor(t.path)
                    require(file!=dbRoot)
                    val relative=file.relativeTo(dbRoot).invariantSeparatorsPath
                    val target=t.path.relativeTo(dbRoot).invariantSeparatorsPath
                    val own=relative==target || relative.startsWith("$target.") ||
                        listOf("-wal","-shm","-journal").any { relative==target+it || relative.startsWith(target+it+".") }
                    // The destination family owns exactly its own backup: the backups folder, its file and
                    // same-run temporaries. Another run's backup and the personal DB body stay outside it.
                    require(own || (isBackupFamily(context,t.path) &&
                        file.canonicalFile==File(dbRoot,"backups").canonicalFile && relative=="backups")){"database_file_scope"}
                }
                file.path
            }
            else ->error("database_method")
        }
    }
}
