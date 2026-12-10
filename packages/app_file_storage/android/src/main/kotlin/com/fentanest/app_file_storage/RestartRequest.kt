package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/**
 * D274-O4: the read-only OWNER view of the sharing-restart confirmation record
 * (`<noBackupFilesDir>/sharing-restart/request.json`, I0-1, nine keys) for native `get()`/`recover()`
 * (design §2.3 "V4-3"). Native never reads the record format itself: one owner of the format.
 *
 * What counts as a valid record is exactly what R2 Dart reads as one (`SharingRestartRecord.fromWire` +
 * `_validate`, `lib/services/sharing_restart_request.dart`, and Dart `jsonDecode`). The table is pinned by
 * `packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json`, which both sides read.
 * Nothing here writes.
 */
internal object RestartRequest {
    const val DIRECTORY = "sharing-restart"
    const val FILE = "request.json"
    const val SHARED_HISTORY = "shared_control_history_blocked"
    const val UNBOUND_LEGACY = "unbound_legacy_store_blocked"
    val sourceRefPattern = Regex("[0-9a-f]{64}")
    @Volatile internal var writeStepForTest: ((String) -> Unit)? = null
    data class Record(
        val state: String,
        val id: String,
        val eligibility: String,
        val sourceReason: String?,
        val sourceRef: String?,
        val requestedAtSec: Long,
        val failedStarts: Long,
        val outcome: String?,
    )

    sealed class Read {
        object Absent : Read()
        data class Present(val record: Record) : Read() {
            val state get() = record.state
        }
        object Unreadable : Read()
    }

    /** `restartRequestPending`: absent → false; `requested` → true; `applied`/`not_applied` → false; any read
     * failure or format violation → true (control is never opened over a record nobody can read). */
    fun pending(context: Context): Boolean = when (val r = read(context)) {
        Read.Absent -> false
        is Read.Present -> r.state == "requested"
        Read.Unreadable -> true
    }

    /** Absent only when the listing proves it (as Dart `slotExists`: a missing folder or a folder without the
     * name). A link anywhere on the path, a non-folder, an unlistable folder, a non-file, unreadable bytes,
     * malformed UTF-8 or any format violation is Unreadable — never Absent. */
    fun read(context: Context): Read = try {
        // The framework may report another spelling of this trusted root. Resolve
        // the root first; the request directory and file still reject links below it.
        val noBackup = context.applicationContext.noBackupFilesDir.canonicalFile
        val dir = File(noBackup, DIRECTORY)
        when {
            StoragePaths.isLink(dir) -> Read.Unreadable
            !dir.exists() -> Read.Absent
            !dir.isDirectory -> Read.Unreadable
            else -> {
                val names = dir.list() ?: throw java.io.IOException("restart request inventory")
                if (FILE !in names) Read.Absent else {
                    val file = StoragePaths.within(noBackup, File(dir, FILE))
                    if (!file.isFile) Read.Unreadable else parseRecord(file.readBytes())?.let { Read.Present(it) } ?: Read.Unreadable
                }
            }
        }
    } catch (_: Exception) { Read.Unreadable }

    /** Compare and install under OWNER's request/publication monitor. */
    fun installInitial(context: Context, bytes: ByteArray): String {
        val next = checkNotNull(parseRecord(bytes))
        check(next.state == "requested" && next.failedStarts == 0L)
        when (val current = read(context)) {
            Read.Unreadable -> return "unreadable"
            is Read.Present -> if (current.state == "requested") return "already_requested"
            Read.Absent -> Unit
        }
        write(context, bytes, next)
        return "installed"
    }

    /** Called with OWNER's request/publication monitor held. This slot is outside the move inventory. */
    fun writeV2(context: Context, bytes: ByteArray, current: Record) {
        val next = checkNotNull(parseRecord(bytes))
        require(next.sourceRef != null)
        check(current.state == "requested" && current.id == next.id &&
            current.eligibility == next.eligibility && current.sourceReason == next.sourceReason &&
            current.sourceRef == next.sourceRef && current.requestedAtSec == next.requestedAtSec)
        if (next.state == "requested") check(next.failedStarts == current.failedStarts + 1)
        else check(next.failedStarts == current.failedStarts)
        write(context, bytes, next)
    }

    private fun write(context: Context, bytes: ByteArray, next: Record) {
        val root = context.applicationContext.noBackupFilesDir.canonicalFile
        val dir = File(root, DIRECTORY)
        check(!StoragePaths.isLink(dir))
        if (!dir.exists()) {
            check(dir.mkdir())
            AndroidStateIo.syncDirectory(root)
        }
        val io = RecoveryFileIo.open(context, dir)
        val stage = io.ownedSubfolder("staging")
        stage.sweepAtomicStaging()
        io.writeAtomicFrom(
            stage, File(dir, FILE), bytes, AtomicPlace.REPLACE,
            { writeStepForTest?.invoke(it) },
            AtomicMovePoints("request_written", "request_file_synced", "request_moved", "request_directory_synced"),
        )
        check((read(context) as? Read.Present)?.record == next)
    }

    private val uuidV4 = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
    private val keys = setOf("formatVersion", "restartId", "state", "eligibility", "sourceReason", "requestedAtSec", "quarantineId", "outcome", "failedStarts")
    private val states = setOf("requested", "applied", "not_applied")
    private val verdicts = setOf("reset_without_workflow", "unbound_damage", "damaged_after_recovery", "control_row_unreadable", "source_mismatch_during_recovery")
    private val sourceReasons = setOf("source_community_absent", "source_uuid_absent", "auth_scope_inconsistent", "bound_incarnation_mismatch")
    private val unboundLegacyReasons = setOf("permanent_authority_instance_lost", "permanent_pre_authority_trace_unadoptable")
    /** R2 `SharingRestartRefusal` wires (517f9e80) + the I0-3 values of D274-R1-BLANKS-DECISION (§A·§D·§E D320):
     * `outcome` of a `not_applied` record may be any closed reason wire. */
    private val refusals = setOf(
        "healthy", "recovery_in_progress", "archive_or_candidate_mismatch", "quarantine_unfinished", "unsupported_schema",
        "legacy_adoption_in_progress", "journal_unreadable", "probe_io_failed", "probe_changed_while_reading", "probe_unexpected",
        "lineage_unclassified", "port_missing", "port_threw", "port_reply_malformed", "transfer_unresolved", "transfer_in_progress",
        "personal_account_change", "deletion_pending", "shared_store_unreadable", "official_scope_pending", "kakao_unlinked",
        "not_android", "source_reason_changed",
        "recovery_pending", "archive_orphan", "control_family_lost", "quarantine_manifest_invalid",
    )

    /** The record's state when R2 would read it as a valid record, else null. */
    fun parse(bytes: ByteArray): String? = parseRecord(bytes)?.state

    fun parseRecord(bytes: ByteArray): Record? {
        val text = try {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes)).toString()
        } catch (_: Exception) { return null }
        val w = try { DartJson(text).document() } catch (_: IllegalArgumentException) { return null }
        if (w !is Map<*, *>) return null
        val version = w["formatVersion"]
        if (version !is Long || version !in 1L..2L) return null
        val sharedHistory = version == 2L
        val verdict = w["eligibility"] as? String ?: return null
        val sourceRef: String?
        val rawReason: String?
        if (sharedHistory) {
            when (verdict) {
                SHARED_HISTORY -> {
                    if (w.keys != keys - "sourceReason" + "sourceRef") return null
                    sourceRef = (w["sourceRef"] as? String)?.takeIf(sourceRefPattern::matches) ?: return null
                    rawReason = null
                }
                UNBOUND_LEGACY -> {
                    if (w.keys != keys + "sourceRef") return null
                    sourceRef = (w["sourceRef"] as? String)?.takeIf(sourceRefPattern::matches) ?: return null
                    rawReason = (w["sourceReason"] as? String)?.takeIf { it in unboundLegacyReasons } ?: return null
                }
                else -> return null
            }
        } else {
            if (w.keys != keys) return null
            if (verdict !in verdicts) return null
            sourceRef = null
            val reason = w["sourceReason"]
            if (reason != null && !(reason is String && reason in sourceReasons)) return null
            if ((verdict == "source_mismatch_during_recovery") != (reason != null)) return null
            rawReason = reason
        }
        val id = w["restartId"] as? String ?: return null
        val at = w["requestedAtSec"] as? Long ?: return null
        val state = (w["state"] as? String)?.takeIf { it in states } ?: return null
        val q = w["quarantineId"]; val o = w["outcome"]
        if ((q != null && q !is String) || (o != null && o !is String)) return null
        val failed = w["failedStarts"] as? Long ?: return null
        if (!uuidV4.matches(id) || at < 0 || failed < 0) return null
        val ok = when (state) {
            "requested" -> q == null && o == null
            "applied" -> q == id && o == "applied"
            else -> q == null && (o == "now_healthy" || o in refusals ||
                (sharedHistory && o in setOf("shared_history_source_changed", "shared_upload_outstanding")))
        }
        return if (ok) Record(state, id, verdict, rawReason, sourceRef, at, failed, o) else null
    }

    /**
     * RFC 8259 JSON with Dart `jsonDecode` value typing: an integer literal that fits in 64 bits is a Long
     * (`-0` is 0), any other number a Double (Dart `double`); a duplicate key keeps the LAST value; only
     * space/tab/LF/CR are whitespace (no BOM); unescaped control characters, trailing content, comments, NaN,
     * leading zeros and trailing commas are refused. JSON null is Kotlin null.
     *
     * Not recursive (review RV-D274-O4 item 2): containers live on an explicit stack, so any nesting depth Dart
     * accepts is accepted here too, and no `Error` is caught.
     */
    private class DartJson(private val s: String) {
        private var i = 0
        private class Obj(val map: LinkedHashMap<String, Any?> = LinkedHashMap(), var key: String = "")
        private class Arr(val list: MutableList<Any?> = mutableListOf())

        fun document(): Any? {
            val stack = ArrayList<Any>()
            var result: Any? = null
            parse@ while (true) {
                // A value is expected here.
                ws(); require(i < s.length)
                var value: Any?
                when (s[i]) {
                    '{' -> {
                        i++; ws(); require(i < s.length)
                        if (s[i] == '}') { i++; value = LinkedHashMap<String, Any?>() }
                        else { val o = Obj(); o.key = key(); stack += o; continue@parse }
                    }
                    '[' -> {
                        i++; ws(); require(i < s.length)
                        if (s[i] == ']') { i++; value = mutableListOf<Any?>() }
                        else { stack += Arr(); continue@parse }
                    }
                    '"' -> value = str()
                    't' -> value = lit("true", true)
                    'f' -> value = lit("false", false)
                    'n' -> value = lit("null", null)
                    else -> value = num()
                }
                // A complete value: attach it to its container, closing containers as they end.
                while (true) {
                    val top = stack.lastOrNull() ?: run { result = value; break@parse }
                    ws(); require(i < s.length)
                    if (top is Obj) {
                        top.map.remove(top.key); top.map[top.key] = value
                        if (s[i] == ',') { i++; top.key = key(); continue@parse }
                        require(s[i] == '}'); i++
                        stack.removeAt(stack.size - 1); value = top.map
                    } else {
                        (top as Arr).list += value
                        if (s[i] == ',') { i++; continue@parse }
                        require(s[i] == ']'); i++
                        stack.removeAt(stack.size - 1); value = top.list
                    }
                }
            }
            ws(); require(i == s.length)
            return result
        }
        private fun key(): String {
            ws(); require(i < s.length && s[i] == '"'); val k = str()
            ws(); require(i < s.length && s[i] == ':'); i++
            return k
        }
        private fun ws() { while (i < s.length && s[i] in " \t\n\r") i++ }
        private fun lit(word: String, v: Any?): Any? { require(s.startsWith(word, i)); i += word.length; return v }
        private fun str(): String {
            i++; val b = StringBuilder()
            while (true) {
                require(i < s.length); val c = s[i++]
                when {
                    c == '"' -> return b.toString()
                    c == '\\' -> {
                        require(i < s.length)
                        when (val e = s[i++]) {
                            '"', '\\', '/' -> b.append(e)
                            'b' -> b.append('\b'); 'f' -> b.append('\u000c'); 'n' -> b.append('\n'); 'r' -> b.append('\r'); 't' -> b.append('\t')
                            'u' -> {
                                require(i + 4 <= s.length && s.substring(i, i + 4).all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' })
                                b.append(s.substring(i, i + 4).toInt(16).toChar()); i += 4
                            }
                            else -> throw IllegalArgumentException("escape")
                        }
                    }
                    c < ' ' -> throw IllegalArgumentException("control")
                    else -> b.append(c)
                }
            }
        }
        private val number = Regex("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?")
        private fun num(): Any {
            val start = i
            while (i < s.length && (s[i] in '0'..'9' || s[i] in "+-.eE")) i++
            val t = s.substring(start, i)
            require(number.matches(t))
            return if (t.none { it in ".eE" }) (t.toLongOrNull() ?: t.toDouble()) else t.toDouble()
        }
    }
}
