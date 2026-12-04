package com.fentanest.app_file_storage

import android.content.Context
import android.util.JsonReader
import android.util.JsonToken
import android.util.Xml
import org.json.JSONObject
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.StringReader

/** The persisted identity of the Standalone daily login worker. */
object PersonalLoginWork {
    const val NAME = "standalone-daily-login-check"
    const val TASK = "standaloneDailyLoginCheck"
    const val FREQUENCY = 86_400_000L
    const val DELAY = 21_600_000L
    const val DEFINITION = "fixed-entry-v1|standaloneDailyLoginCheck|86400000|21600000|true"
    const val LEGACY_PATH = "shared_prefs/community_native_work.xml"
    const val DEFINITION_KEY = "definition:$NAME"
    const val SCHEMA_KEY = "schema:$NAME"
    const val LAST_KEY = "last:$TASK"
    private const val FILE = "personal-login-work-v1.json"
    private const val MAX_PREFS_BYTES = 32 * 1024 * 1024
    private val outcomes = setOf(
        "started", "executed", "deferred", "not_eligible", "bootstrap_required",
        "bootstrap_failed", "interrupted", "schedule_registration_failed",
    )
    private val keys = setOf(DEFINITION_KEY, SCHEMA_KEY, LAST_KEY)

    data class Last(val runId: String, val outcome: String, val atMs: Long) {
        fun json() = JSONObject().put("task", TASK).put("run_id", runId)
            .put("outcome", outcome).put("at_ms", atMs)
    }

    data class State(val registered: Boolean = false, val last: Last? = null)

    fun isRegistration(unique: String, task: String, frequency: Long?, delay: Long, battery: Boolean) =
        unique == NAME && task == TASK && frequency == FREQUENCY && delay == DELAY && battery

    fun parseLast(value: String): Last? {
        val row = jsonFields(value)
        if (row.keys != setOf("task", "run_id", "outcome", "at_ms") || row["task"] != TASK) return null
        val run = row["run_id"] as? String ?: return null
        val outcome = row["outcome"] as? String ?: return null
        val at = row["at_ms"] as? Long ?: return null
        if (run.isEmpty() || at < 0 || outcome !in outcomes ||
            (run == "registration") != (outcome == "schedule_registration_failed")) return null
        return Last(run, outcome, at)
    }

    private object OtherValue

    private fun jsonFields(raw: String): Map<String, Any> {
        JsonReader(StringReader(raw)).use { reader ->
            val fields = linkedMapOf<String, Any>()
            reader.beginObject()
            while (reader.hasNext()) {
                val name = reader.nextName()
                require(name !in fields) { "duplicate_personal_work_field" }
                fields[name] = when (reader.peek()) {
                    JsonToken.STRING -> reader.nextString()
                    JsonToken.NUMBER -> reader.nextString().toLongOrNull() ?: OtherValue
                    else -> { reader.skipValue(); OtherValue }
                }
            }
            reader.endObject()
            require(reader.peek() == JsonToken.END_DOCUMENT)
            return fields
        }
    }

    private val legacyPaths = listOf(LEGACY_PATH, "$LEGACY_PATH.bak", "$LEGACY_PATH.tmp", "$LEGACY_PATH.new")

    internal data class LegacyFamily(
        val fingerprints: Map<String, Pair<Long, String>?>,
        val base: ByteArray?,
        val backupValues: Map<String, Any>?,
    )

    fun legacyPrefs(source: RecoveryReadStorage): Map<String, Any> =
        readLegacyFamily(source).let { it.backupValues ?: it.base?.let(::parsePrefs).orEmpty() }

    internal fun requireNoLegacyCompanions(source: RecoveryReadStorage) {
        if (legacyPaths.drop(1).any { source.fingerprint(RecoveryReadStorage.Root.DATA, it) != null }) {
            throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        }
    }

    internal fun readLegacyFamily(source: RecoveryReadStorage): LegacyFamily {
        val root = RecoveryReadStorage.Root.DATA
        fun fingerprints() = legacyPaths.associateWith { source.fingerprint(root, it) }
        val before = fingerprints()
        if (legacyPaths.drop(2).any { before[it] != null }) {
            throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        }
        val images = legacyPaths.take(2).associateWith { source.bytes(root, it, MAX_PREFS_BYTES) }
        if (fingerprints() != before ||
            images.any { (path, bytes) -> bytes?.let { it.size.toLong() to digest(it) } != before[path] }) {
            throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        }
        val base = images[LEGACY_PATH]
        val backup = images[legacyPaths[1]]
        val committed = backup?.let {
            // Android's rollback uses only the backup. Neither generation may
            // contain shared or unclassified bytes before we exclude the family.
            try {
                val backupValues = parsePrefs(it)
                require(onlyLegacyPersonal(backupValues))
                if (base != null) require(onlyLegacyPersonal(parsePrefs(base)))
                backupValues
            } catch (_: Exception) {
                throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            }
        }
        return LegacyFamily(before, base, committed)
    }

    private fun digest(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256")
        .digest(bytes).joinToString("") { "%02x".format(it) }

    internal fun parsePrefs(bytes: ByteArray): Map<String, Any> {
        val parser = Xml.newPullParser()
        parser.setInput(bytes.inputStream(), null)
        require(parser.nextTag() == XmlPullParser.START_TAG && parser.name == "map" && parser.attributeCount == 0)
        val fields = linkedMapOf<String, Any>()
        while (parser.nextTag() == XmlPullParser.START_TAG) {
            require(parser.depth == 2)
            val name = requireNotNull(parser.getAttributeValue(null, "name"))
            require(name !in fields) { "duplicate_work_pref" }
            val tag = parser.name
            val raw = parser.getAttributeValue(null, "value")
            fields[name] = when {
                tag == "string" && parser.attributeCount == 1 -> parser.nextText()
                tag in setOf("int", "long", "float", "boolean") && parser.attributeCount == 2 && raw != null -> {
                    require(parser.nextTag() == XmlPullParser.END_TAG && parser.depth == 2)
                    when (tag) {
                        "int" -> raw.toIntOrNull() ?: OtherValue
                        "long" -> raw.toLongOrNull() ?: OtherValue
                        "float" -> raw.toFloatOrNull() ?: OtherValue
                        else -> raw.toBooleanStrictOrNull() ?: OtherValue
                    }
                }
                else -> {
                    do {
                        require(parser.next() != XmlPullParser.END_DOCUMENT)
                    } while (parser.eventType != XmlPullParser.END_TAG || parser.depth != 2)
                    OtherValue
                }
            }
        }
        require(parser.eventType == XmlPullParser.END_TAG && parser.depth == 1 && parser.name == "map")
        require(parser.next() == XmlPullParser.END_DOCUMENT)
        return fields
    }

    private fun legacyRegistered(values: Map<String, Any>) =
        values[DEFINITION_KEY] == DEFINITION && values[SCHEMA_KEY] == 1

    internal fun onlyLegacyPersonal(values: Map<String, Any>): Boolean {
        // Parse a candidate last even in a mixed file so duplicate fields or a
        // structurally damaged document never enter an ordinary manifest.
        val last = values[LAST_KEY]
        val validLast = last == null || last is String && parseLast(last) != null
        return validLast && values.keys.all { it in keys } &&
            (!values.containsKey(DEFINITION_KEY) || values[DEFINITION_KEY] == DEFINITION) &&
            (!values.containsKey(SCHEMA_KEY) || legacyRegistered(values))
    }

    private fun base(context: Context) = File(context.applicationContext.noBackupFilesDir, FILE)

    @Synchronized
    fun read(context: Context): State = RecoveryReadStorage(context)
        .bytes(RecoveryReadStorage.Root.NO_BACKUP, FILE, 16_384)?.let(::decode) ?: State()

    private fun decode(bytes: ByteArray): State {
        require(bytes.size <= 16_384)
        val fields = jsonFields(bytes.toString(Charsets.UTF_8))
        require(fields.keys.all { it == "definition" || it == "schema" || it == "last" })
        val registered = fields.containsKey("definition") || fields.containsKey("schema")
        require(!registered || fields["definition"] == DEFINITION && fields["schema"] == 1L)
        val last = fields["last"]?.let { requireNotNull(parseLast(it as String)) }
        return State(registered, last)
    }

    @Synchronized
    fun confirmRegistration(context: Context) = update(context) { it.copy(registered = true) }

    @Synchronized
    fun record(context: Context, run: String, outcome: String) = update(context) {
        val last = Last(run, outcome, System.currentTimeMillis())
        require(parseLast(last.json().toString()) == last)
        it.copy(last = last)
    }

    private fun update(context: Context, change: (State) -> State) {
        val base = base(context)
        val old = read(context)
        val current = change(old)
        if (old == current) return
        val next = JSONObject().apply {
            if (current.registered) put("definition", DEFINITION).put("schema", 1)
            current.last?.let { put("last", it.json().toString()) }
        }.toString().toByteArray()
        val stage = File(base.parentFile, "$FILE.pending")
        StoragePaths.within(base.parentFile!!, stage)
        AndroidStateIo.write(stage, next)
        AndroidStateIo.rename(stage, base)
        AndroidStateIo.syncDirectory(base.parentFile!!)
        check(base.readBytes().contentEquals(next))
    }
}
