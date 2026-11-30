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

    /** T2 routes (device transfer) and the D274 user-confirmed sharing restart (design v4.2 §2.2, I0-4). */
    private val transferRoutes = setOf("decisiveAbsent", "cRowNeverBound")
    const val ROUTE_USER_RESTART = "userRestart"
    private fun reasonFor(route: String) = if (route == ROUTE_USER_RESTART) "user_confirmed_restart" else "transferred_in_T2"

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

        internal fun trackDrain(): () -> Unit = synchronized(this) {
            check(!closed)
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
    fun tryAdmitWorker(): WorkerAdmission? = synchronized(workerAdmission) {
        if (foregroundWaiters.isNotEmpty() || processFence) return null
        WorkerAdmission().also { activeWorkers.add(it) }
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
            startupEngine = engine?.let { java.lang.ref.WeakReference(it) }
            startupObservation = null
            releasedObservation = null
            null
        }
    }

    private fun releaseCommunityFence(engine: Any?) {
        synchronized(lock) {
            synchronized(workerAdmission) {
                check(fenceOwner === engine) { "transfer_foreground_foreign" }
                if (processFence && engine != null && startupEngine?.get() === engine) {
                    releasedObservation = startupObservation
                }
                startupObservation = null
                fenceOwner = null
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
            parse(bytes.decodeToString(), name)
        }
    }

    internal fun parse(text: String, id: String): JSONObject {
        val m = JSONObject(text)
        require(m.keys().asSequence().toSet() == setOf("formatVersion", "quarantineId", "route", "content", "reason", "state", "files", "sharedDbIncarnation", "keys", "createdAtMs"))
        require(m.getInt("formatVersion") == FORMAT && m.getString("quarantineId") == id)
        val route = m.getString("route")
        require(route in transferRoutes + ROUTE_USER_RESTART && m.getString("content") in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        require(m.getString("reason") == reasonFor(route) && m.getString("state") in setOf("moving", "keysRecorded", "complete"))
        val files = m.getJSONArray("files")
        var lastRank = 0
        val keys = mutableSetOf<String>()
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

    private fun evidence(context: Context, sharedFiles: List<String>, engine: Any?): JSONObject = synchronized(lock) {
        val participates = engine != null && startupEngine?.get() === engine && processFence
        if (participates) startupObservation = null
        val source = RecoveryReadStorage(context)
        val files = JSONObject()
        for (rel in sharedFiles) {
            val (state, bytes) = readShared(context, rel, source)
            files.put(rel, JSONObject().put("state", state.wire).put("bytes", bytes ?: JSONObject.NULL))
        }
        val native = TransferDecisive.reader?.let { reader ->
            try { reader.read(context) } catch (error: RecoverySourceFailure) { throw error } catch (_: Exception) { null }
        } ?: NativeDecisive(TransferRead.UNREADABLE, TransferRead.UNREADABLE, TransferRead.UNREADABLE, TransferLedger.UNREADABLE)
        val owner = OwnerTransfer.reader
        fun ownerRead(read: (OwnerTransferReader) -> TransferRead): TransferRead =
            owner?.let { try { read(it) } catch (error: RecoverySourceFailure) { throw error } catch (_: Exception) { TransferRead.UNREADABLE } } ?: TransferRead.UNREADABLE
        val list = manifests(context, source)
        val open = list.filter { it.getString("state") != "complete" }
        require(open.size <= 1) { "quarantine_multiple_open" }
        val quarantine = when {
            open.isNotEmpty() -> JSONObject().put("state", "inProgress").put("id", open[0].getString("quarantineId")).put("phase", open[0].getString("state"))
            list.isNotEmpty() -> JSONObject().put("state", "complete").put("id", list.maxByOrNull { it.getLong("createdAtMs") }!!.getString("quarantineId")).put("phase", JSONObject.NULL)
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
        JSONObject()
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

    }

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
            m.getJSONArray("files").let { files -> (0 until files.length()).any { controlFamily.matches(files.getJSONObject(it).getString("path")) } }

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
        syncDir(dir)
    }

    /** The userRestart move list (design §2.2): the port's control lineage (exact names only), the pin, the four
     * creation-scope names of THE community store's key, then the Dart shared family (shared roots only). The
     * key Dart passes must be the key of `databases/community.db` (CreationScopeRecord rule): a personal DB's
     * record is never in this list. */
    private fun restartEntries(context: Context, content: String, communityKey: String, sharedFiles: List<String>): List<String> {
        require(content == "sharedFiles") { "restart_content" }
        require(communityKeyPattern.matches(communityKey)) { "restart_community_key" }
        val community = CreationScopeRecord.canonicalize(File(dataRoot(context), "databases/community.db").path)
        require(CreationScopeRecord.keyFor(community) == communityKey) { "restart_community_key" }
        val lineage = RestartControl.controlLineage(context)
        for (rel in lineage) require(relative.matches(rel) && restartRank(rel) == 0) { "restart_lineage_name" }
        for (rel in sharedFiles) shared(context, rel)
        val all = lineage + PIN + creationScopeNames(communityKey) + sharedFiles
        require(all.toSet().size == all.size) { "restart_duplicate" }
        return all
    }

    /** T3 step 1: the manifest is durable BEFORE any byte moves. Directories are recorded file by file and move
     * as one rename (no empty source directory is left to look like new content). */
    fun begin(context: Context, id: String, route: String, content: String, sharedFiles: List<String>, communityKey: String? = null): JSONObject {
        require(uuid.matches(id) && route in transferRoutes + ROUTE_USER_RESTART && content in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        require((route == ROUTE_USER_RESTART) == (communityKey != null)) { "restart_community_key" }
        // Read the native lineage before entering the OWNER monitor. CampaignControl can call the
        // OWNER readers while it holds its own monitor. The cold owner and pending request protect
        // the lineage during restart.
        val ordered = if (route == ROUTE_USER_RESTART) restartEntries(context, content, communityKey!!, sharedFiles) else sharedFiles
        return synchronized(lock) {
            beginLocked(context, id, route, content, ordered)
        }
    }

    private fun beginLocked(context: Context, id: String, route: String, content: String, ordered: List<String>): JSONObject {
        require(manifests(context).none { it.getString("state") != "complete" }) { "quarantine_already_open" }
        // 1. Read and hash every source BEFORE anything exists on disk (a failure here leaves nothing).
        val files = JSONArray()
        for (rel in ordered) {
            if (route == ROUTE_USER_RESTART && rel.startsWith("no_backup/")) {
                val state = readRestart(context, rel)
                check(state != TransferRead.UNREADABLE) { "quarantine_unreadable_source" }
                if (state == TransferRead.ABSENT) continue
                val source = restartOwned(context, rel)
                files.put(JSONObject().put("path", rel).put("bytes", source.length()).put("sha256", sha256(source)).put("moveAs", rel))
                continue
            }
            val (state, _) = readShared(context, rel)
            check(state != TransferRead.UNREADABLE) { "quarantine_unreadable_source" }
            if (state == TransferRead.ABSENT) continue
            val source = shared(context, rel)
            if (source.isDirectory) for (child in tree(source)) {
                files.put(JSONObject().put("path", child.relativeTo(dataRoot(context)).invariantSeparatorsPath)
                    .put("bytes", child.length()).put("sha256", sha256(child)).put("moveAs", rel))
            } else files.put(JSONObject().put("path", rel).put("bytes", source.length()).put("sha256", sha256(source)).put("moveAs", rel))
        }
        val manifest = JSONObject().put("formatVersion", FORMAT).put("quarantineId", id).put("route", route).put("content", content)
            .put("reason", reasonFor(route)).put("state", "moving").put("files", files)
            .put("sharedDbIncarnation", incarnation(context)).put("keys", JSONObject.NULL).put("createdAtMs", System.currentTimeMillis())
        beginStepForTest?.invoke("hashed")
        parse(manifest.toString(), id) // the manifest this begin would publish obeys the route's own rules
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
        check(!dir.exists() && stage.renameTo(dir)) { "quarantine_commit" }
        // The rename is the commit; the directory sync only makes it durable. Interrupted here, the quarantine is
        // already complete under its own name (review F6 P3-A).
        beginStepForTest?.invoke("committed")
        syncDir(root)
        return parse(File(dir, "manifest.json").readText(), id)
    }

    /** T3 step 2 (idempotent, resumable): move each recorded entry, verify bytes, reset moved prefs in memory. */
    fun move(context: Context, id: String) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = parse(File(dir, "manifest.json").readText(), id)
        check(manifest.getString("state") == "moving") { "quarantine_not_moving" }
        val files = manifest.getJSONArray("files")
        val route = manifest.getString("route")
        val units = (0 until files.length()).map { files.getJSONObject(it).getString("moveAs") }.distinct()
        for (unit in units) {
            val source = entry(context, unit, route)
            val target = File(dir, "files/$unit")
            val sourceThere = source.exists() || isLink(source)
            when {
                sourceThere && !target.exists() -> {
                    check(!isLink(source)) { "transfer_link" }
                    check(target.parentFile!!.isDirectory || target.parentFile!!.mkdirs())
                    if (source.isFile) RandomAccessFile(source, "rw").use { it.fd.sync() }
                    check(source.renameTo(target)) { "quarantine_move" }
                    syncDir(source.parentFile!!); syncDir(target.parentFile!!)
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

    /** T3 step 3: the raw shared prefs/secure values (written by Dart, never logged) and their sha256. */
    fun recordKeys(context: Context, id: String, keys: ByteArray) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = parse(File(dir, "manifest.json").readText(), id)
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
        val tmp = File(dir, "keys.json.tmp")
        RandomAccessFile(tmp, "rw").use { raf -> raf.setLength(0); raf.write(keys); raf.fd.sync() }
        check(tmp.renameTo(target)); syncDir(dir)
        writeManifest(dir, manifest.put("state", "keysRecorded").put("keys", JSONObject().put("file", "keys.json").put("sha256", sha256(target))))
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
    fun complete(context: Context, id: String) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = parse(File(dir, "manifest.json").readText(), id)
        if (manifest.getString("state") == "complete") return@synchronized
        check(manifest.getString("state") == "keysRecorded") { "quarantine_state" }
        writeManifest(dir, manifest.put("state", "complete"))
    }

    /** For the D246 lineage check (§5.2(3)): every quarantine manifest's recorded incarnation. Read-only. */
    fun manifestIncarnations(context: Context): List<JSONObject> = synchronized(lock) {
        manifests(context).map { it.getJSONObject("sharedDbIncarnation") }
    }

    /** Read-only channel view of [manifestIncarnations] (D246): the recorded incarnation of every quarantine
     * manifest, oldest first is NOT guaranteed — callers treat the list as a set. A read failure propagates to
     * Dart (never folded); Dart strict-parses each entry and treats a malformed one as malformed. */
    fun manifestIncarnationWires(context: Context): JSONArray = synchronized(lock) {
        JSONArray(manifests(context).map { it.getJSONObject("sharedDbIncarnation") })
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
        "transferReleaseCommunityFence" to emptySet(),
        "transferCommunityOpenAllowed" to emptySet(),
        "transferManifestIncarnations" to emptySet(),
    )

    fun call(
        context: Context, method: String, arguments: Any?, engine: Any? = null,
        isAttached: () -> Boolean = { true },
    ): Any? {
        val keys = argumentKeys[method] ?: throw IllegalArgumentException("transfer_method")
        val args: Map<*, *> = when (arguments) {
            null -> emptyMap<Any, Any>()
            else -> requireArgumentMap(method, arguments)
        }
        (args.keys - keys).firstOrNull()?.let { throw ChannelArgumentsInvalid(method, it.toString()) }
        (keys - args.keys).firstOrNull()?.let { throw ChannelArgumentsInvalid(method, it.toString()) }
        fun text(key: String) = args[key] as? String ?: throw ChannelArgumentsInvalid(method, key)
        fun texts(key: String) = (args[key] as? List<*>)?.map { it as? String ?: throw ChannelArgumentsInvalid(method, key) }
            ?: throw ChannelArgumentsInvalid(method, key)
        if (method in setOf("transferQuarantineBegin", "transferQuarantineMove", "transferQuarantineRecordKeys", "transferQuarantineComplete")) {
            synchronized(lock) {
                startupObservation = null
                releasedObservation = null
            }
        }
        return when (method) {
            "transferEvidence" -> plain(evidence(context, texts("sharedFiles"), engine))
            "transferRestartEligibility" -> RestartControl.eligibility(context).wire()
            "transferRestartClaim" -> { RestartControl.claimColdOwner(context); null }
            "transferSweepTemporaryCopies" -> { sweepTemporaryCopies(context); null }
            "transferQuarantineBegin" -> plain(begin(context, text("id"), text("route"), text("content"), texts("sharedFiles")))
            // D274 I0-4 (v4.2a 6d): its own exact key set; the route and content are fixed here, never Dart's.
            "transferRestartBegin" -> plain(begin(context, text("id"), ROUTE_USER_RESTART, "sharedFiles", texts("sharedFiles"), text("communityKey")))
            "transferQuarantineMove" -> { move(context, text("id")); null }
            "transferQuarantineRecordKeys" -> {
                recordKeys(context, text("id"), args["keys"] as? ByteArray ?: throw ChannelArgumentsInvalid(method, "keys")); null
            }
            "transferQuarantineComplete" -> { complete(context, text("id")); null }
            "transferFenceCommunity" -> fenceCommunity(engine, isAttached)
            "transferReleaseCommunityFence" -> { releaseCommunityFence(engine); null }
            "transferCommunityOpenAllowed" -> {
                val waiting = synchronized(workerAdmission) { foregroundWaiters.any { it.engine === engine } }
                !waiting && communityOpenAllowed(context)
            }
            "transferManifestIncarnations" -> plain(manifestIncarnationWires(context))
            else -> throw IllegalArgumentException("transfer_method")
        }
    }
}
