package com.fentanest.community_attestation

import org.json.JSONObject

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
internal data class OriginAuditPin(val audit:NativeRecoveryAudit,val legacyRow:String?) {
    fun json():JSONObject=obj("format" to 1,"audit" to audit.json(),"legacyRow" to legacyRow)
    companion object {
        fun parse(value:JSONObject):OriginAuditPin {
            require(value.number("format")==1L)
            require(value.keys().asSequence().toSet()==setOf("format","audit","legacyRow"))
            val audit=NativeRecoveryAudit(canonical(value.getJSONObject("audit"))).also {it.intake()}
            val row=if(value.isNull("legacyRow"))null else value.text("legacyRow")
            require(row==null || row=="v275_never_bound")
            return OriginAuditPin(audit,row)
        }
    }
}
internal class ControlRecoveryOriginAudit(private val io:ControlRecoveryIo) {
    private val file get()=io.file("native_origin_audit_v1.json")
    fun load():OriginAuditPin? {
        io.check()
        val target=file
        if(!target.exists())return null
        try {
            return OriginAuditPin.parse(ControlRecoveryJson.objectFrom(io.read(target)))
        }catch(e:ControlError){throw e}
        catch(_:Exception){throw ControlError("Fault")}
    }
    /** First write wins. Returns the stored pin (possibly written by this call). */
    fun store(pin:OriginAuditPin):OriginAuditPin {
        load()?.let {return it}
        io.check()
        io.writeSynced(file,canonical(pin.json()).toByteArray(Charsets.UTF_8))
        return load() ?: throw ControlError("Fault")
    }
}
