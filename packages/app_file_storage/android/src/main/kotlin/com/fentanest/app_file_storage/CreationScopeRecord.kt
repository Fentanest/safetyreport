package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.security.MessageDigest

/**
 * Fixed original-creation write-ahead record namespace + format1 codec
 * (optlink-4.9 gate 1, OWNER exclusive). Mirrors the Dart
 * `CreationScopeRecord` decision 1:1: same root layout, same key, same
 * family names, same strict format1 shape. Cross-language parity is pinned
 * by shared hardcoded vectors in both test suites.
 *
 * - Root: `<noBackupFilesDir>/creation-scope` (exact, never caller-chosen).
 * - Key: SHA-256 hex of the canonical target path UTF-8 bytes.
 * - Family: `<key>.creation-record.json` + `.tmp` + `.bak`.
 * - Unknown/extra/unsupported/partial forms reject (decode returns null).
 */
internal object CreationScopeRecord {
    const val RECORD_SUFFIX = ".creation-record.json"
    const val TMP_SUFFIX = ".creation-record.json.tmp"
    const val BAK_SUFFIX = ".creation-record.json.bak"

    fun root(context: Context): File =
        File(context.applicationContext.noBackupFilesDir, "creation-scope")

    /**
     * Canonical identity independent of file existence (optlink-4.9 P1-2/P2-1):
     * resolve the EXISTING parent directory and append the basename. Never
     * fall back to an unresolved absolute path (that splits the key into
     * pre/post-creation variants). Dart uses the same rule. A missing parent
     * is an explicit refusal, never an inferred key.
     */
    fun canonicalize(target: String): String {
        val abs = File(target).absoluteFile.normalize()
        val parent = abs.parentFile
            ?: throw IllegalArgumentException("creation_scope_no_parent")
        if (!parent.exists()) throw IllegalArgumentException("creation_scope_no_parent")
        return File(parent.canonicalPath, abs.name).path
    }

    fun keyFor(canonicalTarget: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val bytes = digest.digest(canonicalTarget.toByteArray(Charsets.UTF_8))
        return bytes.joinToString("") { "%02x".format(it) }
    }

    fun fileName(key: String) = "$key$RECORD_SUFFIX"
    fun tmpName(key: String) = "$key$TMP_SUFFIX"
    fun bakName(key: String) = "$key$BAK_SUFFIX"

    fun fileFor(root: File, canonicalTarget: String): File =
        File(root, fileName(keyFor(canonicalTarget)))

    data class Record(
        val creationOperationId: String,
        val logicalStore: String,
        val stage: String,
        val dbUuid: String,
        val creator: String,
        val operation: String,
        val installationId: String?,
        val origin: String,
        val revision: Int,
        val phase: String,
        val activation: String?,
        val intakeDigest: String?,
    )

    fun encode(
        creationOperationId: String,
        logicalStore: String,
        stage: String,
        dbUuid: String,
        creator: String,
        operation: String,
        installationId: String? = null,
        origin: String = "original_creation",
        revision: Int = 1,
        phase: String = "PREPARED",
        activation: String? = null,
        intakeDigest: String? = null,
    ): String = buildString {
        append("{\"format\":1,")
        append("\"creationOperationId\":${json(creationOperationId)},")
        append("\"logicalStore\":${json(logicalStore)},")
        append("\"stage\":${json(stage)},")
        append("\"dbUuid\":${json(dbUuid)},")
        append("\"creator\":${json(creator)},")
        append("\"operation\":${json(operation)},")
        append("\"installationId\":")
        if (installationId == null) append("null") else append(json(installationId))
        append(",\"origin\":${json(origin)},")
        append("\"revision\":$revision,")
        append("\"phase\":${json(phase)},")
        append("\"activation\":")
        if (activation == null) append("null") else append(json(activation))
        append(",\"intakeDigest\":")
        if (intakeDigest == null) append("null") else append(json(intakeDigest))
        append("}")
    }

    private fun json(s: String): String {
        val out = StringBuilder("\"")
        for (c in s) {
            when (c) {
                '"' -> out.append("\\\"")
                '\\' -> out.append("\\\\")
                '\n' -> out.append("\\n")
                '\r' -> out.append("\\r")
                '\t' -> out.append("\\t")
                else -> if (c < ' ') out.append("\\u%04x".format(c.code)) else out.append(c)
            }
        }
        return out.append("\"").toString()
    }

    /** Strict read: exact fixed key set or null. Never infers, never defaults.
     * intakeDigest is the adoption binding (null for genesis); an empty
     * digest is malformed, a missing key is a partial (pre-13-key) form. */
    private val FIXED_KEYS = setOf(
        "format", "creationOperationId", "logicalStore", "stage", "dbUuid",
        "creator", "operation", "installationId", "origin", "revision",
        "phase", "activation", "intakeDigest",
    )

    fun decode(raw: String?): Record? {
        if (raw.isNullOrEmpty()) return null
        return try {
            val map = parseObject(raw) ?: return null
            if (map["format"] != 1L) return null
            if (map.keys != FIXED_KEYS) return null
            val op = map["creationOperationId"] as? String ?: return null
            val store = map["logicalStore"] as? String ?: return null
            val stage = map["stage"] as? String ?: return null
            val db = map["dbUuid"] as? String ?: return null
            val creator = map["creator"] as? String ?: return null
            val operation = map["operation"] as? String ?: return null
            val origin = map["origin"] as? String ?: return null
            val revision = map["revision"] as? Long ?: return null
            val phase = map["phase"] as? String ?: return null
            if (op.isEmpty() || store.isEmpty() || stage.isEmpty() || db.isEmpty() ||
                creator.isEmpty() || operation.isEmpty() || origin.isEmpty() || phase.isEmpty()
            ) return null
            val installId = map["installationId"]
            if (installId != null && (installId !is String || installId.isEmpty())) return null
            val activation = map["activation"]
            if (activation != null && (activation !is String || activation.isEmpty())) return null
            val digest = map["intakeDigest"]
            if (digest != null && (digest !is String || digest.isEmpty())) return null
            Record(op, store, stage, db, creator, operation, installId as? String, origin, revision.toInt(), phase, activation as? String, digest as? String)
        } catch (_: Exception) {
            null
        }
    }

    /** Minimal strict JSON object parser for the exact fixed shape. */
    private fun parseObject(raw: String): Map<String, Any?>? {
        val s = raw.trim()
        if (!s.startsWith("{") || !s.endsWith("}")) return null
        val body = s.substring(1, s.length - 1)
        val map = mutableMapOf<String, Any?>()
        var i = 0
        fun skipWs() { while (i < body.length && body[i].isWhitespace()) i++ }
        fun parseString(): String? {
            if (i >= body.length || body[i] != '"') return null
            i++
            val out = StringBuilder()
            while (i < body.length) {
                val c = body[i++]
                if (c == '"') return out.toString()
                if (c == '\\') {
                    if (i >= body.length) return null
                    when (val e = body[i++]) {
                        '"', '\\', '/' -> out.append(e)
                        'n' -> out.append('\n')
                        'r' -> out.append('\r')
                        't' -> out.append('\t')
                        'u' -> {
                            if (i + 4 > body.length) return null
                            out.append(body.substring(i, i + 4).toInt(16).toChar())
                            i += 4
                        }
                        else -> return null
                    }
                } else out.append(c)
            }
            return null
        }
        fun parseValue(): Any?? {
            skipWs()
            if (i >= body.length) throw BadJson()
            return when (body[i]) {
                '"' -> parseString() ?: throw BadJson()
                'n' -> if (body.startsWith("null", i)) { i += 4; NULL } else throw BadJson()
                '-', in '0'..'9' -> {
                    val start = i
                    while (i < body.length && (body[i].isDigit() || body[i] == '-' || body[i] == '+' || body[i] == '.' || body[i] == 'e' || body[i] == 'E')) i++
                    body.substring(start, i).toLongOrNull() ?: throw BadJson()
                }
                else -> throw BadJson()
            }
        }
        try {
            while (true) {
                skipWs()
                if (i >= body.length) break
                val key = parseString() ?: throw BadJson()
                skipWs()
                if (i >= body.length || body[i] != ':') throw BadJson()
                i++
                val value = parseValue()
                map[key] = if (value === NULL) null else value
                skipWs()
                if (i >= body.length) break
                if (body[i] != ',') throw BadJson()
                i++
            }
        } catch (_: BadJson) {
            return null
        }
        return map
    }

    private object NULL
    private class BadJson : Exception()
}
