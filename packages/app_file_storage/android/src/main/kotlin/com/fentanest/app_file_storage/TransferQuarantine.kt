package com.fentanest.app_file_storage

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID

/* optlink-4.9.1 CREATION-SCOPE §6 F6 (D245/D247/D248/D251) — Android side of the transferred-in decision.
 *
 * T2 evidence: every read here is strict and read-only. A read failure is UNREADABLE, never ABSENT; the
 * decision itself is made by Dart (`transfer_intake.dart`) from these typed values.
 * T3 quarantine: the shared family moves byte-for-byte into the no-backup namespace with a manifest written
 * FIRST (paths, sizes, sha256, reason, the copied DB incarnation). Nothing is deleted, nothing is read back
 * as input, and a crash resumes the same quarantine id. */

/** D274 genesis record of a user restart (TransferQuarantine.restartGenesisState). */
enum class RestartGenesis(val wire: String) { NONE("none"), STARTED("started"), CONSUMED("consumed") }

enum class TransferRead(val wire: String) { ABSENT("absent"), PRESENT("present"), UNREADABLE("unreadable") }

enum class TransferLedger(val wire: String) { NEVER_BOUND("neverBound"), BOUND("bound"), PENDING("pending"), UNREADABLE("unreadable") }

/** Read by the Kotlin native owner (community_attestation) from stores a device transfer never moves (D247). */
data class NativeDecisive(
    val nativeControlFamily: TransferRead,
    val attestationSequence: TransferRead,
    val nativeWorkState: TransferRead,
    val ledger: TransferLedger,
)

/** Implemented by community_attestation; installed at plugin composition. Read-only: no create/repair/rename/id(). */
interface TransferDecisiveReader { fun read(context: Context): NativeDecisive }

object TransferDecisive { @Volatile var reader: TransferDecisiveReader? = null }

/** Implemented by OWNER ([OwnerTransferEvidence]): the creation record family of the decisive set. The C-row
 * identity judgment and the T4 personal account-change rows are computed by Dart from their one reader each
 * (D274-O3: C-2 with the raw `communityRows.creationReceipt`, P-2 with the inspection readers). */
interface OwnerTransferReader {
    fun creationRecordFamily(context: Context): TransferRead
}

object OwnerTransfer { @Volatile var reader: OwnerTransferReader? = null }

object TransferQuarantine {
    const val NAMESPACE = "transfer-quarantine"
    private const val FORMAT = 1
    private val roots = listOf("databases/", "shared_prefs/", "files/", "app_flutter/")
    private val relative = Regex("^[A-Za-z0-9_.:-]+(/[A-Za-z0-9_.:-]+)*$")
    private val uuid = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

    /** Legacy T2 routes (device transfer, no longer started; existing manifests stay readable) and the D274
     * user-confirmed sharing restart (design v4.2 §2.2, I0-4). */
    private val transferRoutes = setOf("decisiveAbsent", "cRowNeverBound")
    const val ROUTE_USER_RESTART = "userRestart"
    private const val HISTORY_RESTART = "user_confirmed_shared_control_history_restart"
    const val UNBOUND_LEGACY_RESTART = "user_confirmed_unbound_legacy_restart"
    private val historyRestartReasons = setOf(HISTORY_RESTART, UNBOUND_LEGACY_RESTART)
    @Volatile internal var historyStepForTest: ((String) -> Unit)? = null
    private fun reasonFor(route: String) = if (route == ROUTE_USER_RESTART) "user_confirmed_restart" else "transferred_in_T2"
    private fun isCompleteLegacyTransfer(manifest: JSONObject): Boolean =
        manifest.getString("route") in transferRoutes && manifest.getString("state") == "complete"

    /* userRestart only: the exact no_backup names it may record and move (design §2.2). Each pattern is the name
     * the producing code writes (ControlRecoveryJournal/Archive/Candidate/Probe, ControlPublishNames,
     * QuarantineManifest + CheckedAtomicState, ControlRecoveryOriginAudit, CreationScopeRecord, the D1 program
     * record). Anything else under no_backup/ — the owner lock, the attestation counter, work logs, the
     * restart request, this quarantine namespace, another key's creation record — is refused. */
    private const val U = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    private const val SIDE = "(?:-wal|-shm|-journal)?"
    const val ALIAS_RECEIPT = "native_d370_alias_transition_v1.json"
    private val controlLineageNames = listOf(
        Regex(Regex.escape(ALIAS_RECEIPT)),
        Regex("^campaign_control_v1\\.db$SIDE$"),
        Regex("^campaign_control_recovery_v1\\.json(?:\\.new|\\.bak)?$"),
        Regex("^campaign_control_v1\\.db$SIDE\\.corrupt\\.$U$"),
        // v4.2a 6f: every control manifest name, i.e. every campaign_control* name containing `.manifest.json`
        // (the same rule as native `unclassified()`); the OWNER writer produces `.quarantine-<op>.manifest.json`
        // and its `.new`/`.bak`/`.complete` forms.
        Regex("^campaign_control[A-Za-z0-9_.:-]*\\.manifest\\.json[A-Za-z0-9_.:-]*$"),
        Regex("^campaign_control_v1\\.db\\.stage-$U$SIDE$"),
        Regex("^campaign_control_v1\\.db\\.publish-stage$SIDE$"),
        Regex("^campaign_control_v1\\.db\\.publish-(?:journal|journal\\.tmp|lock)$"),
        Regex("^campaign_control_probe-$U\\.db$SIDE$"),
    )
    private val controlFamily = Regex("^no_backup/campaign_control_v1\\.db$SIDE$")
    const val PIN = "no_backup/native_origin_audit_v1.json"
    private val communityKeyPattern = Regex("^[0-9a-f]{64}$")
    private val creationScopeName = Regex("^no_backup/creation-scope/([0-9a-f]{64})\\.(?:creation-record\\.json(?:\\.tmp|\\.bak)?|control-recovery-program\\.json)$")
    private fun creationScopeNames(key: String) = listOf(
        "no_backup/creation-scope/$key.creation-record.json",
        "no_backup/creation-scope/$key.creation-record.json.tmp",
        "no_backup/creation-scope/$key.creation-record.json.bak",
        "no_backup/creation-scope/$key.control-recovery-program.json",
    )

    /** Move rank of a userRestart entry: control lineage → pin → creation records → shared family (I0-4). */
    private fun restartRank(rel: String): Int = when {
        rel.startsWith("no_backup/") && rel.count { it == '/' } == 1 && controlLineageNames.any { it.matches(rel.removePrefix("no_backup/")) } -> 0
        rel == PIN -> 1
        creationScopeName.matches(rel) -> 2
        rel.startsWith("no_backup/") -> throw IllegalArgumentException("restart_path")
        else -> 3
    }
    private val staging = Regex("^\\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.staging$")
    private val lock = Any()

    /** Test seam only: called at each begin step ("hashed", "staged", "manifestWritten"); throwing simulates a
     * process death at that point. Null in production. */
    @Volatile internal var beginStepForTest: ((String) -> Unit)? = null

    private var startupEngine: java.lang.ref.WeakReference<Any>? = null
    private var startupObservation: StartupObservation? = null
    private var releasedObservation: StartupObservation? = null
    private var decisionObservation: DecisionObservation? = null

    private data class DecisionObservation(
        val candidates: List<String>,
        val wire: String,
        val sources: String?,
        val legacy: Map<String, Pair<Long, String>?>?,
    )

    /** Private native proof of what the original process actually inspected. */
    data class StartupObservation internal constructor(
        val wire: String,
        val sharedDbIdentity: String,
    )

    fun startupObservation(engine: Any): StartupObservation? = synchronized(lock) {
        if (processFence || startupEngine?.get() !== engine) null else releasedObservation
    }
    /** Test seam only: called after each unit is renamed into the quarantine; throwing simulates a process death
     * between two units. Null in production. */
    @Volatile internal var moveStepForTest: ((String) -> Unit)? = null

    /** Process-wide (every engine of this process): the startup T2/T3 step has not finished normally. Set
     * fail-closed BEFORE T2 and cleared only after a completed (or no-op) decision. */
    @Volatile internal var processFence = false

    // Admission is separate from the file inspection monitor. A waiting foreground
    // entry must allow already admitted workers to finish their reads and writes.
    private val workerAdmission = Any()
    private val activeWorkers = mutableSetOf<WorkerAdmission>()
    private var sharedWorkOpen = false
    private val constructingWorker = ThreadLocal<WorkerAdmission>()
    private class FenceWaiter(val engine: Any, val ticket: String = UUID.randomUUID().toString()) {
        var wake: ((String) -> Unit)? = null
        var reclaimSeen = 0L
    }
    private val foregroundWaiters = mutableListOf<FenceWaiter>()
    private var fenceOwner: Any? = null
    private var orphanStorageRevision = 0L
    private val orphanedStorageOwners = mutableSetOf<String>()

    class WorkerAdmission internal constructor() : AutoCloseable {
        private var closed = false
        private var drains = 0
        private var releaseStarted = false
        private var nativeTail: ((() -> Unit) -> Unit)? = null

        fun <T> constructEngine(body: () -> T): T {
            check(constructingWorker.get() == null)
            constructingWorker.set(this)
            return try { body() } finally { constructingWorker.remove() }
        }

        internal fun trackDrain(): () -> Unit = checkNotNull(tryTrackOperation())

        /** A child of an admitted engine may finish even after a foreground waiter queues. */
        fun tryTrackOperation(): (() -> Unit)? = synchronized(this) {
            if (closed) return null
            drains++
            var pending = true
            val finished: () -> Unit = {
                synchronized(this) {
                    if (pending) {
                        pending = false
                        drains--
                        releaseIfDrained()
                    }
                }
            }
            finished
        }

        fun whileActive(action: () -> Unit) = synchronized(this) {
            if (!closed) action()
        }

        override fun close() = closeAfterNativeTail { drained -> drained() }

        fun closeAfterNativeTail(waitForTail: (() -> Unit) -> Unit) = synchronized(this) {
            if (!closed) {
                closed = true
                nativeTail = waitForTail
                releaseIfDrained()
            }
        }

        private fun releaseIfDrained() {
            if (closed && drains == 0 && !releaseStarted) {
                releaseStarted = true
                checkNotNull(nativeTail).invoke {
                    if (synchronized(workerAdmission) { activeWorkers.remove(this) }) wakeForeground()
                }
            }
        }
    }

    fun trackConstructingWorkerDrain(): (() -> Unit)? = constructingWorker.get()?.trackDrain()

    /** Admits an actual native worker before it can create a Flutter engine. */
    fun tryAdmitWorker(): WorkerAdmission? = reserveWriter(requireOpen = false)

    private fun reserveWriter(requireOpen: Boolean): WorkerAdmission? = synchronized(workerAdmission) {
        if (foregroundWaiters.isNotEmpty() || processFence || requireOpen && !sharedWorkOpen) return null
        WorkerAdmission().also { activeWorkers.add(it) }
    }

    /** Called off the main thread. The provisional member prevents a foreground
     * fence from overtaking the disk check. Rejection releases that same slot. */
    fun tryAdmitSharedWorker(context: Context): WorkerAdmission? = checkedWriter(context, requireOpen = false)

    fun tryAdmitSharedWriter(context: Context): WorkerAdmission? = checkedWriter(context, requireOpen = true)

    private fun checkedWriter(context: Context, requireOpen: Boolean): WorkerAdmission? {
        val admission = reserveWriter(requireOpen) ?: return null
        var approved = false
        try {
            approved = synchronized(lock) { manifests(context).all { it.getString("state") == "complete" } }
            return if (approved) admission else null
        } catch (_: Exception) {
            return null
        } finally {
            if (!approved) admission.close()
        }
    }

    private fun ready(waiter: FenceWaiter): Boolean = activeWorkers.isEmpty() &&
        fenceOwner == null && foregroundWaiters.firstOrNull() === waiter

    private fun nextWake(waiter: FenceWaiter): String? = when {
        ready(waiter) -> "ready"
        foregroundWaiters.firstOrNull() === waiter && orphanedStorageOwners.isNotEmpty() &&
            waiter.reclaimSeen != orphanStorageRevision -> {
            waiter.reclaimSeen = orphanStorageRevision
            "reclaim"
        }
        else -> null
    }

    internal fun workerStorageOrphaned(owner: String) {
        synchronized(workerAdmission) {
            if (orphanedStorageOwners.add(owner)) orphanStorageRevision++
        }
        wakeForeground()
    }

    internal fun workerStorageReclaimed(owner: String) {
        synchronized(workerAdmission) { orphanedStorageOwners.remove(owner) }
    }

    private fun wakeForeground() {
        val wake = synchronized(workerAdmission) {
            val head = foregroundWaiters.firstOrNull()
            val callback = head?.wake
            val result = if (head != null && callback != null) nextWake(head) else null
            if (head != null && callback != null && result != null) {
                head.wake = null
                callback to result
            } else {
                null
            }
        }
        wake?.let { (callback, result) -> callback(result) }
    }

    internal fun detachForeground(engine: Any, fileQueueDrained: Boolean = false) {
        val abandoned = synchronized(workerAdmission) {
            if (fileQueueDrained && fenceOwner === engine) fenceOwner = null // incomplete F6 stays fenced
            foregroundWaiters.firstOrNull { it.engine === engine }?.also { foregroundWaiters.remove(it) }
        }
        abandoned?.wake?.invoke("detached")
        if (fileQueueDrained) synchronized(lock) {
            historyCaptures.filterValues { it.engine === engine }.forEach { (id, capture) ->
                releaseHistoryLocked(id, capture)
            }
        }
        wakeForeground()
    }

    internal fun awaitCommunityFence(engine: Any, arguments: Any?, wake: (String) -> Unit) {
        val args = requireArgumentMap("transferAwaitCommunityFence", arguments)
        if (args.keys != setOf("ticket") || args["ticket"] !is String) {
            throw ChannelArgumentsInvalid("transferAwaitCommunityFence", "ticket")
        }
        val answer = synchronized(workerAdmission) {
            val waiter = foregroundWaiters.firstOrNull { it.engine === engine && it.ticket == args["ticket"] }
            if (waiter == null || waiter.wake != null) "detached"
            else nextWake(waiter) ?: run { waiter.wake = wake; null }
        }
        if (answer != null) wake(answer)
    }

    private fun fenceCommunity(engine: Any?, isAttached: () -> Boolean): Any? = synchronized(lock) {
        synchronized(workerAdmission) {
            check(isAttached()) { "transfer_foreground_detached" }
            val waiter = foregroundWaiters.firstOrNull { it.engine === engine }
            val occupied = fenceOwner != null && fenceOwner !== engine
            if (activeWorkers.isNotEmpty() || occupied ||
                (foregroundWaiters.isNotEmpty() && foregroundWaiters.first() !== waiter)) {
                checkNotNull(engine)
                val pending = waiter ?: FenceWaiter(engine).also { foregroundWaiters.add(it) }
                return mapOf("ticket" to pending.ticket)
            }
            if (waiter != null) foregroundWaiters.remove(waiter)
            fenceOwner = engine
            processFence = true
            sharedWorkOpen = false
            startupEngine = engine?.let { java.lang.ref.WeakReference(it) }
            startupObservation = null
            releasedObservation = null
            decisionObservation = null
            null
        }
    }

    private fun releaseCommunityFence(context: Context, engine: Any?, allowSharedWork: Boolean) {
        synchronized(lock) {
            synchronized(workerAdmission) {
                check(fenceOwner === engine) { "transfer_foreground_foreign" }
            }
            if (allowSharedWork) {
                val observed = checkNotNull(decisionObservation) { "transfer_observation_required" }
                verifyDecisionObservation(context, observed)
                check(manifests(context).all { it.getString("state") == "complete" }) { "quarantine_still_open" }
            }
            synchronized(workerAdmission) {
                // Detach can abandon the owner while the disk check is running.
                check(fenceOwner === engine) { "transfer_foreground_foreign" }
                if (processFence && engine != null && startupEngine?.get() === engine) {
                    releasedObservation = startupObservation
                }
                startupObservation = null
                decisionObservation = null
                fenceOwner = null
                sharedWorkOpen = allowSharedWork
                processFence = false
            }
        }
        wakeForeground()
    }

    /** A community family open is allowed only with no unfinished quarantine on disk and no process fence.
     * An unreadable quarantine inventory is not "none": it refuses. */
    fun communityOpenAllowed(context: Context): Boolean = synchronized(lock) {
        if (processFence) return@synchronized false
        try { manifests(context).none { it.getString("state") != "complete" } } catch (_: Exception) { false }
    }

    internal fun dataRoot(context: Context): File = File(context.applicationInfo.dataDir).canonicalFile

    /** The Dart-generated shared family path, confined to the four supported roots; never a caller-chosen escape. */
    internal fun shared(context: Context, rel: String): File {
        require(relative.matches(rel) && rel.split('/').none { it == "." || it == ".." } && roots.any { rel.startsWith(it) }) { "transfer_path" }
        val root = dataRoot(context)
        val file = File(root, rel)
        require(file.absoluteFile.normalize().path.startsWith(root.path + File.separator)) { "transfer_path" }
        return file
    }

    internal fun namespace(context: Context): File = File(context.applicationContext.noBackupFilesDir.canonicalFile, NAMESPACE)

    /** A userRestart no_backup entry, by its exact name only; the result stays inside noBackupFilesDir with no link
     * on the way (the `no_backup/` prefix is the data-root-relative spelling of that directory). */
    internal fun restartOwned(context: Context, rel: String): File {
        require(relative.matches(rel) && restartRank(rel) < 3) { "restart_path" }
        val noBackup = context.applicationContext.noBackupFilesDir.canonicalFile
        if (File(dataRoot(context), "no_backup").canonicalFile != noBackup) {
            // The historical framework spelling is usable only after proving the same root identity.
            require(RecoveryReadStorage(context).historicalRootIsAlias(RecoveryReadStorage.Root.NO_BACKUP)) { "restart_path" }
        }
        return StoragePaths.within(noBackup, File(noBackup, rel.removePrefix("no_backup/")))
    }

    /** The file an entry names under its manifest's route: no_backup names exist only for userRestart. */
    private fun entry(context: Context, rel: String, route: String): File =
        if (route == ROUTE_USER_RESTART && rel.startsWith("no_backup/")) restartOwned(context, rel) else shared(context, rel)

    /** The read state of one no_backup restart entry: a plain readable file or absent; anything else unreadable. */
    private fun readRestart(context: Context, rel: String): TransferRead = try {
        val file = restartOwned(context, rel)
        when {
            isLink(file) -> TransferRead.UNREADABLE
            !file.exists() -> TransferRead.ABSENT
            file.isFile && file.canRead() -> TransferRead.PRESENT
            else -> TransferRead.UNREADABLE
        }
    } catch (_: Exception) { TransferRead.UNREADABLE }

    private fun isLink(file: File): Boolean = StoragePaths.isLink(file)

    private fun prefsName(rel: String): String? =
        if (rel.startsWith("shared_prefs/") && rel.endsWith(".xml")) rel.removePrefix("shared_prefs/").removeSuffix(".xml") else null

    /** One shared family entry: (state, bytes). Prefs files count by CONTENT (an empty map is no shared content). */
    internal fun readShared(
        context: Context,
        rel: String,
        source: RecoveryReadStorage = RecoveryReadStorage(context),
    ): Pair<TransferRead, Long?> = try {
        shared(context, rel)
        val (root, name) = when (rel.substringBefore('/')) {
            "databases" -> RecoveryReadStorage.Root.DATABASES to rel.substringAfter('/')
            "files" -> RecoveryReadStorage.Root.FILES to rel.substringAfter('/')
            "app_flutter" -> RecoveryReadStorage.Root.FLUTTER to rel.substringAfter('/')
            else -> RecoveryReadStorage.Root.DATA to rel
        }
        val pref = prefsName(rel)
        val bytes = if (rel == "app_flutter/community_capture_retry.json.events-v1") {
            source.treeSize(root, name, directoryOnly = true)
        } else {
            source.size(root, name)
        }
        when {
            bytes == null -> TransferRead.ABSENT to null
            pref != null && !sharedPrefsHaveEntries(source, rel) -> TransferRead.ABSENT to null
            else -> TransferRead.PRESENT to bytes
        }
    } catch (error: RecoverySourceFailure) {
        throw error
    } catch (_: Exception) {
        TransferRead.UNREADABLE to null
    }

    private fun readOrdinaryShared(
        context: Context, rel: String, source: RecoveryReadStorage, legacy: PersonalLoginWork.LegacyFamily?,
    ): Pair<TransferRead, Long?> {
        if (rel != PersonalLoginWork.LEGACY_PATH) return readShared(context, rel, source)
        return try {
            val family = legacy ?: PersonalLoginWork.readLegacyFamily(source)
            if (family.backupValues != null) return TransferRead.ABSENT to null
            val bytes = family.base ?: return TransferRead.ABSENT to null
            val values = PersonalLoginWork.parsePrefs(bytes)
            if (PersonalLoginWork.onlyLegacyPersonal(values)) TransferRead.ABSENT to null
            else TransferRead.PRESENT to bytes.size.toLong()
        } catch (error: RecoverySourceFailure) {
            throw error
        } catch (_: Exception) {
            TransferRead.UNREADABLE to null
        }
    }

    private fun sharedPrefsHaveEntries(source: RecoveryReadStorage, relative: String): Boolean {
        val root = RecoveryReadStorage.Root.DATA
        // SharedPreferences treats its backup as committed. Inspect it from
        // the source descriptor without letting the loader restore either file.
        val bytes = source.bytes(root, "$relative.bak", 32 * 1024 * 1024)
            ?: source.bytes(root, relative, 32 * 1024 * 1024)
            ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        val parser = android.util.Xml.newPullParser()
        parser.setInput(bytes.inputStream(), null)
        require(parser.nextTag() == org.xmlpull.v1.XmlPullParser.START_TAG && parser.name == "map")
        var present = false
        while (parser.next() != org.xmlpull.v1.XmlPullParser.END_DOCUMENT) {
            if (parser.eventType == org.xmlpull.v1.XmlPullParser.START_TAG && parser.depth == 2) {
                require(parser.getAttributeValue(null, "name") != null)
                present = true
            }
        }
        return present
    }

    private fun tree(dir: File): List<File> {
        val out = mutableListOf<File>()
        for (child in dir.listFiles() ?: throw java.io.IOException("unreadable directory")) {
            require(!isLink(child)) { "transfer_link" }
            if (child.isDirectory) out += tree(child) else { require(child.isFile); out += child }
        }
        return out.sortedBy { it.path }
    }

    /** Test seam only: runs after the incarnation copy and before the original is read again (a writer). */
    @Volatile internal var afterIncarnationCopyForTest: (() -> Unit)? = null

    private const val INCARNATION_COPY_PREFIX = "transfer-incarnation-"

    /** Copies left by a process that died inside [incarnation] (its `finally` never ran). Every incarnation copy is
     * made under [lock] and removed before the lock is released, so any copy present when the lock is held belongs
     * to a dead process. Links are removed as names, never followed. Called at the start of every incarnation read
     * (T2 evidence runs at every cold start). A failure propagates. */
    private fun sweepIncarnationCopies(context: Context) {
        val cache = context.cacheDir
        for (entry in cache.listFiles() ?: throw java.io.IOException("cache inventory")) {
            if (!entry.name.startsWith(INCARNATION_COPY_PREFIX)) continue
            if (!isLink(entry) && entry.isDirectory) for (f in entry.listFiles() ?: throw java.io.IOException("cache inventory")) {
                check(!f.isDirectory || isLink(f)) { "incarnation_copy_unknown_entry" }
                check(f.delete()) { "incarnation_copy_cleanup" }
            }
            check(entry.delete()) { "incarnation_copy_cleanup" }
        }
    }

    /** The copied community.db `meta.db_incarnation`, read from a TEMPORARY COPY only (no WAL/SHM ever
     * created next to the original or the quarantined bytes). Unreadable is reported, never folded to empty. */
    internal fun incarnation(context: Context, dbRel: String = "databases/community.db"): JSONObject = communityRead(context, dbRel).incarnation

    /** One read of the copied community family: `sharedDbIncarnation` and the raw `creationReceipt` rows. */
    internal data class CommunityRead(
        val incarnation: JSONObject,
        val receipt: JSONObject,
        val rows: JSONObject,
        val sharedDbIdentity: String? = null,
    )

    /**
     * Both values come from ONE temporary copy and ONE connection. The original family (base, `-wal`, `-journal`)
     * must hash the same before and after the copy, and every copied part must hash like its original (size alone
     * does not prove it: a WAL is rewritten at the same size); a change while copying makes BOTH unreadable,
     * never absent. The original is never opened.
     *
     * `communityRows` (design v4.5 B′) carries raw rows, never judged here: `authorityTable`, every
     * `auth_authority` row with id=1, every `deletion_pending:*` meta row and (D274-O3, C-2) every
     * `meta.creation_receipt` value, each value as a typed envelope
     * ([envelope]). Its state is `absent` only when the original community.db does not exist, `unreadable` when the
     * copy, the open, the integrity check or a row query failed, else `present`. Raw rows hold account identifiers:
     * nothing here logs them.
     */
    internal fun communityRead(context: Context, dbRel: String = "databases/community.db"): CommunityRead = synchronized(lock) {
        fun inc(state: TransferRead, value: String?, reason: String) =
            JSONObject().put("state", state.wire).put("value", value ?: JSONObject.NULL).put("reason", reason)
        fun rows(state: TransferRead, values: JSONArray? = null) =
            JSONObject().put("state", state.wire).put("rows", values ?: JSONObject.NULL)
        fun unobservedRows(state: TransferRead) = JSONObject().put("state", state.wire)
            .put("authorityTable", JSONObject.NULL).put("authority", JSONObject.NULL)
            .put("deletionPending", JSONObject.NULL).put("creationReceipt", JSONObject.NULL)
        val unreadable = CommunityRead(inc(TransferRead.UNREADABLE, null, "read"), rows(TransferRead.UNREADABLE), unobservedRows(TransferRead.UNREADABLE))
        shared(context, dbRel)
        if (dbRel.substringBefore('/') != "databases") {
            throw RecoverySourceFailure(RecoverySourceFailure.Kind.unsafePath)
        }
        try {
            sweepIncarnationCopies(context)
            RecoveryReadStorage(context).sqlite(
                RecoveryReadStorage.Root.DATABASES,
                dbRel.substringAfter('/'),
                afterCopy = afterIncarnationCopyForTest,
            ) { copy ->
                if (copy == null) return@sqlite CommunityRead(inc(TransferRead.ABSENT, null, "noSharedDb"), rows(TransferRead.ABSENT), unobservedRows(TransferRead.ABSENT))
                SQLiteDatabase.openDatabase(copy.file.path, null, SQLiteDatabase.OPEN_READWRITE, android.database.DatabaseErrorHandler { }).use { sql ->
                sql.rawQuery("PRAGMA quick_check", null).use { require(it.moveToFirst() && it.getString(0) == "ok" && !it.moveToNext()) }
                val incarnation = try {
                    sql.rawQuery("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='meta'", null).use {
                        require(it.moveToFirst() && it.getInt(0) == 1)
                    }
                    sql.rawQuery("SELECT value FROM meta WHERE key='db_incarnation'", null).use { row ->
                        if (!row.moveToFirst()) inc(TransferRead.ABSENT, null, "read")
                        else {
                            require(row.getType(0) == android.database.Cursor.FIELD_TYPE_STRING)
                            val value = row.getString(0)
                            require(!row.moveToNext() && value != null && uuid.matches(value))
                            inc(TransferRead.PRESENT, value, "read")
                        }
                    }
                } catch (_: Exception) { inc(TransferRead.UNREADABLE, null, "read") }
                val raw = try {
                    val receipt = JSONArray()
                    sql.rawQuery("SELECT value FROM meta WHERE key='creation_receipt'", null).use { cursor ->
                        while (cursor.moveToNext()) receipt.put(envelope(cursor, 0))
                    }
                    rows(TransferRead.PRESENT, receipt)
                } catch (_: Exception) {
                    rows(TransferRead.UNREADABLE)
                }
                    val communityRows = try { rawCommunityRows(sql) } catch (_: Exception) { unobservedRows(TransferRead.UNREADABLE) }
                    CommunityRead(incarnation, raw, communityRows, copy.baseIdentity)
                }
            }
        } catch (error: RecoverySourceFailure) {
            throw error
        } catch (_: Exception) {
            unreadable
        }
    }

    /** The raw rows of `communityRows` (state present). Queries are the design's text (I0-5 v4.5). */
    private fun rawCommunityRows(sql: SQLiteDatabase): JSONObject {
        val table = sql.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'", null).use { it.moveToFirst() }
        val authority = JSONArray()
        if (table) sql.rawQuery("SELECT * FROM auth_authority WHERE id=1", null).use { c ->
            while (c.moveToNext()) authority.put(JSONObject().apply { for (i in 0 until c.columnCount) put(c.getColumnName(i), envelope(c, i)) })
        }
        val pending = JSONArray()
        sql.rawQuery("SELECT key, value FROM meta WHERE substr(key,1,17)='deletion_pending:'", null).use { c ->
            while (c.moveToNext()) {
                check(c.getType(0) == android.database.Cursor.FIELD_TYPE_STRING) { "community_rows_key" }
                pending.put(JSONObject().put("key", c.getString(0)).put("value", envelope(c, 1)))
            }
        }
        // D274-O3 (C-2): the raw creation receipt row(s); Dart judges the C row with its one F1 reader.
        val receipt = JSONArray()
        sql.rawQuery("SELECT value FROM meta WHERE key='creation_receipt'", null).use { c -> while (c.moveToNext()) receipt.put(envelope(c, 0)) }
        return JSONObject().put("state", TransferRead.PRESENT.wire).put("authorityTable", table).put("authority", authority)
            .put("deletionPending", pending).put("creationReceipt", receipt)
    }

    /** One SQLite value with its storage class (Cursor.getType), so Dart rebuilds the type sqflite would return. */
    private fun envelope(c: android.database.Cursor, i: Int): JSONObject = when (c.getType(i)) {
        android.database.Cursor.FIELD_TYPE_INTEGER -> JSONObject().put("t", "int").put("v", c.getLong(i))
        android.database.Cursor.FIELD_TYPE_STRING -> JSONObject().put("t", "text").put("v", c.getString(i))
        android.database.Cursor.FIELD_TYPE_NULL -> JSONObject().put("t", "null").put("v", JSONObject.NULL)
        android.database.Cursor.FIELD_TYPE_FLOAT -> JSONObject().put("t", "real").put("v", c.getDouble(i))
        android.database.Cursor.FIELD_TYPE_BLOB -> JSONObject().put("t", "blob").put("v", android.util.Base64.encodeToString(c.getBlob(i), android.util.Base64.NO_WRAP))
        else -> error("community_rows_type")
    }

    /** `transferSweepTemporaryCopies` (v4.5): the local data wipe removes copies a dead process left. Under [lock], so
     * a copy a live read is using is never removed. */
    fun sweepTemporaryCopies(context: Context) = synchronized(lock) { sweepIncarnationCopies(context) }

    private fun manifests(
        context: Context,
        source: RecoveryReadStorage = RecoveryReadStorage(context),
    ): List<JSONObject> {
        val root = RecoveryReadStorage.Root.NO_BACKUP
        val names = source.names(root, NAMESPACE) ?: return emptyList()
        return names.mapNotNull { name ->
            val relative = "$NAMESPACE/$name"
            val children = source.names(root, relative)
                ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            if (staging.matches(name)) return@mapNotNull null
            require(uuid.matches(name)) { "quarantine_unknown_entry" }
            for (child in children) source.treeSize(root, "$relative/$child")
            val bytes = source.bytes(root, "$relative/manifest.json", 32 * 1024 * 1024)
                ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            parse(bytes.decodeToString(), name).also { validateHistoryMovePaths(context, it) }
        }
    }

    internal fun parse(text: String, id: String): JSONObject {
        val m = JSONObject(text)
        val version = m.get("formatVersion")
        val history = version == 2
        val fields = setOf("formatVersion", "quarantineId", "route", "content", "reason", "state", "files", "sharedDbIncarnation", "keys", "createdAtMs")
        require(m.keys().asSequence().toSet() == (if (history) fields + "sourceRef" else fields))
        require((version == FORMAT || history) && m.getString("quarantineId") == id)
        val route = m.getString("route")
        require(route in transferRoutes + ROUTE_USER_RESTART && m.getString("content") in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        val reason = m.getString("reason")
        require((if (history) reason in historyRestartReasons else reason == reasonFor(route)) &&
            m.getString("state") in setOf("moving", "keysRecorded", "complete"))
        if (history) require(uuid.matches(id) && route == ROUTE_USER_RESTART && m.get("sourceRef") is String &&
            RestartRequest.sourceRefPattern.matches(m.getString("sourceRef")) && m.getString("content") == "sharedFiles")
        val files = m.getJSONArray("files")
        var lastRank = 0
        val keys = mutableSetOf<String>()
        val paths = mutableSetOf<String>()
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            require(f.keys().asSequence().toSet() == setOf("path", "bytes", "sha256", "moveAs"))
            require(f.getLong("bytes") >= 0 && Regex("^[0-9a-f]{64}$").matches(f.getString("sha256")) && relative.matches(f.getString("path")))
            require(relative.matches(f.getString("moveAs")))
            if (route == ROUTE_USER_RESTART) {
                // userRestart: the exact §2.2 names, in move order, one community key; a no_backup entry is a file.
                require(m.getString("content") == "sharedFiles")
                val path = f.getString("path")
                val rank = restartRank(path)
                if (history) {
                    require(paths.add(path)) { "restart_history_file" }
                    if (rank == 0) {
                        val allowedRank0 = when (reason) {
                            HISTORY_RESTART -> path == "no_backup/campaign_control_recovery_v1.json"
                            UNBOUND_LEGACY_RESTART -> controlFamily.matches(path)
                            else -> false
                        }
                        require(allowedRank0) { "restart_history_file" }
                    }
                }
                require(rank >= lastRank) { "restart_order" }
                lastRank = rank
                if (rank < 3) require(f.getString("moveAs") == path)
                creationScopeName.matchEntire(path)?.let { keys += it.groupValues[1] }
            }
        }
        require(keys.size <= 1) { "restart_key" }
        return m
    }

    /** `transferEvidence` v3 (wire fixed in the F6 interface section). */
    fun evidence(context: Context, sharedFiles: List<String>): JSONObject = evidence(context, sharedFiles, null)

    private fun evidence(context: Context, sharedFiles: List<String>, engine: Any?): JSONObject =
        readEvidence(context, sharedFiles, engine).wire

    private data class EvidenceRead(val wire: JSONObject, val legacy: PersonalLoginWork.LegacyFamily?)

    private fun readEvidence(context: Context, sharedFiles: List<String>, engine: Any?): EvidenceRead = synchronized(lock) {
        val participates = engine != null && startupEngine?.get() === engine && processFence
        if (participates) {
            startupObservation = null
            decisionObservation = null
        }
        val source = RecoveryReadStorage(context)
        val list = manifests(context, source)
        val active = list.filterNot(::isCompleteLegacyTransfer)
        val open = list.filter { it.getString("state") != "complete" }
        require(open.size <= 1) { "quarantine_multiple_open" }
        if (open.any(::ownsLegacyFamily)) PersonalLoginWork.requireNoLegacyCompanions(source)
        val legacy = if (PersonalLoginWork.LEGACY_PATH in sharedFiles) PersonalLoginWork.readLegacyFamily(source) else null
        val files = JSONObject()
        for (rel in sharedFiles) {
            val (state, bytes) = readOrdinaryShared(context, rel, source, legacy)
            files.put(rel, JSONObject().put("state", state.wire).put("bytes", bytes ?: JSONObject.NULL))
        }
        val native = TransferDecisive.reader?.let { reader ->
            try { reader.read(context) } catch (error: RecoverySourceFailure) { throw error } catch (_: Exception) { null }
        } ?: NativeDecisive(TransferRead.UNREADABLE, TransferRead.UNREADABLE, TransferRead.UNREADABLE, TransferLedger.UNREADABLE)
        val owner = OwnerTransfer.reader
        fun ownerRead(read: (OwnerTransferReader) -> TransferRead): TransferRead =
            owner?.let { try { read(it) } catch (error: RecoverySourceFailure) { throw error } catch (_: Exception) { TransferRead.UNREADABLE } } ?: TransferRead.UNREADABLE
        val quarantine = when {
            open.isNotEmpty() -> JSONObject().put("state", "inProgress").put("id", open[0].getString("quarantineId")).put("phase", open[0].getString("state"))
            active.isNotEmpty() -> JSONObject().put("state", "complete").put("id", active.maxByOrNull { it.getLong("createdAtMs") }!!.getString("quarantineId")).put("phase", JSONObject.NULL)
            else -> JSONObject().put("state", "none").put("id", JSONObject.NULL).put("phase", JSONObject.NULL)
        }
        val community = communityRead(context)
        val restarts = list.filter { it.getString("route") == ROUTE_USER_RESTART }
        val openRestart = restarts.filter { it.getString("state") != "complete" }
        val userRestart = when {
            openRestart.isNotEmpty() -> JSONObject().put("state", "inProgress").put("id", openRestart[0].getString("quarantineId"))
            restarts.isNotEmpty() -> JSONObject().put("state", "complete").put("id", restarts.maxByOrNull { it.getLong("createdAtMs") }!!.getString("quarantineId"))
            else -> JSONObject().put("state", "none").put("id", JSONObject.NULL)
        }
        val response = JSONObject()
            .put("version", 3)
            .put("sharedFiles", files)
            .put("decisive", JSONObject()
                .put("nativeControlFamily", native.nativeControlFamily.wire)
                .put("ownerCreationRecord", ownerRead { it.creationRecordFamily(context) }.wire)
                .put("attestationSequence", native.attestationSequence.wire)
                .put("nativeWorkState", native.nativeWorkState.wire))
            .put("ledger", native.ledger.wire)
            .put("quarantine", quarantine)
            .put("sharedDbIncarnation", community.incarnation)
            .put("creationReceipt", community.receipt)
            .also { response ->
                val identity = community.sharedDbIdentity
                if (participates && identity != null) {
                    startupObservation = StartupObservation(response.toString(), identity)
                }
            }
            .put("userRestart", userRestart)
            .put("communityRows", community.rows)
        EvidenceRead(response, legacy).also {
            if (participates) decisionObservation = captureDecisionObservation(context, sharedFiles, it)
        }
    }

    private fun captureDecisionObservation(
        context: Context, candidates: List<String>, read: EvidenceRead = readEvidence(context, candidates, null),
    ): DecisionObservation {
        val states = read.wire.getJSONObject("sharedFiles")
        val readable = candidates.none { states.getJSONObject(it).getString("state") == TransferRead.UNREADABLE.wire }
        val files = if (readable) describeSources(context, "decisiveAbsent", candidates, read.legacy).toString() else null
        return DecisionObservation(candidates.toList(), read.wire.toString(), files, read.legacy?.fingerprints)
    }

    private fun verifyDecisionObservation(context: Context, observed: DecisionObservation) {
        if (captureDecisionObservation(context, observed.candidates) != observed) {
            throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        }
    }

    private fun mutateObserved(context: Context, engine: Any?, mutate: () -> Unit): Nothing? = synchronized(lock) {
        val observed = decisionObservation.takeIf { engine != null && startupEngine?.get() === engine && processFence }
        observed?.let { verifyDecisionObservation(context, it) }
        mutate()
        if (observed != null) {
            decisionObservation = afterMutationStarts { captureDecisionObservation(context, observed.candidates) }
        }
        null
    }

    // changedFamily on the channel permits a same-start reread only when this
    // operation can vouch that it did not publish or start a move.
    private inline fun <T> afterMutationStarts(action: () -> T): T = try {
        action()
    } catch (error: RecoverySourceFailure) {
        if (error.kind == RecoverySourceFailure.Kind.changedFamily) {
            throw TransferMutationObservationChanged(error)
        }
        throw error
    }

    internal class TransferMutationObservationChanged(cause: RecoverySourceFailure) :
        IllegalStateException("transfer_input_changed_after_mutation_started", cause)

    /**
     * I0-2, meaning changed by D274-R1-BLANKS-DECISION §C ("one restart, one genesis"): the GENESIS PERMISSION of
     * a user restart — a complete userRestart manifest that moved the native control family exists AND that
     * id's genesis record ([restartGenesisState]) is not `consumed`. More than one such manifest, or any read
     * failure, throws (never folded to false or true). Native asks this for its fresh-genesis rule only.
     *
     * The FACT "this installation was restarted by the user" is a different value with a different source: the
     * evidence `userRestart` (manifests only, [evidence]) that T2 reads so a restarted phone is never taken for a
     * transferred-in one. It stays `complete` after the genesis is consumed.
     */
    fun completeUserRestart(context: Context): Boolean = restartGenesisTarget(context) != null

    /** Completed restart history survives consumption of the one genesis permission. */
    fun hasUserRestartHistory(context: Context): Boolean = synchronized(lock) {
        manifests(context).any { it.getString("route") == ROUTE_USER_RESTART && it.getString("state") == "complete" }
    }

    fun noRestartOrTransferHistory(context: Context): Boolean = synchronized(lock) {
        manifests(context).none { !isCompleteLegacyTransfer(it) }
    }

    /** The id of the user restart whose genesis is still permitted (see [completeUserRestart]), or null. */
    fun restartGenesisTarget(context: Context): String? = synchronized(lock) {
        val open = manifests(context).filter(::isGenesisTarget).filter { m ->
            val id = m.getString("quarantineId")
            readGenesisIn(File(namespace(context), id), id) != RestartGenesis.CONSUMED
        }
        require(open.size <= 1) { "restart_genesis_multiple" }
        open.singleOrNull()?.getString("quarantineId")
    }

    // ---- genesis record (D274-R1-BLANKS-DECISION §C) -------------------------------------------------------------
    // `no_backup/transfer-quarantine/<restartId>/genesis.json` = {"formatVersion":1,"quarantineId":<id>,
    // "state":"started"|"consumed"}, exactly these keys. Written atomically (tmp + sync + rename + dir sync) and
    // read back; absent only when the folder listing has no such name. `started` → `consumed` only, never back.

    private const val GENESIS = "genesis.json"

    private fun isGenesisTarget(m: JSONObject): Boolean =
        m.getString("route") == ROUTE_USER_RESTART && m.getString("state") == "complete" &&
            (m.getString("reason") in historyRestartReasons ||
                m.getJSONArray("files").let { files -> (0 until files.length()).any { controlFamily.matches(files.getJSONObject(it).getString("path")) } })

    /** The quarantine folder of a genesis target; anything else (unknown id, T2 route, unfinished, no control
     * family moved) is refused. */
    private fun genesisDir(context: Context, id: String): File {
        require(uuid.matches(id)) { "restart_genesis_id" }
        val dir = File(namespace(context), id)
        require(!isLink(dir) && dir.isDirectory) { "restart_genesis_target" }
        require(isGenesisTarget(parse(File(dir, "manifest.json").readText(), id))) { "restart_genesis_target" }
        return dir
    }

    private fun readGenesisIn(dir: File, id: String): RestartGenesis {
        val names = dir.list() ?: throw java.io.IOException("restart genesis inventory")
        if (GENESIS !in names) return RestartGenesis.NONE
        val file = File(dir, GENESIS)
        require(!isLink(file) && file.isFile) { "restart_genesis_record" }
        val bytes = file.readBytes()
        require(JsonFiles.completeObject(bytes)) { "restart_genesis_record" }
        val m = JSONObject(String(bytes, Charsets.UTF_8))
        require(m.keys().asSequence().toSet() == setOf("formatVersion", "quarantineId", "state")) { "restart_genesis_record" }
        require(m.get("formatVersion") == 1 && m.get("quarantineId") == id) { "restart_genesis_record" }
        return when (m.get("state")) {
            "started" -> RestartGenesis.STARTED
            "consumed" -> RestartGenesis.CONSUMED
            else -> throw IllegalArgumentException("restart_genesis_record")
        }
    }

    private fun writeGenesis(dir: File, id: String, state: RestartGenesis) {
        val tmp = File(dir, "$GENESIS.tmp")
        require(!isLink(tmp) && (!tmp.exists() || tmp.isFile)) { "restart_genesis_record" }
        val bytes = JSONObject().put("formatVersion", 1).put("quarantineId", id).put("state", state.wire).toString().toByteArray()
        RandomAccessFile(tmp, "rw").use { raf -> raf.setLength(0); raf.write(bytes); raf.fd.sync() }
        AndroidStateIo.rename(tmp, File(dir, GENESIS))
        AndroidStateIo.syncDirectory(dir)
        check(readGenesisIn(dir, id) == state) { "restart_genesis_write" }
        historyStepForTest?.invoke("genesis_${state.wire}")
    }

    /** The genesis record of the user restart [id]: NONE (no record), STARTED or CONSUMED. Read failure throws. */
    fun restartGenesisState(context: Context, id: String): RestartGenesis = synchronized(lock) {
        readGenesisIn(genesisDir(context, id), id)
    }

    /** Native writes this right before the first genesis after the restart. NONE → STARTED; STARTED again is a
     * no-op (resumed genesis); CONSUMED is refused (never back). */
    fun markRestartGenesisStarted(context: Context, id: String) = synchronized(lock) {
        val dir = genesisDir(context, id)
        when (readGenesisIn(dir, id)) {
            RestartGenesis.NONE -> writeGenesis(dir, id, RestartGenesis.STARTED)
            RestartGenesis.STARTED -> Unit
            RestartGenesis.CONSUMED -> throw IllegalStateException("restart_genesis_consumed")
        }
    }

    /** Native writes this after the new family is durable and the pin stored. STARTED → CONSUMED; CONSUMED again is
     * a no-op; NONE is refused (`started` first). */
    fun markRestartGenesisConsumed(context: Context, id: String) = synchronized(lock) {
        val dir = genesisDir(context, id)
        when (readGenesisIn(dir, id)) {
            RestartGenesis.STARTED -> writeGenesis(dir, id, RestartGenesis.CONSUMED)
            RestartGenesis.CONSUMED -> Unit
            RestartGenesis.NONE -> throw IllegalStateException("restart_genesis_not_started")
        }
    }

    /** D274-O4 (orchestrator decision): native `get()`/`recover()` refuse with the non-sticky `StorageWait` while
     * this is true (design §2.3 "V4-3"). The confirmation record `<noBackupFilesDir>/sharing-restart/request.json`:
     * absent → false; `requested` → true; `applied`/`not_applied` → false; a read failure or a format violation
     * (exactly R2's reading, [RestartRequest]) → true. Read-only. Not used by the verdict port (the re-judge runs
     * while the record is `requested`). */
    fun restartRequestPending(context: Context): Boolean = RestartRequest.pending(context)

    /** I0-2 (K1 Q5): the native control may open only with no unfinished userRestart manifest on disk. An
     * unreadable inventory is not "none": it refuses. */
    fun controlOpenAllowed(context: Context): Boolean = synchronized(lock) {
        try { manifests(context).none { it.getString("route") == ROUTE_USER_RESTART && it.getString("state") != "complete" } } catch (_: Exception) { false }
    }

    private fun sha256(file: File): String = MessageDigest.getInstance("SHA-256").let { md ->
        file.inputStream().use { input -> val buffer = ByteArray(64 * 1024); while (true) { val n = input.read(buffer); if (n < 0) break; md.update(buffer, 0, n) } }
        md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun syncDir(dir: File) { runCatching { RandomAccessFile(dir, "r").use { it.fd.sync() } } }

    private fun writeManifest(dir: File, manifest: JSONObject) {
        val tmp = File(dir, "manifest.json.tmp")
        RandomAccessFile(tmp, "rw").use { raf -> raf.setLength(0); raf.write(manifest.toString().toByteArray()); raf.fd.sync() }
        check(tmp.renameTo(File(dir, "manifest.json"))) { "quarantine_manifest" }
        if (manifest.getString("reason") in historyRestartReasons) AndroidStateIo.syncDirectory(dir) else syncDir(dir)
    }

    /** The userRestart move list (design §2.2): the port's control lineage (exact names only), the pin, the four
     * creation-scope names of THE community store's key, then the Dart shared family (shared roots only). The
     * key Dart passes must be the key of `databases/community.db` (CreationScopeRecord rule): a personal DB's
     * record is never in this list. */
    private fun restartEntries(
        context: Context, content: String, communityKey: String, sharedFiles: List<String>,
        lineage: List<String> = RestartControl.controlLineage(context),
    ): List<String> {
        require(content == "sharedFiles") { "restart_content" }
        require(communityKeyPattern.matches(communityKey)) { "restart_community_key" }
        val community = CreationScopeRecord.canonicalize(File(dataRoot(context), "databases/community.db").path)
        require(CreationScopeRecord.keyFor(community) == communityKey) { "restart_community_key" }
        for (rel in lineage) require(relative.matches(rel) && restartRank(rel) == 0) { "restart_lineage_name" }
        for (rel in sharedFiles) shared(context, rel)
        val all = lineage + PIN + creationScopeNames(communityKey) + sharedFiles
        require(all.toSet().size == all.size) { "restart_duplicate" }
        return all
    }

    internal fun validateHistoryMovePaths(context: Context, manifest: JSONObject) {
        val reason = manifest.getString("reason")
        if (reason !in historyRestartReasons) return
        val family = RestartControl.sharedFamilyForRestart()
        val key = CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(File(dataRoot(context), "databases/$SHARED_DB").path))
        val rank0 = when (reason) {
            HISTORY_RESTART -> listOf("no_backup/campaign_control_recovery_v1.json")
            UNBOUND_LEGACY_RESTART -> listOf(
                "no_backup/campaign_control_v1.db",
                "no_backup/campaign_control_v1.db-journal",
                "no_backup/campaign_control_v1.db-shm",
                "no_backup/campaign_control_v1.db-wal",
            )
            else -> throw IllegalArgumentException("restart_history_reason")
        }
        val allowed = rank0 + PIN + creationScopeNames(key) + family
        val files = manifest.getJSONArray("files")
        val seenPaths = mutableSetOf<String>()
        var last = 0
        for (i in 0 until files.length()) {
            val file = files.getJSONObject(i)
            val path = file.getString("path")
            val moveAs = file.getString("moveAs")
            require(seenPaths.add(path)) { "restart_history_file" }
            val order = allowed.indexOf(moveAs)
            require(order >= last)
            last = order
            require(path == moveAs || moveAs == "app_flutter/community_capture_retry.json.events-v1" &&
                path.startsWith("$moveAs/") && path.count { it == '/' } == 2)
            if (!path.startsWith("no_backup/")) shared(context, path)
        }
    }

    private data class HistoryFingerprint(val sourceRef: String, val revision: String)
    private data class HistoryCapture(
        val engine: Any, val fingerprint: HistoryFingerprint, val kind: String,
        val directory: File,
    )

    private val historyCaptures = mutableMapOf<String, HistoryCapture>()
    private const val SHARED_DB = "community.db"
    private const val CAPTURE_RETRY = "community_capture_retry.json"
    private const val UNBOUND_FRESH_KIND = "unbound_fresh"
    private val absentFamilyKinds = setOf(
        SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN.wire,
        SharedHistoryCandidate.AbsentFamily.Kind.PLANNED_NONE.wire,
    )
    private val allowedHistoryReasons = setOf("control_family_lost", "legacy_adoption_in_progress")

    private fun expectedHistoryManifestReason(eligibility: String): String = when (eligibility) {
        RestartRequest.SHARED_HISTORY -> HISTORY_RESTART
        RestartRequest.UNBOUND_LEGACY -> UNBOUND_LEGACY_RESTART
        else -> throw IllegalArgumentException("restart_history_eligibility")
    }

    private fun readOwnerCreationRecord(context: Context): TransferRead {
        val reader = OwnerTransfer.reader ?: return TransferRead.UNREADABLE
        return try {
            val state = reader.creationRecordFamily(context)
            val key = CreationScopeRecord.keyFor(
                CreationScopeRecord.canonicalize(File(dataRoot(context), "databases/$SHARED_DB").path),
            )
            if (readRestart(context, "no_backup/creation-scope/$key.creation-record.json.tmp") != TransferRead.ABSENT ||
                readRestart(context, "no_backup/creation-scope/$key.creation-record.json.bak") != TransferRead.ABSENT) {
                TransferRead.UNREADABLE
            } else {
                state
            }
        } catch (_: Exception) {
            TransferRead.UNREADABLE
        }
    }

    /**
     * The original stays closed. An export is a normalized, independent copy for the Dart domain reader.
     * Identities, incarnation and sourceRef are read from the very same copy, including committed WAL.
     */
    private fun historyFingerprint(
        context: Context, candidate: SharedHistoryCandidate.AbsentFamily, exported: File? = null,
    ): HistoryFingerprint = historyFingerprint(
        context, "shared-history-v2", candidate.nativeRef, candidate.verifiedProbeFiles, exported,
    )

    private fun historyFingerprint(
        context: Context, candidate: SharedHistoryCandidate.UnboundFreshFamily, exported: File? = null,
    ): HistoryFingerprint = historyFingerprint(
        context, "unbound-legacy-v2", candidate.nativeRef, emptyMap(), exported,
    )

    private fun historyFingerprint(
        context: Context,
        domainTag: String,
        nativeRef: String,
        verifiedProbeFiles: Map<String, String>,
        exported: File? = null,
    ): HistoryFingerprint {
        val source = RecoveryReadStorage(context)
        PersonalLoginWork.requireNoLegacyCompanions(source)
        require(RestartRequest.sourceRefPattern.matches(nativeRef))
        val auxiliary = RestartControl.sharedFamilyForRestart().filter { rel ->
            rel !in setOf("databases/$SHARED_DB", "databases/$SHARED_DB-wal", "databases/$SHARED_DB-shm", "databases/$SHARED_DB-journal",
                "app_flutter/$CAPTURE_RETRY", "app_flutter/$CAPTURE_RETRY.events-v1")
        }
        val stability = JSONObject()
        val probes = verifiedProbeFiles.toMutableMap()
        for (rel in auxiliary) {
            val probeDigest = probes.remove(rel)
            if (probeDigest != null) {
                val observed = checkNotNull(source.fingerprint(RecoveryReadStorage.Root.DATA, rel))
                require(observed.second == probeDigest) { "restart_probe_changed" }
                stability.put(rel, observed.second)
                continue
            }
            val (state, _) = readShared(context, rel, source)
            require(state != TransferRead.UNREADABLE)
            if (state == TransferRead.ABSENT) continue
            // These writers may still hold a shared publish, capture retry or native issuance obligation.
            // A native size-only read cannot certify a terminal state.
            require(rel in setOf(
                "shared_prefs/community_native_work.xml",
                "shared_prefs/UserActionPublication.xml",
                "databases/$SHARED_DB.publish-lock",
            ))
            val observed = checkNotNull(source.fingerprint(RecoveryReadStorage.Root.DATA, rel))
            stability.put(rel, observed.second)
        }
        check(probes.isEmpty()) { "restart_probe_namespace" }
        stability.put("captureRetry", captureRetryFingerprint(source, exported))
        return source.sqlite(RecoveryReadStorage.Root.DATABASES, SHARED_DB) { copy ->
            val dbIdentity = if (copy == null) "absent" else {
                // Android's localized collation setup writes an android_metadata
                // row even when this connection only inspects a shared snapshot.
                val flags = SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.NO_LOCALIZED_COLLATORS
                SQLiteDatabase.openDatabase(copy.file.path, null, flags, android.database.DatabaseErrorHandler { }).use { sql ->
                    sql.rawQuery("PRAGMA quick_check", null).use {
                        require(it.moveToFirst() && it.getString(0) == "ok" && !it.moveToNext())
                    }
                    sql.rawQuery("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='meta'", null).use {
                        require(it.moveToFirst() && it.getInt(0) == 1)
                    }
                    val incarnation = sql.rawQuery("SELECT value FROM meta WHERE key='db_incarnation'", null).use { row ->
                        if (!row.moveToFirst()) {
                            val hasAuthorityTable = sql.rawQuery(
                                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='auth_authority'",
                                null,
                            ).use { table ->
                                require(table.moveToFirst())
                                table.getInt(0) > 0
                            }
                            if (hasAuthorityTable) {
                                sql.rawQuery("SELECT count(*) FROM auth_authority", null).use { count ->
                                    require(count.moveToFirst() && count.getInt(0) == 0)
                                }
                            }
                            "absent"
                        } else {
                            require(row.getType(0) == android.database.Cursor.FIELD_TYPE_STRING)
                            row.getString(0).also { require(uuid.matches(it) && !row.moveToNext()) }
                        }
                    }
                    if (exported != null) {
                        sql.rawQuery("PRAGMA journal_mode=DELETE", null).use { row ->
                            require(row.moveToFirst() && row.getString(0) == "delete")
                        }
                    }
                    "${copy.baseIdentity}:$incarnation"
                }.also { if (exported != null) copy.file.copyTo(File(exported, SHARED_DB)) }
            }
            val reference = digestText(JSONArray(listOf(domainTag, nativeRef, dbIdentity)).toString())
            val revision = digestText(JSONArray(listOf(reference, copy?.contentFingerprint, stability.toString())).toString())
            HistoryFingerprint(reference, revision)
        }
    }

    private fun captureRetryFingerprint(source: RecoveryReadStorage, exported: File?): JSONObject {
        val role = RecoveryReadStorage.Root.FLUTTER
        fun names(): List<String> = source.names(role).orEmpty().filter { it.startsWith(CAPTURE_RETRY) }.sorted()
        val slots = names()
        val events = "$CAPTURE_RETRY.events-v1"
        require(slots.all { it == CAPTURE_RETRY || it == events }) { "restart_capture_retry_publication" }
        val rows = if (events in slots) checkNotNull(source.names(role, events)).sorted() else emptyList()
        require(rows.size <= 512 && rows.all { Regex("$U[.]json").matches(it) })
        val files = slots.filter { it == CAPTURE_RETRY } + rows.map { "$events/$it" }
        val fingerprints = JSONObject()
        for (name in files) {
            val bytes = checkNotNull(source.bytes(role, name, 512 * 1024))
            val hash = MessageDigest.getInstance("SHA-256").digest(bytes)
            fingerprints.put(name, hash.joinToString("") { "%02x".format(it) })
            if (exported != null) {
                val target = File(exported, name)
                check(target.parentFile!!.isDirectory || target.parentFile!!.mkdirs())
                target.writeBytes(bytes)
            }
            check(checkNotNull(source.bytes(role, name, 512 * 1024)).contentEquals(bytes))
        }
        check(names() == slots)
        if (events in slots) check(source.names(role, events)?.sorted() == rows)
        return fingerprints
    }

    private fun digestText(value: String): String = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        .joinToString("") { "%02x".format(it) }

    private fun inspectSharedHistory(context: Context, engine: Any?, attached: () -> Boolean): Map<String, Any?> =
        RestartControl.withSharedHistoryRead(context) { control ->
            val original = control.original.wire()
            val absentCandidate = control.candidate as? SharedHistoryCandidate.AbsentFamily
            val unboundCandidate = control.candidate as? SharedHistoryCandidate.UnboundFreshFamily
            if (absentCandidate == null && unboundCandidate == null) return@withSharedHistoryRead mapOf(
                "original" to original,
                "status" to when {
                    control.candidate == SharedHistoryCandidate.Outstanding -> "outstanding"
                    control.candidate == SharedHistoryCandidate.Unknown ||
                        control.original.verdict == RestartVerdict.UNREADABLE -> "unknown"
                    else -> "not_applicable"
                },
            )
            synchronized(lock) {
                check(engine != null && attached()) { "restart_engine_unavailable" }
                if (absentCandidate != null) {
                    check(control.original.reason in allowedHistoryReasons)
                } else {
                    check(control.original.verdict == RestartVerdict.NOT_ELIGIBLE && control.original.reason == "healthy")
                }
                PersonalLoginWork.requireNoLegacyCompanions(RecoveryReadStorage(context))
                if (unboundCandidate != null) {
                    val (dbState, _) = readShared(context, "databases/$SHARED_DB")
                    when (dbState) {
                        TransferRead.ABSENT -> return@synchronized mapOf("original" to original, "status" to "not_applicable")
                        TransferRead.UNREADABLE -> return@synchronized mapOf("original" to original, "status" to "unknown")
                        TransferRead.PRESENT -> Unit
                    }
                    when (readOwnerCreationRecord(context)) {
                        TransferRead.PRESENT -> return@synchronized mapOf("original" to original, "status" to "not_applicable")
                        TransferRead.UNREADABLE -> return@synchronized mapOf("original" to original, "status" to "unknown")
                        TransferRead.ABSENT -> Unit
                    }
                }
                val id = UUID.randomUUID().toString()
                val area = RecoveryFileIo.openCacheSubdir(context, "sharing-restart-reads")
                for (name in area.root.list() ?: throw java.io.IOException("restart_snapshot_inventory")) {
                    if (uuid.matches(name) && !historyCaptures.containsKey(name)) {
                        removeHistoryCopy(File(area.root, name))
                    }
                }
                require(historyCaptures.size < 8)
                val directory = File(area.root, id)
                check(directory.mkdir())
                try {
                    val fingerprint = if (absentCandidate != null) {
                        historyFingerprint(context, absentCandidate, directory)
                    } else {
                        historyFingerprint(context, checkNotNull(unboundCandidate), directory)
                    }
                    val db = File(directory, SHARED_DB)
                    val retry = File(directory, CAPTURE_RETRY)
                    val captureRetryPath = retry.takeIf { it.isFile || File(directory, "$CAPTURE_RETRY.events-v1").isDirectory }?.path
                    if (unboundCandidate != null) {
                        check(db.isFile)
                        historyCaptures[id] = HistoryCapture(engine, fingerprint, UNBOUND_FRESH_KIND, directory)
                        mapOf(
                            "original" to original,
                            "status" to UNBOUND_FRESH_KIND,
                            "kind" to UNBOUND_FRESH_KIND,
                            "sourceRef" to fingerprint.sourceRef,
                            "captureId" to id,
                            "snapshotPath" to db.path,
                            "captureRetryPath" to captureRetryPath,
                        )
                    } else {
                        val absent = checkNotNull(absentCandidate)
                        historyCaptures[id] = HistoryCapture(engine, fingerprint, absent.kind.wire, directory)
                        mapOf(
                            "original" to original,
                            "status" to "absent_family",
                            "kind" to absent.kind.wire,
                            "sourceRef" to fingerprint.sourceRef,
                            "captureId" to id,
                            "snapshotPath" to db.takeIf { it.isFile }?.path,
                            "captureRetryPath" to captureRetryPath,
                        )
                    }
                } catch (_: Exception) {
                    removeHistoryCopy(directory)
                    mapOf("original" to original, "status" to "unknown")
                }
            }
        }

    private fun releaseHistory(id: String, engine: Any?) = synchronized(lock) {
        val capture = historyCaptures[id] ?: return@synchronized
        check(capture.engine === engine)
        releaseHistoryLocked(id, capture)
    }

    private fun releaseHistoryLocked(id: String, capture: HistoryCapture) {
        removeHistoryCopy(capture.directory)
        historyCaptures.remove(id)
    }

    private fun removeHistoryCopy(directory: File) {
        check(!isLink(directory) && directory.deleteRecursively()) { "restart_snapshot_cleanup" }
    }

    private fun captureFor(id: String, engine: Any?): HistoryCapture =
        checkNotNull(historyCaptures[id]?.takeIf { it.engine === engine }) { "restart_capture_changed" }

    private fun requireHistoryFence(context: Context, engine: Any?, attached: () -> Boolean) {
        synchronized(workerAdmission) {
            check(engine != null && attached() && fenceOwner === engine && processFence &&
                startupEngine?.get() === engine && activeWorkers.isEmpty()) { "restart_history_writer_active" }
        }
        val binding = checkNotNull(engine)
        val paths = File(dataRoot(context), "databases")
        val personalName = if (context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean("flutter.standaloneDemoMode", false)) "standalone_reports_demo.db" else "standalone_reports.db"
        DatabaseBridge.requireOwnerExchange(File(paths, personalName), binding)
        PrivateFiles.requireOwnerSlotHold(context, File(paths, SHARED_DB).path, binding)
    }

    private fun currentHistoryRequest(context: Context): RestartRequest.Record? =
        when (val current = RestartRequest.read(context)) {
            RestartRequest.Read.Absent -> null
            is RestartRequest.Read.Present -> current.record
            RestartRequest.Read.Unreadable -> throw IllegalStateException("restart_request_unreadable")
        }

    private fun confirmHistory(
        context: Context, captureId: String, bytes: ByteArray, engine: Any?, attached: () -> Boolean,
    ): Boolean = RestartControl.withSharedHistoryRead(context) { control ->
        synchronized(lock) {
            check(engine != null && attached())
            if (processFence) return@synchronized false
            val next = checkNotNull(RestartRequest.parseRecord(bytes))
            val capture = captureFor(captureId, engine)
            val currentFingerprint = when (val candidate = control.candidate) {
                is SharedHistoryCandidate.AbsentFamily -> {
                    if (next.eligibility != RestartRequest.SHARED_HISTORY ||
                        capture.kind !in absentFamilyKinds ||
                        capture.kind != candidate.kind.wire) return@synchronized false
                    historyFingerprint(context, candidate)
                }
                is SharedHistoryCandidate.UnboundFreshFamily -> {
                    if (next.eligibility != RestartRequest.UNBOUND_LEGACY ||
                        capture.kind != UNBOUND_FRESH_KIND ||
                        readOwnerCreationRecord(context) != TransferRead.ABSENT) return@synchronized false
                    historyFingerprint(context, candidate)
                }
                else -> return@synchronized false
            }
            if (next.sourceRef != capture.fingerprint.sourceRef ||
                currentFingerprint != capture.fingerprint) return@synchronized false
            when (RestartRequest.installInitial(context, bytes)) {
                "installed" -> true
                "already_requested" -> false
                else -> throw IllegalStateException("restart_request_unreadable")
            }
        }
    }

    private fun confirmRestart(context: Context, bytes: ByteArray, engine: Any?, attached: () -> Boolean): String =
        synchronized(lock) {
            check(engine != null && attached() && !processFence)
            check(checkNotNull(RestartRequest.parseRecord(bytes)).sourceRef == null)
            PersonalLoginWork.requireNoLegacyCompanions(RecoveryReadStorage(context))
            RestartRequest.installInitial(context, bytes)
        }

    private fun beginHistory(
        context: Context, id: String, captureId: String, engine: Any?, attached: () -> Boolean,
    ): String = RestartControl.withSharedHistoryRead(context, coldEngine = checkNotNull(engine)) { control ->
        synchronized(lock) {
            requireHistoryFence(context, engine, attached)
            val request = checkNotNull(currentHistoryRequest(context))
            check(request.id == id && request.state == "requested" && request.sourceRef != null)
            if (control.candidate == SharedHistoryCandidate.Unknown ||
                control.original.verdict == RestartVerdict.UNREADABLE) throw IllegalStateException("restart_history_unreadable")
            if (control.candidate == SharedHistoryCandidate.Outstanding) return@synchronized "outstanding"
            val capture = captureFor(captureId, engine)
            val family = RestartControl.sharedFamilyForRestart()
            val key = CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(File(dataRoot(context), "databases/$SHARED_DB").path))
            when (val candidate = control.candidate) {
                is SharedHistoryCandidate.AbsentFamily -> {
                    if (request.eligibility != RestartRequest.SHARED_HISTORY) return@synchronized "source_changed"
                    val current = historyFingerprint(context, candidate)
                    if (capture.kind != candidate.kind.wire || current != capture.fingerprint ||
                        request.sourceRef != current.sourceRef) return@synchronized "source_changed"
                    val ordered = restartEntries(context, "sharedFiles", key, family, candidate.lineage)
                    beginLocked(context, id, ROUTE_USER_RESTART, "sharedFiles", ordered, current.sourceRef, HISTORY_RESTART) {
                        requireHistoryFence(context, engine, attached)
                        checkNotNull(control.checkCommitLease).invoke()
                        check(currentHistoryRequest(context) == request)
                        check(historyFingerprint(context, candidate) == current)
                        for (rel in listOf("", "-wal", "-shm", "-journal")) {
                            check(readRestart(context, "no_backup/campaign_control_v1.db$rel") == TransferRead.ABSENT)
                        }
                    }
                }
                is SharedHistoryCandidate.UnboundFreshFamily -> {
                    if (request.eligibility != RestartRequest.UNBOUND_LEGACY) return@synchronized "source_changed"
                    if (capture.kind != UNBOUND_FRESH_KIND) return@synchronized "source_changed"
                    val ownerRecord = readOwnerCreationRecord(context)
                    if (ownerRecord == TransferRead.UNREADABLE) throw IllegalStateException("restart_history_unreadable")
                    if (ownerRecord != TransferRead.ABSENT) return@synchronized "source_changed"
                    val current = historyFingerprint(context, candidate)
                    if (current != capture.fingerprint || request.sourceRef != current.sourceRef) {
                        return@synchronized "source_changed"
                    }
                    if (candidate.lineage != RestartControl.controlLineage(context)) {
                        return@synchronized "source_changed"
                    }
                    if (readRestart(context, "no_backup/campaign_control_recovery_v1.json") != TransferRead.ABSENT) {
                        return@synchronized "source_changed"
                    }
                    val ordered = restartEntries(context, "sharedFiles", key, family, candidate.lineage)
                    beginLocked(context, id, ROUTE_USER_RESTART, "sharedFiles", ordered, current.sourceRef, UNBOUND_LEGACY_RESTART) {
                        requireHistoryFence(context, engine, attached)
                        checkNotNull(control.checkCommitLease).invoke()
                        check(currentHistoryRequest(context) == request)
                        check(readOwnerCreationRecord(context) == TransferRead.ABSENT)
                        check(historyFingerprint(context, candidate) == current)
                        check(candidate.lineage == RestartControl.controlLineage(context))
                        for (suffix in listOf("", ".new", ".bak")) {
                            check(readRestart(context, "no_backup/campaign_control_recovery_v1.json$suffix") == TransferRead.ABSENT)
                        }
                    }
                }
                else -> return@synchronized "source_changed"
            }
            "started"
        }
    }

    private fun verifyHistoryManifest(context: Context, request: RestartRequest.Record): JSONObject = manifests(context)
        .single { it.getString("quarantineId") == request.id }
        .also {
            require(it.getString("reason") == expectedHistoryManifestReason(request.eligibility) &&
                it.getString("sourceRef") == request.sourceRef)
            PersonalLoginWork.requireNoLegacyCompanions(RecoveryReadStorage(context))
            if (it.getString("state") != "moving") {
                val dir = File(namespace(context), request.id)
                val keys = StoragePaths.within(dir, File(dir, "keys.json"))
                check(keys.isFile && it.getJSONObject("keys").getString("file") == "keys.json" &&
                    sha256(keys) == it.getJSONObject("keys").getString("sha256")) { "quarantine_keys" }
                checkKeysRecord(request.id, keys.readBytes())
            }
        }

    private fun ownsLegacyFamily(manifest: JSONObject): Boolean {
        if (manifest.getString("route") == ROUTE_USER_RESTART) return true
        val files = manifest.getJSONArray("files")
        return (0 until files.length()).any {
            files.getJSONObject(it).getString("moveAs") == PersonalLoginWork.LEGACY_PATH
        }
    }

    private fun validateQuarantineStep(context: Context, manifest: JSONObject, engine: Any?, attached: () -> Boolean) {
        if (ownsLegacyFamily(manifest)) PersonalLoginWork.requireNoLegacyCompanions(RecoveryReadStorage(context))
        val reason = manifest.getString("reason")
        if (reason !in historyRestartReasons) return
        requireHistoryFence(context, engine, attached)
        val request = checkNotNull(currentHistoryRequest(context))
        check(request.state == "requested" && request.id == manifest.getString("quarantineId") &&
            request.sourceRef == manifest.getString("sourceRef") &&
            reason == expectedHistoryManifestReason(request.eligibility))
        validateHistoryMovePaths(context, manifest)
    }

    private fun mutableManifest(context: Context, id: String): JSONObject {
        val inventory = manifests(context)
        require(inventory.count { it.getString("state") != "complete" } <= 1) { "quarantine_multiple_open" }
        return inventory.single { it.getString("quarantineId") == id }
    }

    private fun resumeHistory(context: Context, id: String, engine: Any?, attached: () -> Boolean) = synchronized(lock) {
        requireHistoryFence(context, engine, attached)
        val request = checkNotNull(currentHistoryRequest(context))
        check(request.id == id && request.state == "requested" && request.sourceRef != null)
        verifyHistoryManifest(context, request).getString("state")
    }

    private fun updateHistory(context: Context, bytes: ByteArray, engine: Any?, attached: () -> Boolean) = synchronized(lock) {
        requireHistoryFence(context, engine, attached)
        val current = checkNotNull(currentHistoryRequest(context))
        val next = checkNotNull(RestartRequest.parseRecord(bytes))
        if (next.state == "applied") {
            check(verifyHistoryManifest(context, current).getString("state") == "complete")
        }
        if (next.state == "not_applied") check(manifests(context).none { it.getString("quarantineId") == current.id })
        RestartRequest.writeV2(context, bytes, current)
    }

    /** Step 1 (userRestart only; T2 transfer quarantine is removed): the manifest is durable BEFORE any byte moves.
     * Directories are recorded file by file and move as one rename (no empty source directory is left to look like
     * new content). */
    fun begin(context: Context, id: String, route: String, content: String, sharedFiles: List<String>, communityKey: String? = null): JSONObject {
        if (route != ROUTE_USER_RESTART) throw IllegalArgumentException("transfer_quarantine_removed")
        require(uuid.matches(id) && content in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        require(communityKey != null) { "restart_community_key" }
        // Read the native lineage before entering the OWNER monitor. CampaignControl can call the
        // OWNER readers while it holds its own monitor. The cold owner and pending request protect
        // the lineage during restart.
        val ordered = restartEntries(context, content, communityKey, sharedFiles)
        return synchronized(lock) {
            val pending = RestartRequest.read(context)
            check((pending as? RestartRequest.Read.Present)?.record?.sourceRef == null) { "restart_v2_requires_own_begin" }
            beginLocked(context, id, route, content, ordered)
        }
    }

    private fun describeSources(
        context: Context, route: String, ordered: List<String>, legacy: PersonalLoginWork.LegacyFamily?,
    ): JSONArray {
        val files = JSONArray()
        val reader = RecoveryReadStorage(context)
        for (rel in ordered) {
            if (route == ROUTE_USER_RESTART && rel.startsWith("no_backup/")) {
                val state = readRestart(context, rel)
                check(state != TransferRead.UNREADABLE) { "quarantine_unreadable_source" }
                if (state == TransferRead.ABSENT) continue
                val source = restartOwned(context, rel)
                files.put(JSONObject().put("path", rel).put("bytes", source.length()).put("sha256", sha256(source)).put("moveAs", rel))
                continue
            }
            val (state, _) = if (route == ROUTE_USER_RESTART) readShared(context, rel, reader)
            else readOrdinaryShared(context, rel, reader, legacy)
            check(state != TransferRead.UNREADABLE) { "quarantine_unreadable_source" }
            if (state == TransferRead.ABSENT) continue
            if (rel == PersonalLoginWork.LEGACY_PATH && legacy != null) {
                val (bytes, sha) = checkNotNull(legacy.fingerprints[rel])
                files.put(JSONObject().put("path", rel).put("bytes", bytes).put("sha256", sha).put("moveAs", rel))
                continue
            }
            val source = shared(context, rel)
            if (source.isDirectory) for (child in tree(source)) {
                files.put(JSONObject().put("path", child.relativeTo(dataRoot(context)).invariantSeparatorsPath)
                    .put("bytes", child.length()).put("sha256", sha256(child)).put("moveAs", rel))
            } else files.put(JSONObject().put("path", rel).put("bytes", source.length()).put("sha256", sha256(source)).put("moveAs", rel))
        }
        return files
    }

    private fun beginLocked(
        context: Context, id: String, route: String, content: String, ordered: List<String>,
        sourceRef: String? = null, manifestReason: String? = null, beforeCommit: (JSONArray) -> Unit = {},
    ): JSONObject {
        if (route != ROUTE_USER_RESTART) throw IllegalArgumentException("transfer_quarantine_removed")
        require(manifests(context).none { it.getString("state") != "complete" }) { "quarantine_already_open" }
        val legacySource = RecoveryReadStorage(context)
        PersonalLoginWork.requireNoLegacyCompanions(legacySource)
        val files = describeSources(context, route, ordered, null)
        val reason = if (sourceRef == null) reasonFor(route) else checkNotNull(manifestReason)
        val manifest = JSONObject().put("formatVersion", if (sourceRef == null) FORMAT else 2)
            .put("quarantineId", id).put("route", route).put("content", content)
            .put("reason", reason).put("state", "moving").put("files", files)
            .put("sharedDbIncarnation", incarnation(context)).put("keys", JSONObject.NULL).put("createdAtMs", System.currentTimeMillis())
        if (sourceRef != null) manifest.put("sourceRef", sourceRef)
        beginStepForTest?.invoke("hashed")
        parse(manifest.toString(), id) // the manifest this begin would publish obeys the route's own rules
        validateHistoryMovePaths(context, manifest)
        // 2. Stage the complete manifest under a name no reader treats as a quarantine. A stale stage from an earlier
        //    interrupted begin never received a moved file (moves target committed quarantines only): clear it.
        val root = namespace(context)
        check(root.isDirectory || root.mkdirs())
        (root.listFiles() ?: throw java.io.IOException("quarantine inventory")).filter { staging.matches(it.name) }.forEach {
            check(!isLink(it) && it.deleteRecursively()) { "quarantine_stage_cleanup" }
        }
        val stage = File(root, ".$id.staging")
        check(stage.mkdir()) { "quarantine_exists" }
        beginStepForTest?.invoke("staged")
        writeManifest(stage, manifest)
        beginStepForTest?.invoke("manifestWritten")
        // 3. Commit point: one rename publishes the quarantine together with its durable manifest.
        val dir = File(root, id)
        beforeCommit(files)
        PersonalLoginWork.requireNoLegacyCompanions(legacySource)
        if (sourceRef != null) {
            check(describeSources(context, route, ordered, null).toString() == files.toString()) { "restart_history_files_changed" }
        }
        check(!dir.exists() && stage.renameTo(dir)) { "quarantine_commit" }
        // The rename is the commit; the directory sync only makes it durable. Interrupted here, the quarantine is
        // already complete under its own name (review F6 P3-A).
        return afterMutationStarts {
            beginStepForTest?.invoke("committed")
            if (sourceRef == null) syncDir(root) else {
                AndroidStateIo.syncDirectory(root)
                AndroidStateIo.syncDirectory(root.parentFile!!)
                historyStepForTest?.invoke("manifest_directory_synced")
            }
            parse(File(dir, "manifest.json").readText(), id)
        }
    }

    /** T3 step 2 (idempotent, resumable): move each recorded entry, verify bytes, reset moved prefs in memory. */
    fun move(context: Context, id: String, engine: Any? = null, attached: () -> Boolean = { true }) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = mutableManifest(context, id)
        validateQuarantineStep(context, manifest, engine, attached)
        val history = manifest.getString("reason") in historyRestartReasons
        check(manifest.getString("state") == "moving") { "quarantine_not_moving" }
        val files = manifest.getJSONArray("files")
        val route = manifest.getString("route")
        val units = (0 until files.length()).map { files.getJSONObject(it).getString("moveAs") }.distinct()
        afterMutationStarts<Unit> {
            for (unit in units) {
                val source = entry(context, unit, route)
                val target = File(dir, "files/$unit")
                val sourceThere = source.exists() || isLink(source)
                when {
                    sourceThere && !target.exists() -> {
                        check(!isLink(source)) { "transfer_link" }
                        if (history) {
                            val expected = (0 until files.length()).map { files.getJSONObject(it) }
                                .filter { it.getString("moveAs") == unit }
                            val live = if (source.isDirectory) tree(source) else listOf(source)
                            check(live.map { it.relativeTo(dataRoot(context)).invariantSeparatorsPath }.toSet() ==
                                expected.map { it.getString("path") }.toSet()) { "quarantine_inventory_changed" }
                            for (f in expected) {
                                val file = entry(context, f.getString("path"), route)
                                check(file.length() == f.getLong("bytes") && sha256(file) == f.getString("sha256")) {
                                    "quarantine_source_bytes"
                                }
                            }
                        }
                        check(target.parentFile!!.isDirectory || target.parentFile!!.mkdirs())
                        if (source.isFile) RandomAccessFile(source, "rw").use { it.fd.sync() }
                        check(source.renameTo(target)) { "quarantine_move" }
                        if (history) {
                            AndroidStateIo.syncDirectory(source.parentFile!!)
                            AndroidStateIo.syncDirectory(target.parentFile!!)
                        } else {
                            syncDir(source.parentFile!!); syncDir(target.parentFile!!)
                        }
                        moveStepForTest?.invoke(unit)
                    }
                    !sourceThere && target.exists() -> Unit // moved before a crash; verified below
                    sourceThere && target.exists() -> {
                        // A prefs file re-created EMPTY by the reset after a crash is not new content; anything else is a conflict.
                        val name = prefsName(unit)
                        check(name != null && context.getSharedPreferences(name, Context.MODE_PRIVATE).all.isEmpty()) { "quarantine_conflict" }
                    }
                    else -> error("quarantine_missing")
                }
            }
            for (i in 0 until files.length()) {
                val f = files.getJSONObject(i)
                val moved = File(dir, "files/" + f.getString("path"))
                check(moved.isFile && moved.length() == f.getLong("bytes") && sha256(moved) == f.getString("sha256")) { "quarantine_bytes" }
            }
            // Moved prefs files are still cached by this process: reset the cache so no later commit writes the
            // transferred values back (the raw bytes are in the quarantine).
            for (unit in units) prefsName(unit)?.let { check(context.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()) }
        }
    }

    /** T3 step 3: the raw shared prefs/secure values (written by Dart, never logged) and their sha256. */
    fun recordKeys(
        context: Context, id: String, keys: ByteArray, engine: Any? = null, attached: () -> Boolean = { true },
    ) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = mutableManifest(context, id)
        validateQuarantineStep(context, manifest, engine, attached)
        check(manifest.getString("state") in setOf("moving", "keysRecorded")) { "quarantine_state" }
        checkKeysRecord(id, keys)
        val target = File(dir, "keys.json")
        if (manifest.getString("state") == "keysRecorded") {
            // Resume: the first record wins. The SAME bytes again are a no-op; different bytes are a conflict,
            // never an overwrite (and the recorded file must still match its manifest hash).
            val recorded = manifest.getJSONObject("keys").getString("sha256")
            val incoming = MessageDigest.getInstance("SHA-256").digest(keys).joinToString("") { "%02x".format(it) }
            check(target.isFile && sha256(target) == recorded && incoming == recorded) { "quarantine_keys" }
            return@synchronized
        }
        afterMutationStarts<Unit> {
            val history = manifest.getString("reason") in historyRestartReasons
            val tmp = File(dir, "keys.json.tmp")
            RandomAccessFile(tmp, "rw").use { raf -> raf.setLength(0); raf.write(keys); raf.fd.sync() }
            if (history) historyStepForTest?.invoke("keys_file_synced")
            check(tmp.renameTo(target))
            if (history) {
                historyStepForTest?.invoke("keys_renamed")
                AndroidStateIo.syncDirectory(dir)
                historyStepForTest?.invoke("keys_directory_synced")
            } else syncDir(dir)
            writeManifest(dir, manifest.put("state", "keysRecorded").put("keys", JSONObject().put("file", "keys.json").put("sha256", sha256(target))))
            if (history) historyStepForTest?.invoke("keys_recorded")
        }
    }

    /** Review F6 P3-C: the keys record is format 2 ONLY — prefs values (already plaintext app files) and, for secure
     * keys, only the NAME of the copy kept inside secure storage (`sr_transfer_quarantine_v1:<id>:<key>`). A record
     * that carries a secure value (format 1) or anything else is refused, so no secret is ever written here. */
    internal fun checkKeysRecord(id: String, keys: ByteArray) {
        val record = JSONObject(String(keys, Charsets.UTF_8))
        require(record.length() == 3 && record.opt("formatVersion") == 2) { "quarantine_keys_format" }
        val prefs = record.getJSONObject("prefs")
        for (key in prefs.keys()) {
            val entry = prefs.getJSONObject(key)
            require(entry.length() == 2 && entry.has("value") &&
                entry.getString("type") in setOf("string", "bool", "int", "double", "stringList")) { "quarantine_keys_format" }
        }
        val secure = record.getJSONObject("secure")
        for (key in secure.keys()) {
            val entry = secure.getJSONObject(key)
            require(entry.length() == 2 && entry.getString("keptIn") == "secureStorage" &&
                entry.getString("key") == "sr_transfer_quarantine_v1:$id:$key") { "quarantine_keys_format" }
        }
    }

    /** T3 step 4: closed. The quarantined bytes stay; they are never read back as input. */
    fun complete(context: Context, id: String, engine: Any? = null, attached: () -> Boolean = { true }) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = mutableManifest(context, id)
        validateQuarantineStep(context, manifest, engine, attached)
        if (manifest.getString("state") == "complete") return@synchronized
        check(manifest.getString("state") == "keysRecorded") { "quarantine_state" }
        afterMutationStarts { writeManifest(dir, manifest.put("state", "complete")) }
    }

    /** For the D246 lineage check (§5.2(3)): active quarantine manifests' recorded incarnations (completed legacy T2
     * manifests are excluded). Read-only. */
    fun manifestIncarnations(context: Context): List<JSONObject> = synchronized(lock) {
        manifests(context).filterNot(::isCompleteLegacyTransfer).map { it.getJSONObject("sharedDbIncarnation") }
    }

    /** Read-only channel view of [manifestIncarnations] (D246): the recorded incarnation of every active quarantine
     * manifest (completed legacy T2 manifests are excluded), oldest first is NOT guaranteed — callers treat the list
     * as a set. A read failure propagates to Dart (never folded); Dart strict-parses each entry and treats a malformed
     * one as malformed. */
    fun manifestIncarnationWires(context: Context): JSONArray = synchronized(lock) {
        JSONArray(manifests(context).filterNot(::isCompleteLegacyTransfer).map { it.getJSONObject("sharedDbIncarnation") })
    }

    /** JSON → StandardMessageCodec values for the channel. */
    internal fun plain(value: Any?): Any? = when (value) {
        null, JSONObject.NULL -> null
        is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
        is JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
        else -> value
    }

    /** Channel entry (app_file_storage `files` channel). Every failure propagates to Dart (never folded). */
    /**
     * The transfer channel's argument contract, mirrored by Dart `TransferChannel.argumentKeys`
     * (packages/app_file_storage/lib/src/transfer_channel.dart). An empty set = the method takes no arguments: null
     * or an empty map are both "no arguments" (the Flutter codec sends null for a call without arguments).
     */
    val argumentKeys: Map<String, Set<String>> = mapOf(
        "transferRestartEligibility" to emptySet(),
        "transferRestartClaim" to emptySet(),
        "transferRestartBegin" to setOf("id", "communityKey", "sharedFiles"),
        "transferSweepTemporaryCopies" to emptySet(),
        "transferEvidence" to setOf("sharedFiles"),
        "transferQuarantineBegin" to setOf("id", "route", "content", "sharedFiles"),
        "transferQuarantineMove" to setOf("id"),
        "transferQuarantineRecordKeys" to setOf("id", "keys"),
        "transferQuarantineComplete" to setOf("id"),
        "transferFenceCommunity" to emptySet(),
        "transferAwaitCommunityFence" to setOf("ticket"),
        "transferReleaseCommunityFence" to setOf("allowSharedWork"),
        "transferCommunityOpenAllowed" to emptySet(),
        "transferManifestIncarnations" to emptySet(),
    )

    val sharedHistoryArgumentKeys: Map<String, Set<String>> = mapOf(
        "transferRestartConfirm" to setOf("request"),
        "transferRestartInspectHistory" to emptySet(),
        "transferRestartReleaseHistory" to setOf("captureId"),
        "transferRestartConfirmHistory" to setOf("captureId", "request"),
        "transferRestartBeginHistory" to setOf("id", "captureId"),
        "transferRestartResumeHistory" to setOf("id"),
        "transferRestartUpdateHistory" to setOf("request"),
    )

    fun call(
        context: Context, method: String, arguments: Any?, engine: Any? = null,
        isAttached: () -> Boolean = { true },
    ): Any? {
        val keys = argumentKeys[method] ?: sharedHistoryArgumentKeys[method] ?: throw IllegalArgumentException("transfer_method")
        val args: Map<*, *> = when (arguments) {
            null -> emptyMap<Any, Any>()
            else -> requireArgumentMap(method, arguments)
        }
        (args.keys - keys).firstOrNull()?.let { throw ChannelArgumentsInvalid(method, it.toString()) }
        (keys - args.keys).firstOrNull()?.let { throw ChannelArgumentsInvalid(method, it.toString()) }
        fun text(key: String) = args[key] as? String ?: throw ChannelArgumentsInvalid(method, key)
        fun texts(key: String) = (args[key] as? List<*>)?.map { it as? String ?: throw ChannelArgumentsInvalid(method, key) }
            ?: throw ChannelArgumentsInvalid(method, key)
        if (method in setOf("transferQuarantineMove", "transferQuarantineRecordKeys", "transferQuarantineComplete")) {
            synchronized(lock) {
                startupObservation = null
                releasedObservation = null
            }
        }
        return when (method) {
            "transferEvidence" -> plain(evidence(context, texts("sharedFiles"), engine))
            "transferRestartEligibility" -> RestartControl.eligibility(context).wire()
            "transferRestartClaim" -> { RestartControl.claimColdOwner(context); null }
            "transferRestartConfirm" -> confirmRestart(context, text("request").toByteArray(), engine, isAttached)
            "transferRestartInspectHistory" -> inspectSharedHistory(context, engine, isAttached)
            "transferRestartReleaseHistory" -> { releaseHistory(text("captureId"), engine); null }
            "transferRestartConfirmHistory" -> confirmHistory(context, text("captureId"), text("request").toByteArray(), engine, isAttached)
            "transferRestartBeginHistory" -> beginHistory(context, text("id"), text("captureId"), engine, isAttached)
                .also { synchronized(lock) { decisionObservation = null } }
            "transferRestartResumeHistory" -> resumeHistory(context, text("id"), engine, isAttached)
            "transferRestartUpdateHistory" -> { updateHistory(context, text("request").toByteArray(), engine, isAttached); null }
            "transferSweepTemporaryCopies" -> { sweepTemporaryCopies(context); null }
            "transferQuarantineBegin" -> throw IllegalArgumentException("transfer_quarantine_removed")
            // D274 I0-4 (v4.2a 6d): its own exact key set; the route and content are fixed here, never Dart's.
            "transferRestartBegin" -> {
                check(RestartRequest.read(context) !is RestartRequest.Read.Unreadable) { "restart_request_unreadable" }
                plain(begin(context, text("id"), ROUTE_USER_RESTART, "sharedFiles", texts("sharedFiles"), text("communityKey")))
                    .also { synchronized(lock) { decisionObservation = null } }
            }
            "transferQuarantineMove" -> mutateObserved(context, engine) { move(context, text("id"), engine, isAttached) }
            "transferQuarantineRecordKeys" -> mutateObserved(context, engine) {
                recordKeys(context, text("id"), args["keys"] as? ByteArray ?: throw ChannelArgumentsInvalid(method, "keys"), engine, isAttached)
            }
            "transferQuarantineComplete" -> mutateObserved(context, engine) { complete(context, text("id"), engine, isAttached) }
            "transferFenceCommunity" -> fenceCommunity(engine, isAttached)
            "transferReleaseCommunityFence" -> {
                val allow = args["allowSharedWork"] as? Boolean ?: throw ChannelArgumentsInvalid(method, "allowSharedWork")
                releaseCommunityFence(context, engine, allow)
                null
            }
            "transferCommunityOpenAllowed" -> {
                val waiting = synchronized(workerAdmission) { foregroundWaiters.any { it.engine === engine } }
                !waiting && communityOpenAllowed(context)
            }
            "transferManifestIncarnations" -> plain(manifestIncarnationWires(context))
            else -> throw IllegalArgumentException("transfer_method")
        }
    }
}
