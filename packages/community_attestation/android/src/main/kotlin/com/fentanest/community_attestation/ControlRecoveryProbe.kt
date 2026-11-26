package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.RecoveryFileIo
import java.io.File

internal enum class RecoveryProbeKind{HEALTHY,CONTROL_ONLY,NEEDS_SOURCE,FAULT}
internal data class RecoveryProbeResult(val kind:RecoveryProbeKind,val inventory:List<RecoveryFamilyPart>,val continuity:RecoveryContinuity?,val reason:RecoveryReason,val emptyShape:String?=null,val controlMetadata:String?=null,val priorRowsStatus:String="unreadable",val legacyRow:String?=null,val d370IdleHistory:Boolean=false)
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
            var retiredHistory = true
            db.rawQuery("PRAGMA quick_check",null).use {c ->if(!c.moveToFirst())auxiliaryInvalid=true else do {if(c.getString(0)!="ok")auxiliaryInvalid=true}while(c.moveToNext())}
            for(table in CampaignLedger.tables.filter {it!="control" && it in tables}) {
                try {
                    db.rawQuery("SELECT body FROM $table",null).use { c ->
                        while (c.moveToNext()) {
                            if (priorRows == "absent") priorRows = "present"
                            val row = CampaignLedger.validateStoredRecord(table, ControlRecoveryJson.objectFrom(c.getString(0).toByteArray(Charsets.UTF_8)))
                            if (!isRetiredD370History(table, row)) retiredHistory = false
                        }
                    }
                }catch(_:Exception){auxiliaryInvalid=true;priorRows="malformed"}
            }
            io.step("probe_after_read")
            // D244 verdict on the measured fingerprint only (CREATION-SCOPE §5.1:
            // the immutable fingerprint the first current-native open wrote in the
            // same transaction as its schema upgrade). No fingerprint means no
            // proof: the shared judgment rejects (present), never infers
            // never-bound. Business counts are NOT read here; the fingerprint
            // recorded them immutably at first open.
            val verdict=try {legacyRowStatus(control)}catch(_:Exception){null}
            return RecoveryProbeResult(if(auxiliaryInvalid)RecoveryProbeKind.CONTROL_ONLY else RecoveryProbeKind.HEALTHY,before,facts,RecoveryReason.NONE,null,canonical(control),priorRows,verdict,retiredHistory && !auxiliaryInvalid)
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
    private fun isRetiredD370History(table: String, row: org.json.JSONObject): Boolean = when (table) {
        "request_stream" -> row.opt("nonBootstrapUse") != true && row.opt("retiredUnknownLatch") != true
        "request_producer" -> listOf("work", "settle").all { lane ->
            val state = row.optJSONObject(lane) ?: return@all false
            !state.has("current") && !state.has("assignedSeq") && !state.has("pendingCancel") &&
                (state.opt("issued") as? Number)?.toLong() == (state.opt("retired") as? Number)?.toLong() &&
                state.opt("issued") is Number
        }
        else -> false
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
    private class ProbeCloseFailure(cause:Exception):RuntimeException(cause)
}
