package com.fentanest.app_file_storage

import android.content.Context
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest

const val CONTROL_PUBLISH_STRATEGY = "owner_locked_rename"

/**
 * Journaled no-clobber publication (optlink-4.1 Q2, OWNER sole owner).
 *
 * Control uses an owner-locked rename of the exact stage into an absent target.
 * Retained personal publication uses link_then_unlink: the stage is hard-linked to
 * the exact target path (a no-clobber creation — an existing target is never
 * overwritten), then only the stage alias is unlinked. The whole link/unlink
 * is NOT an atomic rename: durability comes from the journal
 * (PLANNED -> TARGET_DURABLE -> PUBLISHED) plus a directory fsync after each
 * step. A restart re-enters the same operation through [publishNoReplace] and
 * follows the durable phase x actual aliases table; anything else is a typed
 * refusal that preserves every byte (no replace/copy/delete fallback).
 *
 * Boundaries (never relaxed here):
 * - Only this primitive may process the temporary two-alias (nlink==2) pair.
 *   Generic S1 guards (checked_stat/check_leaf/sr_unlink, and every generic
 *   unlink/rename path) keep rejecting multiple links.
 * - The caller's engine owner comes from the plugin channel identity, never
 *   from a caller-supplied string; an optional held-exchange token is checked
 *   against the actual ownership registry.
 * - EXDEV/EPERM/unsupported filesystems refuse with the source preserved.
 * - Real-device filesystem support is NOT_RUN; host fakes never claim it.
 */
data class PublishEntry(
    val op: String,
    val stage: String,
    val target: String,
    val expectedHash: String,
    val epoch: Long,
    val strategy: String = "link_then_unlink",
    val exchangeToken: String? = null,
    /**
     * Original publication authorization (optlink-4.5 Q-a): {recoveryId,
     * original sourceCheckId, candidateEpoch}, issued by the native private
     * coordinator projecting its actually held plan — never caller strings.
     * Null ONLY for a positively known original non-control personal creator.
     * The journal (format2) carries it explicitly; re-entry requires equality.
     * A control publication without a matching programRef is refused.
     */
    val programRef: PublishProgramRef? = null,
    /**
     * Original creation binding (optlink-4.9): the creationOperationId minted
     * at genesis and persisted in the no-backup creation-scope record and the
     * SQL receipt v2 in the SAME genesis transaction. Personal publications
     * require it; the primitive matches it (and the record's logicalStore)
     * against the fixed record file on fresh AND re-entry paths. Null never
     * opens a personal publication.
     */
    val creationOp: String? = null,
) {
    init {
        require(op.isNotEmpty() && stage.isNotEmpty() && target.isNotEmpty())
        require(expectedHash.isNotEmpty() && (strategy == "link_then_unlink" || strategy == CONTROL_PUBLISH_STRATEGY))
        require(programRef == null || programRef.isValid())
    }
}

/**
 * Original publication authorization (optlink-4.5 Q-a). `sourceCheckId` is
 * the ORIGINAL source checkId pinned before entry/publication — it never
 * follows the rotating current challenge. `candidateEpoch` must match the
 * native original plan's UUID; `recoveryId` alone is not enough.
 */
data class PublishProgramRef(
    val recoveryId: String,
    val sourceCheckId: String,
    val candidateEpoch: String,
) {
    fun isValid(): Boolean =
        recoveryId.isNotEmpty() && sourceCheckId.isNotEmpty() && candidateEpoch.isNotEmpty()
}

enum class PublishPhase { PLANNED, TARGET_DURABLE, PUBLISHED }

/** Durable journal record of one publication. All fields are identity.
 * Format 2 carries the explicit programRef (null = personal creator);
 * format 1 journals predate it and always read as programRef null. */
data class PublishRecord(
    val op: String,
    val stage: String,
    val target: String,
    val dev: Long,
    val ino: Long,
    val hash: String,
    val epoch: Long,
    val strategy: String,
    val phase: PublishPhase,
    val programRef: PublishProgramRef? = null,
    /** Journal format that wrote this record (1 = legacy, 2 = scope-era). */
    val format: Int = 2,
)

/** Phase writer: persists phase commits. Owned by the caller's journal. */
interface PublishPhaseWriter {
    /** Last committed record, or null when no journal exists. */
    fun read(): PublishRecord?
    /** Durable commit (the writer fsyncs file and directory). */
    fun commit(record: PublishRecord)
}

sealed interface PublishOutcome {
    data object Published : PublishOutcome
    /** Typed refusal; every byte is preserved. See [PublishRefusal]. */
    data class Refused(val code: String) : PublishOutcome
}

/** Closed refusal codes (values, asserted by tests). */
object PublishRefusal {
    const val STAGE_MISSING = "stage_missing"
    const val STAGE_CHANGED = "stage_changed"
    const val TARGET_EXISTS = "target_exists"
    const val CONFLICT = "conflict"
    const val CORRUPT_PRESERVED = "corrupt_preserved"
    const val JOURNAL_CORRUPT = "journal_corrupt"
    const val UNSUPPORTED = "unsupported"
    const val OWNER_DETACHED = "owner_detached"
}

/** Syscall seam. Production uses android.system.Os; tests inject a fake. */
interface PublishSyscalls {
    data class Identity(val dev: Long, val ino: Long, val nlink: Long, val regular: Boolean)
    /** Null when the path does not exist. Never follows a trailing symlink. */
    fun stat(path: String): Identity?
    fun rename(stage: String, target: String): Unit = throw UnsupportedOperationException("rename")
    fun link(stage: String, target: String)
    fun unlink(path: String)
    fun syncDir(dir: String)
    fun sha256(path: String): String
}

internal object AndroidPublishSyscalls : PublishSyscalls {
    override fun stat(path: String): PublishSyscalls.Identity? {
        val s = try { Os.lstat(path) } catch (e: android.system.ErrnoException) {
            if (e.errno == OsConstants.ENOENT) return null else throw e
        }
        return PublishSyscalls.Identity(
            dev = s.st_dev, ino = s.st_ino, nlink = s.st_nlink,
            regular = OsConstants.S_ISREG(s.st_mode),
        )
    }
    override fun rename(stage: String, target: String) = Os.rename(stage, target)
    override fun link(stage: String, target: String) = Os.link(stage, target)
    override fun unlink(path: String) = Os.remove(path)
    override fun syncDir(dir: String) {
        val fd = Os.open(dir, OsConstants.O_RDONLY, 0)
        try { Os.fsync(fd) } finally { Os.close(fd) }
    }
    override fun sha256(path: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
        File(path).inputStream().use { input ->
            val buffer = ByteArray(65536)
            while (true) { val n = input.read(buffer); if (n < 0) break; digest.update(buffer, 0, n) }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}

/** File byte-ops seam for the phase journal. Production fsyncs the file
 * descriptor itself before any rename; tests inject ordering and failure.
 * Failures surface as [java.io.IOException] and are never swallowed. */
interface PublishFileOps {
    fun exists(path: String): Boolean
    fun readBytes(path: String): ByteArray
    fun writeBytesSynced(path: String, bytes: ByteArray)
    fun rename(from: String, to: String)
    fun deleteIfExists(path: String)
}

internal object RealPublishFileOps : PublishFileOps {
    override fun exists(path: String): Boolean = File(path).isFile
    override fun readBytes(path: String): ByteArray = File(path).readBytes()
    override fun writeBytesSynced(path: String, bytes: ByteArray) {
        val out = java.io.FileOutputStream(path)
        try {
            out.write(bytes)
            out.fd.sync()
        } finally {
            out.close()
        }
    }
    override fun rename(from: String, to: String) {
        check(File(from).renameTo(File(to))) { "publish_journal_commit" }
    }
    override fun deleteIfExists(path: String) {
        File(path).delete()
    }
}

/** File-backed phase writer: `<target>.publish-journal`.
 * Order: file bytes + file fsync, directory fsync, rename, directory fsync.
 * A commit failure throws (typed refusal at the call site); a leftover tmp
 * is removed best-effort without masking the original error. */
class FilePublishPhaseWriter(
    internal val journal: File,
    private val io: PublishSyscalls = AndroidPublishSyscalls,
    private val files: PublishFileOps = RealPublishFileOps,
) : PublishPhaseWriter {
    internal fun withJournalPath(file: File): FilePublishPhaseWriter =
        if (file == journal) this else FilePublishPhaseWriter(file, io, files)

    override fun read(): PublishRecord? {
        if (!files.exists(journal.path)) return null
        val raw = try {
            files.readBytes(journal.path).toString(Charsets.UTF_8)
        } catch (_: Exception) {
            throw PublishJournalCorrupt()
        }
        return try { parse(raw) } catch (_: Exception) { throw PublishJournalCorrupt() }
    }
    override fun commit(record: PublishRecord) {
        val bytes = serialize(record).toByteArray(Charsets.UTF_8)
        val tmp = File(journal.path + ".tmp")
        try {
            files.writeBytesSynced(tmp.path, bytes)
        } catch (e: Exception) {
            runCatching { files.deleteIfExists(tmp.path) }
            throw e
        }
        io.syncDir(journal.parentFile!!.path)
        try {
            files.rename(tmp.path, journal.path)
        } catch (e: Exception) {
            runCatching { files.deleteIfExists(tmp.path) }
            throw e
        }
        io.syncDir(journal.parentFile!!.path)
    }
    internal fun serialize(r: PublishRecord): String = buildString {
        append("{")
        append("\"format\":${r.format},")
        append("\"op\":${json(r.op)},\"stage\":${json(r.stage)},\"target\":${json(r.target)},")
        append("\"dev\":${r.dev},\"ino\":${r.ino},")
        append("\"hash\":${json(r.hash)},\"epoch\":${r.epoch},")
        append("\"strategy\":${json(r.strategy)},\"phase\":${json(r.phase.name)},")
        if (r.format != 1) {
            append("\"programRef\":")
            val ref = r.programRef
            if (ref == null) {
                append("null")
            } else {
                append("{\"recoveryId\":${json(ref.recoveryId)},")
                append("\"sourceCheckId\":${json(ref.sourceCheckId)},")
                append("\"candidateEpoch\":${json(ref.candidateEpoch)}}")
            }
        }
        append("}")
    }
    internal fun parse(raw: String): PublishRecord {
        val map = org.json.JSONObject(raw)
        val format = map.getInt("format")
        check(format == 1 || format == 2) { "publish_journal_format" }
        val keys = map.keys().asSequence().toSet()
        val base = setOf("format", "op", "stage", "target", "dev", "ino", "hash", "epoch", "strategy", "phase")
        if (format == 1) {
            check(keys == base) { "publish_journal_keys" }
        } else {
            check(keys == base + "programRef") { "publish_journal_keys" }
        }
        val ref = if (format == 1 || map.isNull("programRef")) {
            null
        } else {
            val m = map.getJSONObject("programRef")
            PublishProgramRef(
                recoveryId = m.optString("recoveryId", ""),
                sourceCheckId = m.optString("sourceCheckId", ""),
                candidateEpoch = m.optString("candidateEpoch", ""),
            ).also { check(it.isValid()) { "publish_journal_program_ref" } }
        }
        return PublishRecord(
            op = map.getString("op"), stage = map.getString("stage"), target = map.getString("target"),
            dev = map.getLong("dev"), ino = map.getLong("ino"),
            hash = map.getString("hash"), epoch = map.getLong("epoch"),
            strategy = map.getString("strategy"), phase = PublishPhase.valueOf(map.getString("phase")),
            programRef = ref, format = format,
        ).also {
            check(it.op.isNotEmpty() && it.stage.isNotEmpty() && it.target.isNotEmpty() && it.hash.isNotEmpty()) { "publish_journal_empty" }
        }
    }
    private fun json(s: String): String = org.json.JSONObject.quote(s)
}

class PublishJournalCorrupt : IllegalStateException("publish_journal_corrupt")

private val publishLocks = java.util.concurrent.ConcurrentHashMap<String, Any>()
private fun publishLock(key: String) = publishLocks.computeIfAbsent(key) { Any() }

/** Fixed creation-scope record read (optlink-4.9 gate 1). The record file is
 * ground truth for the personal scope; anything but a parsed record reads as
 * null (including an unresolvable canonical identity — never an inferred key).
 * Scope-era paths fail closed on null. */
private fun readCreationRecord(recordRoot: File, canonicalTarget: String?): CreationScopeRecord.Record? {
    if (canonicalTarget == null) return null
    return try {
        val file = CreationScopeRecord.fileFor(recordRoot, canonicalTarget)
        if (!file.isFile) return null
        CreationScopeRecord.decode(file.readText(Charsets.UTF_8))
    } catch (_: Exception) {
        null
    }
}

/** The claim, the entry and the fixed record file must agree. Null never matches. */
private fun recordMatches(
    record: CreationScopeRecord.Record?,
    canonicalTarget: String,
    creationOp: String?,
): Boolean {
    if (record == null || creationOp == null) return false
    return record.logicalStore == canonicalTarget && record.creationOperationId == creationOp
}

/**
 * Journaled no-clobber publication of one exact pair.
 *
 * @param proof the caller's owner proof (entry + link/unlink/commit/fsync
 *   points re-check it; see the conditional agreement). Never a raw string.
 * @param fault test-only crash injection point; production passes none.
 *   Point names: "link", "target_sync", "commit_target_durable", "unlink",
 *   "stage_sync", "commit_published".
 */
fun NativeStorage.publishNoReplace(
    context: Context,
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)? = null,
): PublishOutcome {
    // Product boundary: only the two product proof kinds enter. Test-only
    // seams (e.g. the recording proof) call the internal entry point
    // directly and can never authorize a product publication.
    require(proof is PersonalOwnerProof || proof is ControlOwnerProof) {
        "publish_proof_kind"
    }
    val roots = StoragePaths.privateRoots(context.applicationContext) +
        listOf(context.applicationContext.getDatabasePath("placeholder").parentFile!!)
    val syscalls = NativeStorage.effectivePublishSyscalls()
    val app = context.applicationContext
    return publishNoReplaceInternal(
        entry, writer, proof, roots, syscalls,
        PublishNamespaces.personalRoot(app), PublishNamespaces.controlRoot(app),
        CreationScopeRecord.root(app), fault,
    )
}

internal fun publishNoReplaceInternal(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    proof: PublishOwnerProof,
    roots: List<File>,
    io: PublishSyscalls,
    personalRoot: File,
    controlRoot: File,
    recordRoot: File,
    fault: ((String) -> Unit)? = null,
): PublishOutcome {
    try {
        proof.checkHeld()
    } catch (_: Exception) {
        return PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED)
    }
    if (entry.op.isEmpty() || entry.stage.isEmpty() || entry.target.isEmpty() || entry.expectedHash.isEmpty()) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    val stage = try { StoragePaths.withinAny(roots, File(entry.stage)) } catch (_: Exception) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    val target = try { StoragePaths.withinAny(roots, File(entry.target)) } catch (_: Exception) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    if (stage == target) return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    // Fixed-namespace scope classification (P2-2/P2-4). Only these two roots
    // exist; anything else is unknown scope and refused.
    val scope = try {
        when (target.parentFile) {
            personalRoot.canonicalFile -> "personal"
            controlRoot.canonicalFile -> "control"
            else -> return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
    } catch (_: Exception) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    // Exact fixed names (P2-4): journal/stage paths are derived, never caller-chosen.
    val checkedWriter = if (writer is FilePublishPhaseWriter) {
        val checkedJournal = try { StoragePaths.withinAny(roots, writer.journal) } catch (_: Exception) {
            return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
        if (checkedJournal != File(target.path + ".publish-journal")) {
            return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
        writer.withJournalPath(checkedJournal)
    } else writer
    if (stage != File(target.path + ".publish-stage")) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    if (entry.strategy == CONTROL_PUBLISH_STRATEGY && scope != "control") {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    if (scope == "personal") {
        // Personal creator path only: a control proof or a programRef here
        // is a category error, never a personal publication.
        if (proof is ControlOwnerProof) return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        if (entry.programRef != null) return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        // Original-creation binding (optlink-4.9): the proof claim, the entry
        // and the fixed no-backup record must agree. Null never opens a
        // personal publication; a missing record refuses on fresh AND on
        // scope-era re-entry (legacy format1 journals without a record are
        // grandfathered, see runPublish). The test-only recording seam
        // bypasses the claim (it exists to count checks, never product).
        if (proof is PersonalOwnerProof) {
            val checkedClaim = try { StoragePaths.withinAny(roots, proof.boundTarget) } catch (_: Exception) {
                return PublishOutcome.Refused(PublishRefusal.CONFLICT)
            }
            if (proof.creationOp != entry.creationOp || checkedClaim != target) {
                return PublishOutcome.Refused(PublishRefusal.CONFLICT)
            }
        } else if (proof !is RecordingOwnerProofForTest) {
            return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
    } else {
        // Control target: requires a control proof with a matching immutable
        // authorization. A null ref never opens a control publication.
        val auth = (proof as? ControlOwnerProof)?.authorization
            ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        val ref = entry.programRef ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        if (ref != auth.programRef || entry.op != auth.operationId ||
            entry.epoch != auth.publicationEpoch || entry.expectedHash != auth.stageSha256
        ) {
            return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
    }
    val boundToken = proof.exchangeToken ?: entry.exchangeToken
    boundToken?.let { token ->
        if (!DatabaseBridge.checkPublishExchange(proof.ownerId, token)) {
            return PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED)
        }
    }
    // One publication per target at a time (memory gate is NOT the safety;
    // the journal + OS lock file are — this only serializes this process).
    val lockFile = File(target.path + ".publish-lock")
    synchronized(publishLock(target.canonicalPath)) {
        RandomAccessFile(lockFile, "rw").use { handle ->
            handle.channel.lock().use {
                return runPublish(entry, checkedWriter, stage, target, io, proof, recordRoot, fault)
            }
        }
    }
}

/** Canonical identity without silent fallback (P1-2/P2-1): null means the
 * parent does not exist yet and no key may be inferred. Callers fail closed. */
private fun canonicalOrNull(path: String): String? =
    try {
        CreationScopeRecord.canonicalize(path)
    } catch (_: IllegalArgumentException) {
        null
    }

private fun runPublish(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    stage: File,
    target: File,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    recordRoot: File,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    // The fixed creation-scope record is ground truth for personal scope
    // (optlink-4.9). Missing/unreadable/malformed all read as null here:
    // scope-era paths fail closed on null, legacy format1 paths are
    // grandfathered by the journal check in reenter. An unresolvable
    // canonical identity is also null (explicit refusal downstream, never
    // an inferred key).
    val record = readCreationRecord(recordRoot, canonicalOrNull(target.path))
    val journal = try { writer.read() } catch (_: PublishJournalCorrupt) {
        return PublishOutcome.Refused(PublishRefusal.JOURNAL_CORRUPT)
    } catch (_: Exception) {
        return PublishOutcome.Refused(PublishRefusal.JOURNAL_CORRUPT)
    }
    if (journal != null && (journal.op != entry.op || journal.stage != stage.path || journal.target != target.path ||
            journal.hash != entry.expectedHash || journal.epoch != entry.epoch || journal.strategy != entry.strategy)
    ) {
        // Changed evidence with the same checkId is rejected; a timeout must
        // never invent a new intake. Preserve everything.
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    if (journal != null && journal.programRef != entry.programRef) {
        // Program binding mismatch: an old control record without binding is
        // preserved/refused, never inferred personal; a personal entry never
        // resumes a control publication (and vice versa).
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    val stageId = io.stat(stage.path)
    val targetId = io.stat(target.path)
    if (stageId != null && !stageId.regular) return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    if (targetId != null && !targetId.regular) return PublishOutcome.Refused(PublishRefusal.CONFLICT)

    if (journal == null) {
        if (stageId == null) return PublishOutcome.Refused(PublishRefusal.STAGE_MISSING)
        if (targetId != null) return PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS)
        return freshPublish(entry, writer, stage, target, stageId, io, proof, record, fault)
    }
    if (entry.strategy == CONTROL_PUBLISH_STRATEGY) {
        return resumeControlRename(writer, journal, stage, target, io, proof, fault)
    }
    return reenter(entry, writer, journal, stage, target, stageId, targetId, io, proof, record, fault)
}

private fun freshPublish(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    stage: File,
    target: File,
    stageId: PublishSyscalls.Identity,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    record: CreationScopeRecord.Record?,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    // Fresh personal publication requires the creation-scope record: the
    // claim, the entry and the fixed record file must agree. No record (or a
    // claim without ground truth) is never a first creation. An unresolvable
    // canonical identity refuses explicitly (no inferred key).
    if (proof is PersonalOwnerProof) {
        val canonical = canonicalOrNull(target.path)
            ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        if (!recordMatches(record, canonical, entry.creationOp)) {
            return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
    }
    // Stage must be complete and unlinked before it can be published.
    if (stageId.nlink != 1L) return PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED)
    if (io.sha256(stage.path) != entry.expectedHash) return PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED)
    val record = PublishRecord(
        op = entry.op, stage = stage.path, target = target.path,
        dev = stageId.dev, ino = stageId.ino, hash = entry.expectedHash,
        epoch = entry.epoch, strategy = entry.strategy, phase = PublishPhase.PLANNED,
        programRef = entry.programRef,
    )
    commitPhase(writer, record, proof)?.let { return it }
    return if (entry.strategy == CONTROL_PUBLISH_STRATEGY) {
        resumeControlRename(writer, record, stage, target, io, proof, fault)
    } else {
        linkThenUnlink(entry, writer, record, stage, target, io, proof, fault)
    }
}

/** Journal commit with a typed refusal: the hold is rechecked first, then an
 * I/O failure preserves every byte and stays retryable (the phase did not
 * advance), so it refuses as corrupt-preserved instead of throwing.
 * Programming errors propagate. */
private fun commitPhase(
    writer: PublishPhaseWriter,
    record: PublishRecord,
    proof: PublishOwnerProof,
): PublishOutcome? {
    checkOwner(proof)?.let { return it }
    return try {
        writer.commit(record)
        null
    } catch (e: java.io.IOException) {
        PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED)
    }
}

/** Owner hold recheck at a gate point. Lost hold halts with preservation
 * (OWNER_DETACHED), never completes by boolean. */
private fun checkOwner(proof: PublishOwnerProof): PublishOutcome? {
    return try {
        proof.checkHeld()
        null
    } catch (_: Exception) {
        PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED)
    }
}

/** All creators of the control target hold the same campaign owner lock. The target OS lock
 * additionally serializes publication. A PLANNED entry may have already moved its exact inode. */
private fun resumeControlRename(
    writer: PublishPhaseWriter,
    record: PublishRecord,
    stage: File,
    target: File,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    fun matches(id: PublishSyscalls.Identity?) =
        id != null && id.regular && id.nlink == 1L && id.dev == record.dev && id.ino == record.ino

    checkOwner(proof)?.let { return it }
    val stageId = io.stat(stage.path)
    if (stageId != null) {
        if (record.phase != PublishPhase.PLANNED) return PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED)
        if (!matches(stageId) || io.sha256(stage.path) != record.hash) {
            return PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED)
        }
        checkOwner(proof)?.let { return it }
        if (io.stat(target.path) != null) return PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS)
        try {
            io.rename(stage.path, target.path)
        } catch (e: android.system.ErrnoException) {
            return renameRefusal(e.errno)
        } catch (e: PublishErrno) {
            return renameRefusal(e.errno)
        }
        fault?.invoke("rename")
    }

    if (io.stat(stage.path) != null || !matches(io.stat(target.path)) ||
        (record.phase != PublishPhase.PUBLISHED && io.sha256(target.path) != record.hash)
    ) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    io.syncDir(target.parentFile!!.path)
    checkOwner(proof)?.let { return it }
    if (record.phase == PublishPhase.PLANNED) {
        fault?.invoke("target_sync")
        commitPhase(writer, record.copy(phase = PublishPhase.TARGET_DURABLE), proof)?.let { return it }
        fault?.invoke("commit_target_durable")
    }
    if (record.phase != PublishPhase.PUBLISHED) {
        commitPhase(writer, record.copy(phase = PublishPhase.PUBLISHED), proof)?.let { return it }
        fault?.invoke("commit_published")
    }
    return PublishOutcome.Published
}

private fun renameRefusal(errno: Int) = PublishOutcome.Refused(when (errno) {
    OsConstants.EEXIST -> PublishRefusal.TARGET_EXISTS
    OsConstants.EXDEV, OsConstants.EPERM, OsConstants.EACCES, OsConstants.EOPNOTSUPP, OsConstants.ENOSYS ->
        PublishRefusal.UNSUPPORTED
    else -> PublishRefusal.CONFLICT
})

/** Shared tail: link (no-clobber) -> target fsync -> TARGET_DURABLE -> unlink stage -> PUBLISHED.
 * The owner hold is rechecked before the link and after the target-dir fsync
 * (same target OS lock held throughout). */
private fun linkThenUnlink(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    planned: PublishRecord,
    stage: File,
    target: File,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    checkOwner(proof)?.let { return it }
    // Re-verify the exact pair immediately before link, under the same target
    // OS lock: a swapped stage (different inode/content) must not be linked.
    val preLink = io.stat(stage.path)
    if (preLink == null || preLink.nlink != 1L || preLink.dev != planned.dev ||
        preLink.ino != planned.ino || io.sha256(stage.path) != planned.hash
    ) {
        return PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED)
    }
    try {
        io.link(stage.path, target.path)
    } catch (e: android.system.ErrnoException) {
        return linkErrno(entry, writer, planned, stage, target, e.errno, io, proof, fault)
    } catch (e: PublishErrno) {
        return linkErrno(entry, writer, planned, stage, target, e.errno, io, proof, fault)
    }
    fault?.invoke("link")
    return afterLink(entry, writer, planned, stage, target, io, proof, fault)
}

private fun linkErrno(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    planned: PublishRecord,
    stage: File,
    target: File,
    errno: Int,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    // EEXIST without exact same-op proof is not success: only our own pair
    // (same device + inode as the planned stage) may continue.
    if (errno == OsConstants.EEXIST) {
        val stageId = io.stat(stage.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        val targetId = io.stat(target.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
        if (targetId.dev == stageId.dev && targetId.ino == stageId.ino &&
            targetId.nlink == 2L && stageId.nlink == 2L &&
            io.sha256(stage.path) == planned.hash
        ) {
            fault?.invoke("link")
            return afterLink(entry, writer, planned, stage, target, io, proof, fault)
        }
        return PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS)
    }
    // EXDEV/EPERM/unsupported: source preserved, never replace/copy/delete.
    if (errno == OsConstants.EXDEV || errno == OsConstants.EPERM || errno == OsConstants.EACCES ||
        errno == OsConstants.EOPNOTSUPP || errno == OsConstants.ENOSYS
    ) {
        return PublishOutcome.Refused(PublishRefusal.UNSUPPORTED)
    }
    return PublishOutcome.Refused(PublishRefusal.CONFLICT)
}

private fun afterLink(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    planned: PublishRecord,
    stage: File,
    target: File,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    // The pair must be exactly ours: same device/inode on both names, two
    // aliases total, expected content. Anything else is not our publication.
    val stageId = io.stat(stage.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    val targetId = io.stat(target.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    if (stageId.dev != targetId.dev || stageId.ino != targetId.ino ||
        stageId.nlink != 2L || targetId.nlink != 2L ||
        stageId.dev != planned.dev || stageId.ino != planned.ino ||
        io.sha256(stage.path) != planned.hash
    ) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    io.syncDir(target.parentFile!!.path)
    checkOwner(proof)?.let { return it }
    fault?.invoke("target_sync")
    commitPhase(writer, planned.copy(phase = PublishPhase.TARGET_DURABLE), proof)?.let { return it }
    fault?.invoke("commit_target_durable")
    return afterTargetDurable(entry, writer, planned, stage, target, io, proof, fault)
}

private fun afterTargetDurable(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    planned: PublishRecord,
    stage: File,
    target: File,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    // Unlink ONLY the original stage alias; the target alias is never touched.
    // The pair must still be the planned one (dev/ino checked against the
    // journal record, not just against each other).
    val stageId = io.stat(stage.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    val targetId = io.stat(target.path) ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    if (stageId.dev != targetId.dev || stageId.ino != targetId.ino ||
        stageId.dev != planned.dev || stageId.ino != planned.ino ||
        stageId.nlink != 2L || targetId.nlink != 2L ||
        io.sha256(stage.path) != planned.hash
    ) {
        return PublishOutcome.Refused(PublishRefusal.CONFLICT)
    }
    checkOwner(proof)?.let { return it }
    io.unlink(stage.path)
    fault?.invoke("unlink")
    io.syncDir(stage.parentFile!!.path)
    checkOwner(proof)?.let { return it }
    fault?.invoke("stage_sync")
    commitPhase(writer, planned.copy(phase = PublishPhase.PUBLISHED), proof)?.let { return it }
    fault?.invoke("commit_published")
    return PublishOutcome.Published
}

private fun reenter(
    entry: PublishEntry,
    writer: PublishPhaseWriter,
    journal: PublishRecord,
    stage: File,
    target: File,
    stageId: PublishSyscalls.Identity?,
    targetId: PublishSyscalls.Identity?,
    io: PublishSyscalls,
    proof: PublishOwnerProof,
    record: CreationScopeRecord.Record?,
    fault: ((String) -> Unit)?,
): PublishOutcome {
    if (proof is PersonalOwnerProof) {
        if (record == null) {
            // Legacy grandfathering: a format1 journal was written before the
            // scope era had records. Anything scope-era without a record is
            // tampered or incomplete — never resumed.
            if (journal.format != 1 || entry.creationOp != null) {
                return PublishOutcome.Refused(PublishRefusal.CONFLICT)
            }
        } else {
            val canonical = canonicalOrNull(target.path)
                ?: return PublishOutcome.Refused(PublishRefusal.CONFLICT)
            if (!recordMatches(record, canonical, entry.creationOp)) {
                return PublishOutcome.Refused(PublishRefusal.CONFLICT)
            }
        }
    }
    val pair = stageId != null && targetId != null &&
        stageId.dev == targetId.dev && stageId.ino == targetId.ino
    return when (journal.phase) {
        PublishPhase.PLANNED -> when {
            // Planned + stage only: verify original identity/hash, retry link.
            stageId != null && targetId == null -> {
                if (stageId.nlink != 1L || stageId.dev != journal.dev || stageId.ino != journal.ino ||
                    io.sha256(stage.path) != journal.hash
                ) {
                    PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED)
                } else {
                    linkThenUnlink(entry, writer, journal, stage, target, io, proof, fault)
                }
            }
            // Planned/target_durable publication in progress + exact pair.
            pair && targetId != null && stageId != null &&
                stageId.dev == journal.dev && stageId.ino == journal.ino &&
                stageId.nlink == 2L && targetId.nlink == 2L &&
                io.sha256(stage.path) == journal.hash -> {
                if (journal.phase == PublishPhase.PLANNED) {
                    afterLink(entry, writer, journal, stage, target, io, proof, fault)
                } else {
                    afterTargetDurable(entry, writer, journal, stage, target, io, proof, fault)
                }
            }
            // Planned + target only: never inferred completion.
            stageId == null && targetId != null ->
                PublishOutcome.Refused(PublishRefusal.CONFLICT)
            // Both absent, or anything unexpected: no choose/overwrite/delete.
            else -> PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
        PublishPhase.TARGET_DURABLE -> when {
            pair && targetId != null && stageId != null &&
                stageId.dev == journal.dev && stageId.ino == journal.ino &&
                stageId.nlink == 2L && targetId.nlink == 2L &&
                io.sha256(stage.path) == journal.hash ->
                afterTargetDurable(entry, writer, journal, stage, target, io, proof, fault)
            // Verified target_durable + target only: confirm the original
            // identity with a single alias. Content is not re-hashed: ordinary
            // use after publication may change it. Anything else is refused.
            stageId == null && targetId != null &&
                targetId.dev == journal.dev && targetId.ino == journal.ino &&
                targetId.nlink == 1L &&
                io.sha256(target.path) == journal.hash -> {
                io.syncDir(target.parentFile!!.path)
                checkOwner(proof)?.let { return it }
                commitPhase(writer, journal.copy(phase = PublishPhase.PUBLISHED), proof)?.let { return it }
                PublishOutcome.Published
            }
            // Durable target lost while stage remains: no re-publication.
            stageId != null && targetId == null ->
                PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED)
            else -> PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
        PublishPhase.PUBLISHED -> when {
            // Confirm the original single-alias target. Content is not
            // re-hashed: ordinary later use may change it — but the identity
            // (device/inode) and the collapsed alias count must match the
            // journal, or this is not our publication.
            stageId == null && targetId != null &&
                targetId.dev == journal.dev && targetId.ino == journal.ino &&
                targetId.nlink == 1L -> {
                io.syncDir(target.parentFile!!.path)
                PublishOutcome.Published
            }
            // Both names after published is not an in-progress pair.
            else -> PublishOutcome.Refused(PublishRefusal.CONFLICT)
        }
    }
}

/** Errno carrier for non-Android syscall seams (tests). */
class PublishErrno(val errno: Int) : java.io.IOException("publish_errno:$errno")
