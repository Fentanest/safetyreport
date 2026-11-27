package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.RecoveryFileIo
import java.io.File

internal enum class RecoveryProbeKind{HEALTHY,CONTROL_ONLY,NEEDS_SOURCE,FAULT}
/** D274 V4-1: why a FAULT probe could not prove the control row. Only the restart verdict reads it; `get()` and
 * observe keep acting on [RecoveryProbeResult.kind]/[RecoveryProbeResult.reason] exactly as before. */
internal enum class ProbeReadFailure(val wire:String) {
    /** The copy (byte-identical to the original, checked) has a corrupt page or an invalid control row. */
    ROW_INVALID("row_invalid"),
    /** No main file, only its -wal/-shm/-journal. */
    MAIN_ABSENT_WITH_SIDECARS("main_absent_with_sidecars"),
    /** The work copy could not be made or read (space, open, disk IO): says nothing about the original. */
    IO_FAILED("io_failed"),
    /** The original changed between the inventory and the copy. */
    CHANGED_WHILE_READING("changed_while_reading"),
    UNEXPECTED("unexpected"),
}
internal data class RecoveryProbeResult(val kind:RecoveryProbeKind,val inventory:List<RecoveryFamilyPart>,val continuity:RecoveryContinuity?,val reason:RecoveryReason,val emptyShape:String?=null,val controlMetadata:String?=null,val priorRowsStatus:String="unreadable",val legacyRow:String?=null,val d370IdleHistory:Boolean=false,val readFailure:ProbeReadFailure?=null)
/** The original changed while it was being probed (the closing inventory differs). Thrown, never a result. */
internal class ProbeOriginalChanged:IllegalArgumentException("original control family changed while probing")
/** Read a coherent work copy, never checkpoint/migrate/open the original family. No source approval.
 * [copies]: where the work copy lives. Null keeps it next to the original (get()/observe); the restart verdict
 * passes its own `cacheDir/restart-probe/` root so a dead process never leaves a copy in the control lineage. */
internal class ControlRecoveryProbe(private val io:ControlRecoveryIo,private val copies:com.fentanest.app_file_storage.RecoveryFileIo?=null) {
    internal var closeForTest:((SQLiteDatabase)->Unit)?=null
    private class Failed(val failure:ProbeReadFailure):RuntimeException(failure.wire)
    private fun copyFile(name:String):java.io.File {
        val target=copies ?: return io.file(name)
        io.check();require(name.matches(Regex("[A-Za-z0-9_.-]{1,160}")))
        return java.io.File(target.root,name).also {require(it.canonicalFile==it.absoluteFile && it.parentFile==target.root)}
    }
    private fun removeCopy(file:java.io.File)=(copies ?: io.recovery).removeOwned(file)
    fun inspect():RecoveryProbeResult {
        val before=io.inventory();val main=before.first();var db:SQLiteDatabase?=null;var closeUnknown=false
        if(!main.present)return RecoveryProbeResult(if(before.drop(1).any {it.present})RecoveryProbeKind.FAULT else RecoveryProbeKind.NEEDS_SOURCE,before,null,RecoveryReason.UNKNOWN_METADATA,"absent",null,if(before.drop(1).any {it.present})"unreadable" else "absent",
            readFailure=if(before.drop(1).any {it.present})ProbeReadFailure.MAIN_ABSENT_WITH_SIDECARS else null)
        val basename="campaign_control_probe-${uuid()}.db"
        // Which read is running decides what a failure says about the original (V4-1).
        var stage="copy"
        try {
            io.step("probe_before_read")
            for(part in before.filter {it.present}) {
                val original=io.file("campaign_control_v1.db${part.suffix}");val copy=copyFile(basename+part.suffix)
                if(copy.exists())throw Failed(ProbeReadFailure.IO_FAILED)
                val sha256=try {
                    if(copies!=null)io.recovery.copyStreamedSha256To(original,copies,copy) else io.recovery.copyStreamedSha256(original,copy)
                }catch(e:java.io.IOException){throw Failed(ProbeReadFailure.IO_FAILED)}
                if(copy.length()!=part.size || sha256!=part.sha256)throw Failed(ProbeReadFailure.CHANGED_WHILE_READING)
                io.step("probe_after_copy")
            }
            if(io.inventory()!=before)throw Failed(ProbeReadFailure.CHANGED_WHILE_READING)
            stage="open"
            if(main.size==0L && before.filter {it.suffix in setOf("-wal","-journal")}.none {it.present && it.size!!>0L})return RecoveryProbeResult(RecoveryProbeKind.NEEDS_SOURCE,before,null,RecoveryReason.UNKNOWN_METADATA,"zero_bytes",null,"absent")
            db=SQLiteDatabase.openDatabase(copyFile(basename).path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { })
            val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'",null).use {c ->buildSet {while(c.moveToNext())add(c.getString(0))}}
            stage="rows"
            if("control" !in tables)return emptyOrFault(db,tables,before,if(tables.isEmpty())"literal_catalog_tables_zero" else if(tables==setOf("android_metadata"))"android_metadata_only_business_tables_zero" else "supported_partial_schema_no_valid_control_row")
            val rows=db.rawQuery("SELECT id,body FROM control",null).use {c ->buildList {while(c.moveToNext()){require(count()<2);add(c.getString(0) to c.getString(1))}}}
            if(rows.isEmpty())return emptyOrFault(db,tables,before,"control_no_row")
            if(rows.size!=1 || rows.single().first!="1")return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNKNOWN_METADATA,readFailure=ProbeReadFailure.ROW_INVALID)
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
            // The control row above is already read and validated: a damaged auxiliary page now
            // classifies the family as control-only damage. SQLite reports such a page either as
            // quick_check rows or by throwing from quick_check itself; both are the same verdict.
            // A failure to read sqlite_master or the control row stays FAULT (outer catch).
            try {
                db.rawQuery("PRAGMA quick_check",null).use {c ->if(!c.moveToFirst())auxiliaryInvalid=true else do {if(c.getString(0)!="ok")auxiliaryInvalid=true}while(c.moveToNext())}
            }catch(_:android.database.SQLException){auxiliaryInvalid=true}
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
            stage="done"
            io.step("probe_after_read")
            // D244 verdict on the measured fingerprint only (CREATION-SCOPE §5.1:
            // the immutable fingerprint the first current-native open wrote in the
            // same transaction as its schema upgrade). No fingerprint means no
            // proof: the shared judgment rejects (present), never infers
            // never-bound. Business counts are NOT read here; the fingerprint
            // recorded them immutably at first open.
            val verdict=try {legacyRowStatus(control)}catch(_:Exception){null}
            return RecoveryProbeResult(if(auxiliaryInvalid)RecoveryProbeKind.CONTROL_ONLY else RecoveryProbeKind.HEALTHY,before,facts,RecoveryReason.NONE,null,canonical(control),priorRows,verdict,retiredHistory && !auxiliaryInvalid)
        }catch(e:Exception) {
            return RecoveryProbeResult(RecoveryProbeKind.FAULT,before,null,RecoveryReason.UNKNOWN_METADATA,readFailure=classify(stage,e))
        }finally {
            try {
                db?.let {try {closeForTest?.invoke(it) ?: it.close()}catch(e:Exception){closeUnknown=true;throw ProbeCloseFailure(e)}}
                io.step("probe_after_close")
                if(io.inventory()!=before)throw ProbeOriginalChanged()
            }finally {
                if(!closeUnknown)for(suffix in RecoveryFamilyPart.SUFFIXES){val copy=copyFile(basename+suffix);if(copy.exists())removeCopy(copy)}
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

    /** V4-1 table: a corrupt page or an invalid row of the checked copy is the original's damage; a failure to
     * make or open the copy (space, disk IO) is not; anything else is unexpected. */
    private fun classify(stage:String,e:Exception):ProbeReadFailure = when {
        e is Failed->e.failure
        e is android.database.sqlite.SQLiteDatabaseCorruptException && stage!="copy"->ProbeReadFailure.ROW_INVALID
        e is android.database.sqlite.SQLiteCantOpenDatabaseException || e is android.database.sqlite.SQLiteDiskIOException ||
            e is android.database.sqlite.SQLiteFullException->ProbeReadFailure.IO_FAILED
        stage=="copy" && e is java.io.IOException->ProbeReadFailure.IO_FAILED
        stage=="rows" && (e is IllegalArgumentException || e is ControlError || e is java.nio.charset.CharacterCodingException || e is org.json.JSONException)->ProbeReadFailure.ROW_INVALID
        else->ProbeReadFailure.UNEXPECTED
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
    companion object {
        private val copyName=Regex("campaign_control_probe-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\.db(?:-wal|-shm|-journal)?")
        /** Work copies left by a probe of a process that died (or whose close was unknown) before its finally ran.
         * Only the holder of the process-life owner lock probes (every probe step checks the owner proof), so at the
         * moment THIS process first takes that lock — before any probe of its own — every existing copy belongs to
         * a dead process. Call only there. Unknown names with the prefix are left for the classifiers. */
        internal fun sweepDeadProcessCopies(io:ControlRecoveryIo) {
            io.check()
            val names=io.root.list() ?: throw java.io.IOException("native control directory unreadable")
            for(name in names.filter {copyName.matches(it)})io.recovery.removeOwned(io.file(name))
        }
    }
}
