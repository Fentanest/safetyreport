package com.fentanest.community_attestation

import org.json.JSONObject

internal const val ORIGIN_PIN = "native_origin_audit_v1.json"

/** Immutable original-intake pin (K). The first opener (ordinary get or recovery
 * observe, whichever runs first in this installation) probes the pre-open
 * original and pins the resulting audit plus the D244 verdict here. Every later
 * observe — including after ordinary publication and in later OS processes —
 * reads this pin and never recomputes. Own later writes (upgrade, journal,
 * adoption, binds) never change it (CREATION-SCOPE Q3: the initial snapshot is
 * taken at the first selection, later own writes are not re-read as traces).
 *
 * The file deliberately does NOT start with "campaign_control": it is native
 * intake metadata, invisible to the control lineage, unclassified and transfer
 * readers (all filter on that prefix). Writes go through ControlRecoveryIo
 * (RecoveryFileIo boundary). First write wins; a corrupt pin is Fault,
 * never silently re-pinned. */
internal data class OriginAuditPin(
    val audit: NativeRecoveryAudit,
    val legacyRow: String?,
    val producerWorkLogs: NativeHistoryRead? = null,
) {
    val format get() = if (producerWorkLogs == null) 1L else 2L

    fun json(): JSONObject = obj("format" to format, "audit" to audit.json(), "legacyRow" to legacyRow).apply {
        producerWorkLogs?.let {
            put("readerRevision", READER_REVISION)
            put("producerEvidence", obj("native.shared_worklogs" to it.wire))
        }
    }

    /** A separately validated reader result captured when this installation first pinned its sources. */
    fun producerIntake(): JSONObject? = producerWorkLogs?.let {
        audit.withSourceRead("native.shared_worklogs", it).intake()
    }

    companion object {
        const val READER_REVISION = 1L
        private val v1Keys = setOf("format", "audit", "legacyRow")
        private val v2Keys = v1Keys + setOf("readerRevision", "producerEvidence")

        fun parse(value: JSONObject): OriginAuditPin {
            val producer = when (value.number("format")) {
                1L -> {
                    require(value.keys().asSequence().toSet() == v1Keys)
                    null
                }
                2L -> {
                    require(value.keys().asSequence().toSet() == v2Keys)
                    require(value.number("readerRevision") == READER_REVISION)
                    val fields = value.getJSONObject("producerEvidence")
                    require(fields.keys().asSequence().toSet() == setOf("native.shared_worklogs"))
                    NativeHistoryRead.entries.single { it.wire == fields.text("native.shared_worklogs") }
                }
                else -> throw IllegalArgumentException("unknown origin audit format")
            }
            val audit = NativeRecoveryAudit(canonical(value.getJSONObject("audit"))).also { it.intake() }
            val row = if (value.isNull("legacyRow")) null else value.text("legacyRow")
            require(row == null || row == "v275_never_bound")
            if (producer != null) {
                val ordinary = audit.json().getJSONObject("sources").text("native.shared_worklogs")
                require(ordinary != "unreadable" || producer == NativeHistoryRead.UNREADABLE)
            }
            return OriginAuditPin(audit, row, producer)
        }
    }
}
/** The pin's atomic move failed: nothing reached the final name, and the next call writes it again (not sticky). */
internal class PinWriteFailed(cause:Exception):java.io.IOException(cause)
internal class ControlRecoveryOriginAudit(private val io:ControlRecoveryIo) {
    private val file get()=io.file(ORIGIN_PIN)
    fun load():OriginAuditPin? {
        io.check()
        try {
            val bytes = io.readNativeRecoveryMetadata(ORIGIN_PIN) ?: return null
            return OriginAuditPin.parse(ControlRecoveryJson.objectFrom(bytes))
        }catch(e:ControlError){throw e}
        catch(_:Exception){throw ControlError("Fault")}
    }
    /** First write wins. Returns the stored pin (possibly written by this call). */
    /** First write wins (never overwritten). Returns the stored pin (possibly written by this call).
     *
     * TORN-WRITES: the complete bytes are staged in the native root's staging folder and appear at the final name in
     * one rename, so a kill at any point leaves no pin or the complete pin — never a torn one (a torn in-place pin was
     * a permanent Fault for get() and observe). A device refuses hard links (DEVICE-LINK-PROBE), so "never
     * overwritten" is the absence check, and get() (CampaignControl monitor) and observe (coordinator monitor) take
     * different locks: the whole check → sweep → write → rename runs under ONE process-wide [ControlRecoveryIo.originMetadataLock]. A failed move
     * is [PinWriteFailed] (nothing at the final name; a later call writes again), never an in-place write. */
    fun store(pin:OriginAuditPin):OriginAuditPin = synchronized(ControlRecoveryIo.originMetadataLock) {
        load()?.let {return@synchronized it}
        io.check()
        try {
            val staging=io.atomicStaging();staging.sweepAtomicStaging()
            io.recovery.writeAtomicFrom(staging,file,canonical(pin.json()).toByteArray(Charsets.UTF_8),com.fentanest.app_file_storage.AtomicPlace.REPLACE,
                {io.step(it)},com.fentanest.app_file_storage.AtomicMovePoints("pin_written","pin_file_synced","pin_moved","pin_directory_synced"))
        }catch(e:ControlError){throw e}catch(e:Exception){throw PinWriteFailed(e)}
        load() ?: throw ControlError("Fault")
    }
}
