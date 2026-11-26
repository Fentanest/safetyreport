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

/** Installed by the storage plugin at engine attach. */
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

    /** Process-wide (every engine of this process): the startup T2/T3 step has not finished normally. Set
     * fail-closed BEFORE T2 and cleared only after a completed (or no-op) decision. */
    @Volatile internal var processFence = false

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

    internal fun namespace(context: Context): File = File(context.applicationContext.noBackupFilesDir, NAMESPACE)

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
        val sharedDbIdentity: String? = null,
    )

    /**
     * Both values come from ONE temporary copy and ONE connection. The original family (base, `-wal`, `-journal`)
     * must hash the same before and after the copy, and every copied part must hash like its original (size alone
     * does not prove it: a WAL is rewritten at the same size); a change while copying makes BOTH unreadable,
     * never absent. The original is never opened.
     *
     * A successful receipt query returns typed SQLite values, including an empty array for no rows.
     * An absent DB or an unsuccessful read has no array.
     */
    internal fun communityRead(context: Context, dbRel: String = "databases/community.db"): CommunityRead = synchronized(lock) {
        fun inc(state: TransferRead, value: String?, reason: String) =
            JSONObject().put("state", state.wire).put("value", value ?: JSONObject.NULL).put("reason", reason)
        fun rows(state: TransferRead, values: JSONArray? = null) =
            JSONObject().put("state", state.wire).put("rows", values ?: JSONObject.NULL)
        val unreadable = CommunityRead(inc(TransferRead.UNREADABLE, null, "read"), rows(TransferRead.UNREADABLE))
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
                if (copy == null) return@sqlite CommunityRead(inc(TransferRead.ABSENT, null, "noSharedDb"), rows(TransferRead.ABSENT))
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
                    CommunityRead(incarnation, raw, copy.baseIdentity)
                }
            }
        } catch (error: RecoverySourceFailure) {
            throw error
        } catch (_: Exception) {
            unreadable
        }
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
        require(m.getString("route") in setOf("decisiveAbsent", "cRowNeverBound") && m.getString("content") in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        require(m.getString("reason") == "transferred_in_T2" && m.getString("state") in setOf("moving", "keysRecorded", "complete"))
        val files = m.getJSONArray("files")
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            require(f.keys().asSequence().toSet() == setOf("path", "bytes", "sha256", "moveAs"))
            require(f.getLong("bytes") >= 0 && Regex("^[0-9a-f]{64}$").matches(f.getString("sha256")) && relative.matches(f.getString("path")))
            require(relative.matches(f.getString("moveAs")))
        }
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

    /** T3 step 1: the manifest is durable BEFORE any byte moves. Directories are recorded file by file and move
     * as one rename (no empty source directory is left to look like new content). */
    fun begin(context: Context, id: String, route: String, content: String, sharedFiles: List<String>): JSONObject = synchronized(lock) {
        require(uuid.matches(id) && route in setOf("decisiveAbsent", "cRowNeverBound") && content in setOf("sharedFiles", "sharedPrefsKeysOnly"))
        require(manifests(context).none { it.getString("state") != "complete" }) { "quarantine_already_open" }
        // 1. Read and hash every source BEFORE anything exists on disk (a failure here leaves nothing).
        val files = JSONArray()
        for (rel in sharedFiles) {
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
            .put("reason", "transferred_in_T2").put("state", "moving").put("files", files)
            .put("sharedDbIncarnation", incarnation(context)).put("keys", JSONObject.NULL).put("createdAtMs", System.currentTimeMillis())
        beginStepForTest?.invoke("hashed")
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
        parse(File(dir, "manifest.json").readText(), id)
    }

    /** T3 step 2 (idempotent, resumable): move each recorded entry, verify bytes, reset moved prefs in memory. */
    fun move(context: Context, id: String) = synchronized(lock) {
        val dir = File(namespace(context), id)
        val manifest = parse(File(dir, "manifest.json").readText(), id)
        check(manifest.getString("state") == "moving") { "quarantine_not_moving" }
        val files = manifest.getJSONArray("files")
        val units = (0 until files.length()).map { files.getJSONObject(it).getString("moveAs") }.distinct()
        for (unit in units) {
            val source = shared(context, unit)
            val target = File(dir, "files/$unit")
            val sourceThere = source.exists() || isLink(source)
            when {
                sourceThere && !target.exists() -> {
                    check(!isLink(source)) { "transfer_link" }
                    check(target.parentFile!!.isDirectory || target.parentFile!!.mkdirs())
                    if (source.isFile) RandomAccessFile(source, "rw").use { it.fd.sync() }
                    check(source.renameTo(target)) { "quarantine_move" }
                    syncDir(source.parentFile!!); syncDir(target.parentFile!!)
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
        "transferEvidence" to setOf("sharedFiles"),
        "transferQuarantineBegin" to setOf("id", "route", "content", "sharedFiles"),
        "transferQuarantineMove" to setOf("id"),
        "transferQuarantineRecordKeys" to setOf("id", "keys"),
        "transferQuarantineComplete" to setOf("id"),
        "transferFenceCommunity" to emptySet(),
        "transferReleaseCommunityFence" to emptySet(),
        "transferCommunityOpenAllowed" to emptySet(),
        "transferManifestIncarnations" to emptySet(),
    )

    fun call(context: Context, method: String, arguments: Any?, engine: Any? = null): Any? {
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
            "transferQuarantineBegin" -> plain(begin(context, text("id"), text("route"), text("content"), texts("sharedFiles")))
            "transferQuarantineMove" -> { move(context, text("id")); null }
            "transferQuarantineRecordKeys" -> {
                recordKeys(context, text("id"), args["keys"] as? ByteArray ?: throw ChannelArgumentsInvalid(method, "keys")); null
            }
            "transferQuarantineComplete" -> { complete(context, text("id")); null }
            "transferFenceCommunity" -> synchronized(lock) {
                processFence = true
                startupEngine = engine?.let { java.lang.ref.WeakReference(it) }
                startupObservation = null
                releasedObservation = null
                null
            }
            "transferReleaseCommunityFence" -> synchronized(lock) {
                if (processFence && engine != null && startupEngine?.get() === engine) {
                    releasedObservation = startupObservation
                }
                startupObservation = null
                processFence = false
                null
            }
            "transferCommunityOpenAllowed" -> communityOpenAllowed(context)
            "transferManifestIncarnations" -> plain(manifestIncarnationWires(context))
            else -> throw IllegalArgumentException("transfer_method")
        }
    }
}
