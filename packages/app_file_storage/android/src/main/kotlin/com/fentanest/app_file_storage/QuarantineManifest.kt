package com.fentanest.app_file_storage

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.UUID

/** New recovery artifact v1; no changes to ledger/epoch/exchange/sequence bytes.
 * C1 supplies schema, read-only inspection and checked metadata recovery. No production open is wired yet.
 */
class QuarantineManifest private constructor(
    val database: File, val operation: String, val phase: String, val entries: List<Entry>,
) {
    data class Entry(val suffix: String, val present: Boolean, val destination: File, val size: Long?, val sha256: String?, val moved: Boolean)
    val file: File get() = File(database.path + ".quarantine-$operation.manifest.json")
    fun json(): String = JSONObject().put("format_version", 1).put("operation_id", operation)
        .put("database", database.path).put("phase", phase).put("files", JSONArray().apply {
            entries.forEach { e -> put(JSONObject().put("suffix", e.suffix).put("was_present", e.present)
                .put("destination", e.destination.path).put("size", e.size ?: JSONObject.NULL)
                .put("sha256", e.sha256 ?: JSONObject.NULL).put("moved", e.moved)) }
        }).toString()
    /** IO only after caller has proved owner lock and all affected handles closed. */
    internal fun persist(proof: () -> Unit, io: StateIo = AndroidStateIo) {
        proof(); if (phase == "complete") verifyQuarantined()
        CheckedAtomicState(file, proof, io).write(json().toByteArray(), { parse(database, it.toString(Charsets.UTF_8)) }) { file.readBytes() }
    }
    private fun verifyQuarantined() {
        for (entry in entries) {
            val source = StoragePaths.within(database.parentFile!!, File(database.path + entry.suffix))
            val target = StoragePaths.within(database.parentFile!!, entry.destination)
            require(!source.exists())
            if (entry.present) require(target.isFile && target.length() == entry.size && hash(target) == entry.sha256)
            else require(!target.exists())
        }
    }
    internal fun recordedMoves(proof: () -> Unit): QuarantineManifest {
        proof()
        val next = entries.map { e ->
            val source = StoragePaths.within(database.parentFile!!, File(database.path + e.suffix))
            StoragePaths.within(database.parentFile!!, e.destination)
            if (!e.present) { require(!source.exists() && !e.destination.exists()); e }
            else {
                require(source.exists() != e.destination.exists())
                if (e.destination.exists()) {
                    require(e.destination.isFile && e.destination.length() == e.size && hash(e.destination) == e.sha256)
                    e.copy(moved = true)
                } else { require(!e.moved && source.isFile && source.length() == e.size && hash(source) == e.sha256); e }
            }
        }
        val complete = next.all { !it.present || it.moved }
        return parse(database, QuarantineManifest(database, operation, if (complete) "complete" else "moving", next).json())
    }
    /** Complete pending manifest still blocks new DB creation. Archive only after
     * verifying the entire original namespace empty, before creating new DB.
     * The .complete artifact remains protected recovery evidence, never GC input.
     */
    internal fun archive(proof: () -> Unit, io: StateIo = AndroidStateIo) {
        proof(); require(phase == "complete"); verifyQuarantined()
        StoragePaths.within(database.parentFile!!, file)
        require(parse(database, file.readText()).json() == json())
        val archived = StoragePaths.within(database.parentFile!!, File(file.path + ".complete"))
        require(!archived.exists()); io.rename(file, archived); io.syncDirectory(database.parentFile!!); proof()
    }
    companion object {
        private val suffixes = listOf("", "-wal", "-shm", "-journal")
        internal fun hash(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input -> val bytes = ByteArray(65536); while (true) { val n = input.read(bytes); if (n < 0) break; digest.update(bytes, 0, n) } }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }
        fun parse(database: File, json: String): QuarantineManifest {
            val db = database.canonicalFile; val r = JSONObject(json)
            require(r.keys().asSequence().toSet() == setOf("format_version","operation_id","database","phase","files"))
            require(r.get("format_version") == 1 && r.getString("database") == db.path)
            val operation = r.getString("operation_id"); require(UUID.fromString(operation).toString() == operation)
            val phase = r.getString("phase"); require(phase in setOf("prepared","moving","complete"))
            val rows = r.getJSONArray("files"); require(rows.length() == 4)
            val entries = (0 until rows.length()).map { index ->
                val e = rows.getJSONObject(index)
                require(e.keys().asSequence().toSet() == setOf("suffix","was_present","destination","size","sha256","moved"))
                require(e.get("suffix") == suffixes[index] && e.get("was_present") is Boolean && e.get("moved") is Boolean)
                val present = e.getBoolean("was_present"); val moved = e.getBoolean("moved")
                val destination = File(e.getString("destination"))
                require(destination.absoluteFile == destination && destination.parentFile == db.parentFile)
                val prefix = db.name + suffixes[index]
                require(destination.name.matches(Regex(Regex.escape(prefix) + "(?:\\.lost\\.[0-9]+|\\.corrupt\\.[0-9a-f-]{36})")))
                if (destination.name.contains(".corrupt.")) { val id = destination.name.substringAfterLast(".corrupt."); require(UUID.fromString(id).toString() == id) }
                StoragePaths.within(db.parentFile!!, destination)
                val size = if (e.isNull("size")) null else (e.get("size") as? Number)?.toLong().also { require(it != null && it >= 0 && e.get("size").toString() == it.toString()) }
                val hash = if (e.isNull("sha256")) null else e.getString("sha256").also { require(it.matches(Regex("[0-9a-f]{64}"))) }
                require(if (present) size != null && hash != null else size == null && hash == null && !moved)
                require(phase != "complete" || !present || moved)
                Entry(suffixes[index], present, destination, size, hash, moved)
            }
            require(entries.map { it.destination.path }.toSet().size == 4)
            return QuarantineManifest(db, operation, phase, entries)
        }
        /** Captures all four original-presence bits before any move. */
        internal fun capture(database: File, operation: String, destinations: List<File>, proof: () -> Unit): QuarantineManifest {
            proof(); require(destinations.size == 4)
            val db = database.canonicalFile
            val entries = suffixes.mapIndexed { i, suffix ->
                val source = StoragePaths.within(db.parentFile!!, File(db.path + suffix))
                require(!destinations[i].exists())
                val present = source.exists(); require(!present || source.isFile)
                Entry(suffix, present, destinations[i], if (present) source.length() else null, if (present) hash(source) else null, false)
            }
            return parse(db, QuarantineManifest(db, operation, "prepared", entries).json()).also { proof() }
        }
    }
}

/** Inspection never writes. A recognized interrupted metadata commit is a
 * recoverable state, not a damaged manifest and never permission to create DB.
 * Recovery IO requires the same owner/all-connections-closed exclusion as moves.
 */
object DatabaseStartupRecovery {
    data class Decision(val status: String, val operations: List<QuarantineManifest> = emptyList())
    private data class Candidate(val base: File, val plan: QuarantineManifest, val archived: Boolean,
        val newOnly: Boolean, val repair: Boolean)
    private val sidecars = listOf("-wal","-shm","-journal")

    private fun originalSetIntact(plan: QuarantineManifest) {
        // Only a proven first prepared commit may be reconstructed from .new.
        // Generic sequence/installation new-only recovery remains forbidden.
        require(plan.phase == "prepared" && plan.entries.none { it.moved } && plan.entries.any { it.present })
        for (entry in plan.entries) {
            val source = StoragePaths.within(plan.database.parentFile!!, File(plan.database.path + entry.suffix))
            val target = StoragePaths.within(plan.database.parentFile!!, entry.destination)
            require(!target.exists())
            if (entry.present) require(source.isFile && source.length() == entry.size && QuarantineManifest.hash(source) == entry.sha256)
            else require(!source.exists())
        }
    }
    private fun validateSet(plan: QuarantineManifest, archived: Boolean) {
        for (entry in plan.entries) {
            val source = StoragePaths.within(plan.database.parentFile!!, File(plan.database.path + entry.suffix))
            val target = StoragePaths.within(plan.database.parentFile!!, entry.destination)
            if (!entry.present) { require(!target.exists()); if (!archived) require(!source.exists()) }
            else {
                val existing = if (archived) target else {
                    require(source.exists() != target.exists())
                    if (source.exists()) source else target
                }
                require(existing.isFile && existing.length() == entry.size && QuarantineManifest.hash(existing) == entry.sha256)
            }
        }
    }
    private fun load(database: File, base: File, bytes: ByteArray): QuarantineManifest =
        QuarantineManifest.parse(database, bytes.toString(Charsets.UTF_8)).also { require(it.file == base) }

    private fun candidates(database: File): List<Candidate> {
        StoragePaths.within(database.parentFile!!, database)
        val directory = database.parentFile!!
        val files = if (!directory.exists()) emptyList() else {
            require(directory.isDirectory)
            (directory.listFiles() ?: error("manifest_directory_unreadable")).toList()
        }
        val pattern = Regex(Regex.escape(database.name) + "\\.quarantine-([0-9a-f-]{36})\\.manifest\\.json(\\.new|\\.bak|\\.complete)?")
        val groups = linkedMapOf<String, MutableSet<String>>()
        for (file in files.filter { it.name.startsWith(database.name + ".quarantine-") }.sortedBy { it.name }) {
            StoragePaths.within(directory, file); require(file.isFile)
            val match = pattern.matchEntire(file.name) ?: error("manifest_name_unknown")
            val name = database.name + ".quarantine-" + match.groupValues[1] + ".manifest.json"
            groups.getOrPut(name) { mutableSetOf() }.add(match.groupValues[2])
        }
        // Validate the entire inventory before recovery changes any file.
        return groups.map { (name, suffixes) ->
            val base = File(directory, name)
            val archived = ".complete" in suffixes
            if (archived) {
                require(suffixes == setOf(".complete"))
                val plan = load(database, base, File(base.path + ".complete").readBytes())
                require(plan.phase == "complete"); validateSet(plan, true)
                Candidate(base, plan, true, false, false)
            } else {
                val newOnly = "" !in suffixes && ".bak" !in suffixes
                val selected = File(base.path + if (".bak" in suffixes) ".bak" else if (newOnly) ".new" else "")
                val plan = load(database, base, selected.readBytes())
                if (newOnly) originalSetIntact(plan) else validateSet(plan, false)
                Candidate(base, plan, false, newOnly, ".new" in suffixes || ".bak" in suffixes)
            }
        }
    }
    private fun decision(database: File, candidates: List<Candidate>): Decision {
        val pending = candidates.any { !it.archived }
        if (!pending && !database.exists() && sidecars.any { File(database.path + it).exists() }) return Decision("blocked_orphan_sidecars")
        return Decision(when {
            candidates.any { it.repair } -> "needs_manifest_recovery"
            pending -> "needs_recovery"
            candidates.isNotEmpty() -> "clean_with_archive"
            else -> "clean"
        }, candidates.map { it.plan })
    }
    fun inspect(database: File): Decision = try {
        val db = database.canonicalFile; decision(db, candidates(db))
    } catch (_: Exception) { Decision("blocked_manifest") }

    /** Checked cleanup/restore for committed base/bak; special evidence-based
     * promotion only for a valid first prepared .new with the entire original
     * source set unchanged and every quarantine destination absent.
     */
    internal fun recover(database: File, proof: () -> Unit, io: StateIo = AndroidStateIo): Decision {
        proof(); val db = database.canonicalFile
        val inventory = candidates(db)
        for (candidate in inventory.filter { !it.archived }) {
            val base = candidate.base
            if (candidate.newOnly) {
                proof(); originalSetIntact(candidate.plan)
                val fresh = StoragePaths.within(db.parentFile!!, File(base.path + ".new"))
                val expected = fresh.readBytes()
                require(load(db, base, expected).json() == candidate.plan.json())
                io.syncFile(fresh); proof(); originalSetIntact(candidate.plan)
                require(!base.exists() && !File(base.path + ".bak").exists())
                io.rename(fresh, base); io.syncDirectory(db.parentFile!!)
                require(base.readBytes().contentEquals(expected))
            }
            CheckedAtomicState(base, proof, io).read({ bytes ->
                validateSet(load(db, base, bytes), false)
            }) { base.readBytes() }
        }
        proof(); return inspect(db).also { check(it.status !in setOf("blocked_manifest","needs_manifest_recovery")); proof() }
    }
}


/** Scoped facade; generic PrivateFiles/GC never gains database-root access. */
class QuarantineFiles internal constructor(private val database: File) {
    private fun ownerProof(owner: HeldStateLock) {
        require(database.name == "campaign_control_v1.db")
        owner.checkPath(File(database.parentFile,"campaign_owner.lock"))
    }
    /** Called only before first open/create, or after an actual SQLite close
     * ACK. A process-life owner excludes all participating old/new processes. */
    fun resumeForOwner(owner:HeldStateLock) {
        ownerProof(owner)
        val decision=recoverBeforeOpenForOwner(owner)
        check(decision.status in setOf("clean","clean_with_archive","needs_recovery")){decision.status}
        val pending=decision.operations.filter {it.file.exists()}
        check(pending.size<=1){"quarantine_multiple_pending"}
        // Validate the complete operation before any of its files move.
        pending.forEach {it.recordedMoves {ownerProof(owner)}}
        pending.forEach {finishForOwner(it,owner)}
        beforeOpenForOwner(owner)
    }
    fun quarantineForOwner(owner:HeldStateLock) {
        resumeForOwner(owner)
        ownerProof(owner)
        val operation=UUID.randomUUID().toString()
        val destinations=listOf("","-wal","-shm","-journal").map {File(database.path+it+".corrupt."+operation)}
        val plan=captureForOwner(operation,destinations,owner)
        check(plan.entries.any{it.present}){"quarantine_no_original_files"}
        persistForOwner(plan,owner)
        StorageIoFaults.step("quarantine_prepared",database)
        finishForOwner(plan,owner)
        beforeOpenForOwner(owner)
    }
    private fun finishForOwner(initial:QuarantineManifest,owner:HeldStateLock) {
        var current=initial.recordedMoves {ownerProof(owner)}
        for(entry in current.entries) {
            ownerProof(owner)
            current=current.recordedMoves {ownerProof(owner)}
            val move=current.entries.single{it.suffix==entry.suffix}
            if(move.present&&!move.moved) {
                val source=StoragePaths.within(database.parentFile!!,File(database.path+move.suffix))
                AndroidStateIo.rename(source,move.destination)
                AndroidStateIo.syncDirectory(database.parentFile!!)
                StorageIoFaults.step("quarantine_moved",source)
                current=current.recordedMoves {ownerProof(owner)}
                persistForOwner(current,owner)
            }
        }
        current=current.recordedMoves {ownerProof(owner)}
        persistForOwner(current,owner)
        archiveForOwner(current,owner)
        StorageIoFaults.step("quarantine_archived",database)
    }
    private fun requireOpenable(proof: () -> Unit, recoverMetadata: Boolean = false) {
        proof(); val decision = if (recoverMetadata) DatabaseStartupRecovery.recover(database, proof) else inspectBeforeOpen()
        check(decision.status in setOf("clean","clean_with_archive")) { decision.status }
        if (decision.status == "clean_with_archive") AndroidStateIo.syncDirectory(database.parentFile!!)
        proof()
    }
    fun beforeOpen(connection: DatabaseCoordinator.Connection) = requireOpenable({ connection.checkFor(database) })
    fun beforeOpenForOwner(owner: HeldStateLock) = requireOpenable({ ownerProof(owner) }, true)
    // Personal callers must release their connection, drain/close actual SQLite
    // handles and obtain Exchange before repairing startup metadata.
    fun recoverBeforeOpen(exchange: DatabaseCoordinator.Exchange): DatabaseStartupRecovery.Decision =
        DatabaseStartupRecovery.recover(database, { exchange.checkFor(database) })
    fun recoverBeforeOpenForOwner(owner: HeldStateLock): DatabaseStartupRecovery.Decision =
        DatabaseStartupRecovery.recover(database, { ownerProof(owner) })
    fun inspectBeforeOpen(): DatabaseStartupRecovery.Decision = DatabaseStartupRecovery.inspect(database)
    fun capture(operation: String, destinations: List<File>, exchange: DatabaseCoordinator.Exchange): QuarantineManifest =
        QuarantineManifest.capture(database, operation, destinations) { exchange.checkFor(database) }
    fun persist(plan: QuarantineManifest, exchange: DatabaseCoordinator.Exchange) {
        require(plan.database == database); plan.persist({ exchange.checkFor(database) })
    }
    fun recordedMoves(plan: QuarantineManifest, exchange: DatabaseCoordinator.Exchange): QuarantineManifest {
        require(plan.database == database); return plan.recordedMoves { exchange.checkFor(database) }
    }
    fun archive(plan: QuarantineManifest, exchange: DatabaseCoordinator.Exchange) {
        require(plan.database == database); plan.archive({ exchange.checkFor(database) })
    }
    // Existing campaign process owner is a different lifetime/lock policy.
    // No new owner lock, release-on-detach or lease policy is introduced.
    fun captureForOwner(operation: String, destinations: List<File>, owner: HeldStateLock): QuarantineManifest =
        QuarantineManifest.capture(database, operation, destinations) { ownerProof(owner) }
    fun persistForOwner(plan: QuarantineManifest, owner: HeldStateLock) {
        require(plan.database == database); plan.persist({ ownerProof(owner) })
    }
    fun recordedMovesForOwner(plan: QuarantineManifest, owner: HeldStateLock): QuarantineManifest {
        require(plan.database == database); return plan.recordedMoves { ownerProof(owner) }
    }
    fun archiveForOwner(plan: QuarantineManifest, owner: HeldStateLock) {
        require(plan.database == database); plan.archive({ ownerProof(owner) })
    }
}
