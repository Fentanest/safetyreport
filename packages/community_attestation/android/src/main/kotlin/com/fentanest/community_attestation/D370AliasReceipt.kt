package com.fentanest.community_attestation

import com.fentanest.app_file_storage.AtomicMovePoints
import com.fentanest.app_file_storage.AtomicPlace
import org.json.JSONObject

internal const val D370_ALIAS_KIND = "android_d370_alias_recheck_v1"

internal fun digestBytes(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256")
    .digest(bytes).joinToString("") { "%02x".format(it) }

private val hashPattern = Regex("[0-9a-f]{64}")
private fun JSONObject.sha(key: String): String = text(key).also { require(hashPattern.matches(it)) }

internal sealed interface D370LedgerAnchor {
    fun json(): JSONObject

    data class Live(val ledgerEpoch: String, val controlIdentity: String) : D370LedgerAnchor {
        override fun json() = obj(
            "kind" to "live", "ledgerEpoch" to ledgerEpoch, "controlIdentity" to controlIdentity,
        )
    }

    data class Held(
        val recoveryId: String,
        val candidateEpoch: String,
        val originalInventory: String,
    ) : D370LedgerAnchor {
        override fun json() = obj(
            "kind" to "held", "recoveryId" to recoveryId, "candidateEpoch" to candidateEpoch,
            "originalInventory" to originalInventory,
        )
    }

    companion object {
        fun parse(value: JSONObject): D370LedgerAnchor = when (value.text("kind")) {
            "live" -> {
                require(value.keys().asSequence().toSet() == setOf("kind", "ledgerEpoch", "controlIdentity"))
                Live(value.text("ledgerEpoch").also(::requireRecoveryUuid), value.sha("controlIdentity"))
            }
            "held" -> {
                require(value.keys().asSequence().toSet() == setOf("kind", "recoveryId", "candidateEpoch", "originalInventory"))
                Held(value.text("recoveryId").also(::requireRecoveryUuid),
                    value.text("candidateEpoch").also(::requireRecoveryUuid), value.sha("originalInventory"))
            }
            else -> invalid()
        }
    }
}

/** Durable identity of a single authorized alias adoption. The canonical
 * intake input has no receipt hash; the OWNER envelope adds that hash only
 * after this record is durably sealed. */
internal class D370AliasReceipt private constructor(val encoded: String) {
    fun json() = JSONObject(encoded)
    val digest get() = digest(encoded)
    val operationId get() = json().text("operationId")
    val dbUuid get() = json().text("dbUuid")
    val installationId get() = json().text("installationId")
    val anchor get() = D370LedgerAnchor.parse(json().getJSONObject("anchor"))

    fun assertOriginal(pinBytes: ByteArray, pin: OriginAuditPin) {
        val value = json()
        if (pin.format != 1L ||
            digestBytes(pinBytes) != value.text("pinSha256") ||
            pin.audit.json().text("catalogSha256") != value.text("catalogSha256") ||
            canonical(pin.audit.intake()) != canonical(value.getJSONObject("originalNativeRead"))) {
            throw ControlError("CompletionMismatch")
        }
    }

    fun ownerEnvelope(): String {
        val sealed = json()
        return canonical(sealed.getJSONObject("intake").apply {
            put("receiptDigest", digest)
            put("pinSha256", sealed.text("pinSha256"))
            put("originalNativeRead", sealed.getJSONObject("originalNativeRead"))
            put("evaluationNativeRead", sealed.getJSONObject("evaluationNativeRead"))
            put("androidOwnerEvidence", obj("version" to 2, "digest" to sealed.text("ownerDigest")))
        })
    }

    fun requireOwnerSlot(app: android.content.Context, phase: String, pin: OriginAuditPin): JSONObject {
        val source = com.fentanest.app_file_storage.RecoveryReadStorage(app)
        val (path, bytes) = source.sharedOwnerSlot()
        val slot = bytes?.let { ControlRecoveryJson.objectFrom(it) } ?: throw ControlError("CompletionMismatch")
        val value = json()
        val input = value.getJSONObject("intake")
        val expectedOrigin = when {
            !input.getJSONObject("owner").isNull("incarnation") -> "legacy_never_bound_incarnation_D246"
            pin.legacyRow == "v275_never_bound" -> "legacy_never_bound_row_D244"
            else -> "legacy_empty_exception"
        }
        val (shared, personal) = source.sameOwnerDbIdentities(value.text("personalRole"))
        val currentInstall = (NativeInstallation.inspectExisting(app) as? NativeInstallation.InstallationRead.Present)?.id
        if (slot.keys().asSequence().toSet() != setOf("format", "creationOperationId", "logicalStore", "stage",
                "dbUuid", "creator", "operation", "installationId", "origin", "revision", "phase", "activation",
                "intakeDigest", "intakeEvidence") ||
            slot.number("format") != 2L || slot.text("phase") != phase ||
            slot.text("creationOperationId") != operationId || slot.text("dbUuid") != dbUuid ||
            slot.text("installationId") != installationId || currentInstall != installationId ||
            slot.text("logicalStore") != path || path != value.text("logicalStore") ||
            slot.text("stage") != "$path.publish-stage" ||
            slot.text("creator") != "legacy-adoption" || slot.text("origin") != expectedOrigin ||
            slot.text("operation") != expectedOrigin ||
            digest("d370-shared:$shared") != value.text("sharedIdentity") ||
            digest("d370-personal:$personal") != value.text("personalIdentity") ||
            slot.opt("intakeEvidence") != ownerEnvelope() ||
            slot.text("intakeDigest") != digest(ownerEnvelope())) throw ControlError("CompletionMismatch")
        require(if (phase == "ACTIVATED") slot.number("revision") == 5L && !slot.isNull("activation")
            else slot.number("revision") == 3L && slot.isNull("activation"))
        return slot
    }

    fun requirePreparedSql(app: android.content.Context, slot: JSONObject) {
        val storage = com.fentanest.app_file_storage.RecoveryReadStorage(app)
        storage.sqlite(com.fentanest.app_file_storage.RecoveryReadStorage.Root.DATABASES, "community.db") { copy ->
            if (copy == null || digest("d370-shared:${copy.baseIdentity}") != json().text("sharedIdentity")) {
                throw ControlError("CompletionMismatch")
            }
            android.database.sqlite.SQLiteDatabase.openDatabase(copy.file.path, null,
                android.database.sqlite.SQLiteDatabase.OPEN_READWRITE,
                android.database.DatabaseErrorHandler {}).use { db ->
                db.rawQuery("PRAGMA quick_check", null).use {
                    if (!it.moveToFirst() || it.getString(0) != "ok" || it.moveToNext()) throw ControlError("Fault")
                }
                fun meta(key: String): String = db.rawQuery("SELECT value FROM meta WHERE key=?", arrayOf(key)).use {
                    if (!it.moveToFirst() || it.getType(0) != android.database.Cursor.FIELD_TYPE_STRING) {
                        throw ControlError("CompletionMismatch")
                    }
                    val result = it.getString(0)
                    if (it.moveToNext()) throw ControlError("CompletionMismatch")
                    result
                }
                if (meta("db_incarnation") != dbUuid) throw ControlError("CompletionMismatch")
                val sql = ControlRecoveryJson.objectFrom(meta("creation_receipt").toByteArray())
                if (sql.number("v") != 2L || sql.number("revision") != 1L || sql.text("phase") != "PREPARED" ||
                    !sql.isNull("activation") || sql.text("dbUuid") != dbUuid ||
                    sql.text("creationOperationId") != operationId ||
                    sql.text("installationId") != installationId || sql.text("creator") != "legacy-adoption" ||
                    sql.text("logicalStore") != slot.text("logicalStore") || sql.text("operation") != slot.text("origin")) {
                    throw ControlError("CompletionMismatch")
                }
            }
        }
    }

    companion object {
        const val FILE_NAME = com.fentanest.app_file_storage.TransferQuarantine.ALIAS_RECEIPT

        fun parse(value: JSONObject): D370AliasReceipt {
            require(value.keys().asSequence().toSet() == setOf(
                "kind", "format", "readerRevision", "pinSha256", "catalogSha256", "sources",
                "snapshotSha256", "originalNativeRead", "evaluationNativeRead", "anchor",
                "installationId", "logicalStore", "sharedIdentity", "personalIdentity",
                "ownerDigest", "f6Digest", "operationId", "dbUuid", "inputDigest", "intake", "personalRole",
            ))
            require(value.text("kind") == D370_ALIAS_KIND && value.number("format") == 1L)
            require(value.number("readerRevision") == OriginAuditPin.READER_REVISION)
            for (key in listOf("pinSha256", "catalogSha256", "snapshotSha256", "sharedIdentity",
                "personalIdentity", "ownerDigest", "f6Digest", "inputDigest")) value.sha(key)
            for (key in listOf("installationId", "operationId", "dbUuid")) requireRecoveryUuid(value.text(key))
            require(value.text("personalRole") in setOf("standalone_reports.db", "standalone_reports_demo.db"))
            val logicalStore = value.text("logicalStore")
            require(logicalStore.startsWith('/') && logicalStore.endsWith("/databases/community.db") &&
                java.io.File(logicalStore).normalize().path == logicalStore)
            D370LedgerAnchor.parse(value.getJSONObject("anchor"))

            val sources = value.getJSONObject("sources")
            require(sources.length() in 1..4 && d370AliasRoles.keys.containsAll(sources.keys().asSequence().toSet()))
            for (id in sources.keys()) {
                val read = sources.getJSONObject(id)
                require(read.keys().asSequence().toSet() == setOf("currentRead", "roles"))
                require(read.text("currentRead") in setOf("present", "absent"))
                val roles = read.getJSONArray("roles")
                val list = (0 until roles.length()).map { D370AliasRole.valueOf(roles.getString(it)) }
                require(list.isNotEmpty() && list.sortedBy { it.name }.distinct() == list &&
                    d370AliasRoles.getValue(id).containsAll(list))
            }
            val original = value.getJSONObject("originalNativeRead")
            val evaluation = value.getJSONObject("evaluationNativeRead")
            val schema = controlV2Schemas.getJSONObject("nativeIntakeReadSet")
            require(controlV2Matches(schema, original) && controlV2Matches(schema, evaluation))
            val raw = original.getJSONObject("reads")
            val checked = evaluation.getJSONObject("reads")
            for (key in raw.keys()) {
                val status = raw.text(key)
                require(if (key == "activationTrace") status == "malformed" && checked.text(key) == "present"
                    else status in setOf("present", "absent") && checked.text(key) == status)
            }

            val intake = value.getJSONObject("intake")
            require(value.text("inputDigest") == digest(canonical(intake)))
            require(intake.keys().asSequence().toSet() == setOf(
                "format", "operationId", "dbUuid", "owner", "transfer", "readSet",
            ))
            require(intake.text("format") == "legacy-adoption-intake-v3")
            require(intake.text("operationId") == value.text("operationId") && intake.text("dbUuid") == value.text("dbUuid"))
            val readSet = intake.getJSONObject("readSet")
            require(controlV2Matches(controlV2Schemas.getJSONObject("intakeReadSet"), readSet) && readSet.number("version") == 2L)
            val reads = readSet.getJSONObject("reads")
            for (key in checked.keys()) require(reads.text(key) == checked.text(key))
            require(reads.keys().asSequence().all { reads.text(it) in setOf("present", "absent") })
            for (key in listOf("personalAccountChangePhase", "personalAccountChangePending")) require(reads.text(key) == "absent")
            val owner = intake.getJSONObject("owner")
            require(owner.keys().asSequence().toSet() == setOf("incarnation", "digest"))
            require(owner.sha("digest") == value.text("ownerDigest"))
            if (!owner.isNull("incarnation")) require(owner.text("incarnation") == value.text("dbUuid"))
            require((reads.text("canonicalUuid") == "present") == !owner.isNull("incarnation"))
            val transfer = intake.getJSONObject("transfer")
            require(transfer.keys().asSequence().toSet() == setOf("judgment", "quarantine"))
            require(transfer.text("judgment") == "notTransferred")
            validateQuarantine(transfer.getJSONObject("quarantine"), owner.optString("incarnation").takeUnless { owner.isNull("incarnation") })
            val encoded = canonical(value)
            require(encoded.toByteArray(Charsets.UTF_8).size <= 16384)
            return D370AliasReceipt(encoded)
        }

        private fun validateQuarantine(value: JSONObject, incarnation: String?) {
            when (value.text("kind")) {
                "none" -> require(value.length() == 1)
                "complete" -> {
                    require(value.keys().asSequence().toSet() == setOf("kind", "incarnationsRead", "incarnations"))
                    val status = value.text("incarnationsRead")
                    require(status in setOf("present", "absent"))
                    val ids = value.getJSONArray("incarnations")
                    require((status == "present") == (ids.length() != 0))
                    val list = (0 until ids.length()).map { ids.getString(it).also(::requireRecoveryUuid) }
                    require(list.sorted().distinct() == list && incarnation !in list)
                }
                else -> invalid()
            }
        }
    }
}

internal class D370AliasReceiptStore(private val io: ControlRecoveryIo) {
    fun load(): D370AliasReceipt? = try {
        io.readNativeRecoveryMetadata(D370AliasReceipt.FILE_NAME)?.let {
            D370AliasReceipt.parse(ControlRecoveryJson.objectFrom(it))
        }
    } catch (error: ControlError) {
        throw error
    } catch (_: Exception) {
        throw ControlError("Fault")
    }

    fun seal(expected: D370AliasReceipt): D370AliasReceipt = synchronized(ControlRecoveryIo.originMetadataLock) {
        load()?.let {
            if (it.encoded != expected.encoded) throw ControlError("CompletionMismatch")
            return@synchronized it
        }
        val staging = io.atomicStaging()
        staging.sweepAtomicStaging()
        io.recovery.writeAtomicFrom(
            staging, io.file(D370AliasReceipt.FILE_NAME), expected.encoded.toByteArray(Charsets.UTF_8),
            AtomicPlace.REPLACE, io::step,
            AtomicMovePoints("alias_written", "alias_file_synced", "alias_moved", "alias_directory_synced"),
        )
        load()?.takeIf { it.encoded == expected.encoded } ?: throw ControlError("Fault")
    }
}
