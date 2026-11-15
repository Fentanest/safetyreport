package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.RecoveryFileIo
import org.json.JSONObject
import java.io.File

internal enum class RecoveryProbeKind{HEALTHY,CONTROL_ONLY,NEEDS_SOURCE,FAULT}
internal data class RecoveryProbeResult(val kind:RecoveryProbeKind,val inventory:List<RecoveryFamilyPart>,val continuity:RecoveryContinuity?,val reason:RecoveryReason,val emptyShape:String?=null,val controlMetadata:String?=null,val priorRowsStatus:String="unreadable",val legacyRow:String?=null)
/** Read a coherent work copy, never checkpoint/migrate/open the original family. No source approval. */
internal class ControlRecoveryProbe(private val io:ControlRecoveryIo) {
    internal var closeForTest:((SQLiteDatabase)->Unit)?=null
    fun inspect():RecoveryProbeResult {
        val before=io.inventory();val main=before.first();var db:SQLiteDatabase?=null;var closeUnknown=false
        if(!main.present)return RecoveryProbeResult(if(before.drop(1).any {it.present})RecoveryProbeKind.FAULT else RecoveryProbeKind.NEEDS_SOURCE,before,null,RecoveryReason.UNKNOWN_METADATA,"absent",null,if(before.drop(1).any {it.present})"unreadable" else "absent")
        val basename="campaign_control_probe-${uuid()}.db"
        try {
            io.step("probe_before_read")
            for(part in before.filter {it.present}) {
                val original=io.file("campaign_control_v1.db${part.suffix}");val copy=io.file(basename+part.suffix)
                require(!copy.exists())
                val sha256=io.recovery.copyStreamedSha256(original,copy)
                require(copy.length()==part.size && sha256==part.sha256)
                io.step("probe_after_copy")
            }
            require(io.inventory()==before)
            if(main.size==0L && before.filter {it.suffix in setOf("-wal","-journal")}.none {it.present && it.size!!>0L})return RecoveryProbeResult(RecoveryProbeKind.NEEDS_SOURCE,before,null,RecoveryReason.UNKNOWN_METADATA,"zero_bytes",null,"absent")
            db=SQLiteDatabase.openDatabase(io.file(basename).path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'",null).use {c ->buildSet {while(c.moveToNext())add(c.getString(0))}}
            if("control" !in tables)return emptyOrFault(db,tables,before,if(tables.isEmpty())"literal_catalog_tables_zero" else if(tables==setOf("android_metadata"))"android_metadata_only_business_tables_zero" else "supported_partial_schema_no_valid_control_row")
            val rows=db.rawQuery("SELECT id,body FROM control",null).use {c ->buildList {while(c.moveToNext()){require(count()<2);add(c.getString(0) to c.getString(1))}}}
            if(rows.isEmpty())return emptyOrFault(db,tables,before,"control_no_row")
            if(rows.size!=1 || rows.single().first!="1")return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNKNOWN_METADATA)
            val control=ControlRecoveryJson.objectFrom(rows.single().second.toByteArray(Charsets.UTF_8))
            if(control.number("schemaVersion") !in 1L..2L)return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNSUPPORTED_SCHEMA)
            require(control.number("nextSeq")>=1 && control.number("barrierGeneration")>=0)
            fun optionalUuid(key:String):String? {
                if(!control.has(key))return null
                require(!control.isNull(key));return control.text(key).also(::requireRecoveryUuid)
            }
            val facts=RecoveryContinuity(control.number("schemaVersion"),control.text("ledgerEpoch"),optionalUuid("boundDbUuid"),control.text("resetState"),optionalUuid("resetTargetUuid"))
            var auxiliaryInvalid=false
            var priorRows="absent"
            db.rawQuery("PRAGMA quick_check",null).use {c ->if(!c.moveToFirst())auxiliaryInvalid=true else do {if(c.getString(0)!="ok")auxiliaryInvalid=true}while(c.moveToNext())}
            for(table in CampaignLedger.tables.filter {it!="control" && it in tables}) {
                try {
                    db.rawQuery("SELECT body FROM $table",null).use {c ->while(c.moveToNext()){if(priorRows=="absent")priorRows="present";CampaignLedger.validateStoredRecord(table,ControlRecoveryJson.objectFrom(c.getString(0).toByteArray(Charsets.UTF_8)))}}
                }catch(_:Exception){auxiliaryInvalid=true;priorRows="malformed"}
            }
            io.step("probe_after_read")
            // D244 verdict on the same origin the upgrade/status judgment reads: the
            // measured fingerprint first, otherwise the actual upgrade function
            // predicted from this same pre-open row and its business counts.
            // Unknown/unreadable never becomes absent (fail-closed null).
            val verdict=try {
                control.optJSONObject("legacyRowFingerprint")?.let {legacyRowStatus(control)} ?: run {
                    val counts=mapOf("intent" to countOrZero(db,tables,"intent"),"delivery" to countOrZero(db,tables,"delivery"),"unit_retry" to countOrZero(db,tables,"unit_retry"))
                    legacyRowStatus(JSONObject(control.toString()).put("legacyRowFingerprint",legacyRowFingerprintFor(control,counts)))
                }
            }catch(_:Exception){null}
            return RecoveryProbeResult(if(auxiliaryInvalid)RecoveryProbeKind.CONTROL_ONLY else RecoveryProbeKind.HEALTHY,before,facts,RecoveryReason.NONE,null,canonical(control),priorRows,verdict)
        }catch(_:Exception) {
            return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNKNOWN_METADATA)
        }finally {
            try {
                db?.let {try {closeForTest?.invoke(it) ?: it.close()}catch(e:Exception){closeUnknown=true;throw ProbeCloseFailure(e)}}
                io.step("probe_after_close")
                require(io.inventory()==before){"original control family changed while probing"}
            }finally {
                if(!closeUnknown)for(suffix in RecoveryFamilyPart.SUFFIXES){val copy=io.file(basename+suffix);if(copy.exists())io.recovery.removeOwned(copy)}
            }
        }
    }
    private fun emptyOrFault(db:SQLiteDatabase,tables:Set<String>,before:List<RecoveryFamilyPart>,shape:String):RecoveryProbeResult {
        if(tables.any {it!="android_metadata" && it !in CampaignLedger.tables})return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNSUPPORTED_SCHEMA)
        for(table in tables) {
            val fields=db.rawQuery("PRAGMA table_info($table)",null).use {c ->buildList {while(c.moveToNext())add(listOf(c.getString(1),c.getString(2).uppercase(),c.getInt(3).toString(),c.getInt(5).toString()))}}
            val supported=if(table=="android_metadata")fields.size==1 && fields.single().take(2)==listOf("locale","TEXT") else fields==listOf(listOf("id","TEXT","1","1"),listOf("body","TEXT","1","0"))
            if(!supported)return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNSUPPORTED_SCHEMA)
        }
        var priorRows="absent"
        for(table in tables.filter {it!="control" && it!="android_metadata"}) {
            try {db.rawQuery("SELECT body FROM $table",null).use {c ->while(c.moveToNext()){if(priorRows=="absent")priorRows="present";CampaignLedger.validateStoredRecord(table,ControlRecoveryJson.objectFrom(c.getString(0).toByteArray()))}}}catch(_:Exception){priorRows="malformed"}
        }
        return RecoveryProbeResult(RecoveryProbeKind.NEEDS_SOURCE,before,null,RecoveryReason.UNKNOWN_METADATA,shape,null,priorRows)
    }
    private fun countOrZero(db:SQLiteDatabase,tables:Set<String>,table:String):Long {
        if(table !in tables)return 0L
        var count=-1L
        db.rawQuery("SELECT count(*) FROM $table",null).use {c ->require(c.moveToFirst());count=c.getLong(0)}
        require(count>=0)
        return count
    }
    private class ProbeCloseFailure(cause:Exception):RuntimeException(cause)
}
