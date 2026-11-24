package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import com.fentanest.app_file_storage.NativeFileLocks

internal enum class NativeHistoryRead(val wire:String,val priority:Int){ABSENT("absent",0),PRESENT("present",1),UNREADABLE("unreadable",2),MALFORMED("malformed",3)}
/** Original native namespace only. No OWNER/UPLOAD/secure-storage coverage is inferred. */
internal class ControlRecoveryInventory(private val app:Context,private val io:ControlRecoveryIo,private val original:RecoveryProbeResult) {
    internal var failReaderForTest:String?=null
    private val metadata=original.controlMetadata?.let {JSONObject(it)}
    private fun fields():List<File> = app.noBackupFilesDir.listFiles()?.toList() ?: throw java.io.IOException("native inventory unavailable")
    private fun json(file:File):JSONObject {require(file.isFile && file.canonicalFile==file.absoluteFile);return ControlRecoveryJson.objectFrom(file.readBytes(),32*1024*1024)}
    private fun found(value:Boolean)=if(value)NativeHistoryRead.PRESENT else NativeHistoryRead.ABSENT
    private fun lineage():List<File> = fields().filter {it.name.startsWith("campaign_control") && it.name !in setOf("campaign_control_v1.db","campaign_control_v1.db-wal","campaign_control_v1.db-shm","campaign_control_v1.db-journal","campaign_owner.lock") && !it.name.startsWith("campaign_control_probe-")}
    private fun history():NativeHistoryRead {
        val decision=com.fentanest.app_file_storage.NativeStorage.quarantineFiles(app,io.file("campaign_control_v1.db").path).inspectBeforeOpen().status
        require(decision!="blocked_manifest")
        val records=lineage()
        for(f in records) {
            require(f.isFile && f.canonicalFile==f.absoluteFile)
            when {
                f.name.startsWith("campaign_control_recovery_v1.json")->RecoveryPlan.parse(json(f))
                f.name.contains(".manifest.json")->com.fentanest.app_file_storage.QuarantineManifest.parse(io.file("campaign_control_v1.db"),f.readText())
                f.name.contains(".corrupt.") || f.name.contains(".stage-")->Unit // paired inventory is separately validated by coordinator; presence is history
                else->throw IllegalArgumentException("unsupported native lineage")
            }
        }
        return found(records.isNotEmpty())
    }
    private fun creation():NativeHistoryRead=found(metadata?.has("recoveryCandidate")==true || lineage().any {it.name.startsWith("campaign_control_recovery_v1.json") || it.name.contains(".stage-")})
    private fun activation():NativeHistoryRead {
        val stamp=metadata?.optJSONObject("recoveryCandidate")
        return found(stamp?.has("approvalNonce")==true || metadata?.has("recoveryApproval")==true)
    }
    private fun issuance():NativeHistoryRead {
        val names=listOf("config.json","outbox.json","result.json","token","hash").map {"attestation_spike.$it"}
        val files=app.filesDir.listFiles() ?: throw java.io.IOException("probe namespace unreadable")
        val matching=files.filter {it.name in names}
        for(f in matching)require(f.isFile && f.canonicalFile==f.absoluteFile && f.length()>0)
        val prefs=app.getSharedPreferences("attestation_spike",Context.MODE_PRIVATE).all
        require(prefs.keys.all {it=="work_id"})
        prefs["work_id"]?.let {require(it is String);requireRecoveryUuid(it)}
        return found(matching.isNotEmpty() || prefs.containsKey("work_id"))
    }
    private fun sharedWork():NativeHistoryRead {
        var positive=false
        val prefs=app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).all
        for((key,value) in prefs) {
            when {
                key=="diagnostics_retry_chain_retired_v2"->require(value is Boolean)
                key=="diagnostics_last_engine"->require(value is Number && value.toLong()>=0)
                key in neutralWorkDefinitions->require(value==neutralWorkDefinitions.getValue(key))
                key in neutralWorkSchemas->require((value as? Number)?.toLong()==1L)
                key in neutralWorkLast->{
                    require(value is String)
                    val row=ControlRecoveryJson.objectFrom(value.toByteArray())
                    require(row.text("task")==key.removePrefix("last:"))
                    require(row.number("at_ms")>=0)
                    val outcome=row.text("outcome")
                    if(outcome !in neutralWorkOutcomes && !(outcome=="schedule_registration_failed" && row.optString("run_id")=="registration"))positive=true
                }
                else->positive=true
            }
        }
        if(readCommunityWorkDbTagsFiles(workDbCandidates(app)))positive=true
        return found(positive)
    }
    private fun workLogs():NativeHistoryRead {
        val root=File(app.noBackupFilesDir,"work_logs");if(!root.exists())return NativeHistoryRead.ABSENT
        require(root.isDirectory && root.canonicalFile==root.absoluteFile)
        return NativeFileLocks.acquire(root,"writer.lock").use {
            var positive=false
            val codes=JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
            fun uuidOrUnbound(value:String){if(value!="unbound")requireRecoveryUuid(value)}
            fun category(value:JSONObject) {
                val wire=value.optJSONObject("row")
                val row=wire ?: value
                if(wire!=null) {
                    require(row.keys().asSequence().toSet()==setOf("seq","occurred_at_client","run_id","category","stage","result_code","counts","duration_ms","app_version"))
                    require(row.number("seq") in 1..9007199254740991L && row.number("duration_ms") in 0..9007199254740991L)
                    requireRecoveryUuid(row.text("run_id"));require(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z").matches(row.text("occurred_at_client")))
                    require(codes.getJSONObject("result_codes").has(row.text("result_code")))
                    val counts=row.getJSONObject("counts");require(counts.length() in 1..4)
                    counts.keys().forEach {key ->require(key in setOf("attempted","succeeded","waiting","failed") && counts.number(key) in 0..9007199254740991L)}
                    uuidOrUnbound(value.text("owner"));require(value.text("login_epoch")=="unbound" || Regex("[0-9a-f]{64}").matches(value.text("login_epoch")))
                    requireRecoveryUuid(value.text("install_id"));requireRecoveryUuid(value.text("stream_epoch"));value.flag("terminal")
                    require(value.optInt("record_version",1) in 1..2)
                    if(value.optInt("record_version",1)==2) {
                        require(Regex("[0-9a-f-]{36}:[1-9][0-9]*").matches(value.text("execution_id")))
                        require(value.text("correlation_kind") in setOf("keyed","unbound","legacy_unknown"))
                    }
                }else {
                    uuidOrUnbound(value.text("owner"));require(value.has("login_epoch") && value.number("started_ms")>=0 && value.has("engine"))
                }
                require(codes.getJSONObject("stages").has(row.text("stage")))
                require(Regex("[0-9]+\\.[0-9]+\\.[0-9]+(?:\\+[0-9]+)?").matches(row.text("app_version")))
                when(row.text("category")) {
                    "upload","campaign","challenge","attestation"->positive=true
                    "schedule"->{
                        // D251: only neutral schedule/schedule results are silent; a completed
                        // row (= executed) is a trace, as is any other result or a non-schedule
                        // stage. A result-less entry is an in-flight run that only started.
                        val result=row.optString("result_code","started")
                        if(row.text("stage")!="schedule" || result !in neutralWorkLogResults)positive=true
                    }
                    "sync","rating"->Unit
                    "bootstrap"->require(row.text("stage")=="bootstrap") // actual main() producer is generic personal bootstrap
                    else->throw IllegalArgumentException("unclassified work-log category")
                }
            }
            for(file in root.listFiles() ?: throw java.io.IOException("work-log inventory unavailable")) {
                when {
                    file.name=="writer.lock"->Unit
                    Regex("send-[0-9a-f-]{36}\\.lock").matches(file.name)->Unit
                    file.name in setOf("state.json","state.json.bak","state.json.new")->{
                        val state=json(file);require(state.number("format_version") in 1L..2L)
                        require(state.keys().asSequence().all {it in setOf("format_version","install_id","store_generation","execution_high_water","streams","current","active","pending_append")})
                        requireRecoveryUuid(state.text("install_id"))
                        val active=state.getJSONObject("active");active.keys().forEach {key ->category(active.getJSONObject(key))}
                        state.optJSONObject("pending_append")?.getJSONObject("record")?.let(::category)
                        val streams=state.getJSONObject("streams");streams.keys().forEach {key ->val stream=streams.getJSONObject(key);require(stream.keys().asSequence().all {it in setOf("owner","last_seq","ack_seq","gaps","pending","probe","blocked","blocked_reason","row_limit","gap_limit")});require(stream.getJSONArray("gaps").length()==0);require(stream.number("ack_seq")>=0 && stream.number("last_seq")>=stream.number("ack_seq"));if(stream.number("ack_seq")>0 || stream.has("pending") || stream.has("probe") || stream.optBoolean("blocked"))positive=true}
                    }
                    Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}\\.jsonl").matches(file.name)->{
                        require(file.isFile && file.canonicalFile==file.absoluteFile)
                        val bytes=file.readBytes();require(bytes.isEmpty() || bytes.last()=='\n'.code.toByte())
                        file.forEachLine(Charsets.UTF_8){line ->require(line.isNotEmpty());val record=ControlRecoveryJson.objectFrom(line.toByteArray());require(record.optInt("record_version",1) in 1..2);category(record)}
                    }
                    else->throw IllegalArgumentException("unclassified work-log file")
                }
            }
            found(positive)
        }
    }
    private fun unclassified():NativeHistoryRead {
        val allowedControl=Regex("campaign_control_v1\\.db(?:-wal|-shm|-journal)?")
        for(file in fields().filter {it.name.startsWith("campaign_control")}) {
            if(allowedControl.matches(file.name) || file.name.startsWith("campaign_control_recovery_v1.json") || file.name.contains(".corrupt.") || file.name.contains(".stage-") || file.name.contains(".manifest.json") || file.name.startsWith("campaign_control_probe-"))continue
            throw IllegalArgumentException("unclassified native control file")
        }
        // F6 T2/T3 quarantine namespace (Opus TransferQuarantine.kt): a known item, never
        // counted as residue. Anything else at that name is not the namespace.
        val quarantine=File(app.noBackupFilesDir,"transfer-quarantine")
        if(quarantine.canonicalFile.name!=quarantine.name || (quarantine.exists() && !quarantine.isDirectory))throw IllegalArgumentException("unclassified transfer quarantine")
        val runtime=AttestationRuntime.get(app);runtime.inspectRecoveryUnclassified()
        return NativeHistoryRead.ABSENT
    }
    fun capture():NativeRecoveryAudit {
        val required=controlV2SourceEvidenceRules.getJSONObject("coverage").getJSONObject("nativeReplyAggregation").getJSONObject("byReadKey")
        val readers=linkedMapOf<String,()->NativeHistoryRead>(
            "file.control_history" to ::history,"native.creation" to ::creation,"native.activation" to ::activation,
            "native.attestation_key" to {NativeHistoryRead.entries.single {it.wire==AttestationRuntime.get(app).inspectRecoveryKeyHistory()}},
            "native.sequence_inventory" to {NativeHistoryRead.entries.single {it.wire==AttestationRuntime.get(app).inspectRecoveryCounterHistory()}},
            "native.issuance_probe" to ::issuance,"native.shared_work" to ::sharedWork,"native.shared_worklogs" to ::workLogs,
            "native.current_generation" to ::creation,
            "native.control_valid_row" to {if(original.continuity!=null) {if(original.legacyRow=="v275_never_bound")NativeHistoryRead.ABSENT else NativeHistoryRead.PRESENT} else if(original.kind==RecoveryProbeKind.NEEDS_SOURCE)NativeHistoryRead.ABSENT else NativeHistoryRead.MALFORMED},
            "native.original_control_rows" to {NativeHistoryRead.entries.single {it.wire==original.priorRowsStatus}},"native.unclassified" to ::unclassified)
        val expected=required.keys().asSequence().flatMap {key ->required.getJSONArray(key).let {a ->(0 until a.length()).map {a.getString(it)}}.asSequence()}.toSet()
        val statuses=linkedMapOf<String,NativeHistoryRead>()
        for(id in expected)statuses[id]=try {
            if(id==failReaderForTest)throw java.io.IOException("injected actual reader failure")
            (readers[id] ?: throw java.io.IOException("required reader missing"))()
        }catch(_:IllegalArgumentException){NativeHistoryRead.MALFORMED}catch(_:org.json.JSONException){NativeHistoryRead.MALFORMED}catch(_:Exception){NativeHistoryRead.UNREADABLE}
        if(readers.keys!=expected)throw ControlError("Fault")
        return NativeRecoveryAudit.fromStatuses(statuses)
    }
}
/** Work DB community registration scan, shared by intake and the T2 decisive read.
 * D251: only the neutral unique names/tags/worker class are silent; anything else
 * (another unique name/task/tag/worker, an orphan spec) is a trace. Strict schema
 * checks throw as before (unreadable/malformed, never absent). Read-only: no
 * WorkManager initializer/migration/status loader. */
/** D251 neutral set (contract intake-source-coverage nativeWork, optlink-4.9.1).
 * Only these exact v2.7.5 app-start values are neutral; anything else is a trace. */
private val neutralWorkDefinitions=mapOf(
    "definition:community-status-check-v3" to "fixed-entry-v1|community-status-check-v3|900000|0|false",
    "definition:community-diagnostics-periodic-v1" to "fixed-entry-v1|community-diagnostics-v1|900000|0|false")
private val neutralWorkSchemas=setOf("schema:community-status-check-v3","schema:community-diagnostics-periodic-v1","schema:community-diagnostics-v1")
private val neutralWorkLast=setOf("last:community-status-check-v3","last:community-diagnostics-v1")
private val neutralWorkOutcomes=setOf("started","deferred","not_eligible","bootstrap_required","bootstrap_failed","interrupted")
/** D251 work-log rule (contract intake-source-coverage nativeWork.workLogs): only these
 * schedule/schedule result_codes are neutral; completed (= executed) is a trace. */
private val neutralWorkLogResults=setOf("started","not_eligible","deferred","bootstrap_failed","interrupted")
private val neutralWorkNames=setOf("community-status-check-v3","community-diagnostics-periodic-v1","community-diagnostics-v1")
private val neutralWorkTags=setOf("community-task:community-status-check-v3","community-task:community-diagnostics-v1","com.fentanest.community_attestation.CommunityBackgroundWorker")
private val neutralWorkClass="com.fentanest.community_attestation.CommunityBackgroundWorker"
private val communityDiagnosticsNext=Regex("^community-diagnostics-next-v2:[0-9]+$")
internal fun workDbCandidates(app:Context)=listOf(File(app.noBackupFilesDir,"androidx.work.workdb"),app.getDatabasePath("androidx.work.workdb")).distinctBy {it.canonicalPath}
internal fun readCommunityWorkDbTags(app:Context):Boolean = readCommunityWorkDbTagsFiles(workDbCandidates(app))
internal fun readCommunityWorkDbTagsFiles(files:List<File>):Boolean {
    var found=false
    for(file in files)if(file.exists()) {
        require(file.isFile && file.canonicalFile==file.absoluteFile)
        SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db ->
            db.rawQuery("PRAGMA user_version",null).use {require(it.moveToFirst() && it.getLong(0)==24L)}
            db.rawQuery("PRAGMA quick_check",null).use {require(it.moveToFirst() && it.getString(0)=="ok")}
            val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'",null).use {c ->buildSet {while(c.moveToNext())add(c.getString(0))}}
            require(tables.containsAll(setOf("WorkSpec","WorkTag","Dependency","WorkName","SystemIdInfo","WorkProgress","Preference","room_master_table")))
            db.rawQuery("SELECT identity_hash FROM room_master_table WHERE id=42",null).use {require(it.moveToFirst() && it.getString(0) in setOf("08b926448d86528e697981ddd30459f7","149fd8ad55885d3fe3549a37a0163243"))}
            db.rawQuery("PRAGMA foreign_key_check",null).use {require(!it.moveToFirst())}
            val nameToSpec=db.rawQuery("SELECT name,work_spec_id FROM WorkName",null).use {c ->buildList<Pair<String,String>> {while(c.moveToNext())add(c.getString(0) to c.getString(1))}}
            if(nameToSpec.any {it.first !in neutralWorkNames && !communityDiagnosticsNext.matches(it.first)})found=true
            val neutralIds=nameToSpec.filter {it.first in neutralWorkNames || communityDiagnosticsNext.matches(it.first)}.map {it.second}.toSet()
            db.rawQuery("SELECT id,worker_class_name FROM WorkSpec",null).use {c ->while(c.moveToNext()) {if(c.getString(0) !in neutralIds || c.getString(1)!=neutralWorkClass)found=true}}
            db.rawQuery("SELECT tag,work_spec_id FROM WorkTag",null).use {c ->while(c.moveToNext()) {if(c.getString(0) !in neutralWorkTags || c.getString(1) !in neutralIds)found=true}}
        }
    }
    return found
}

internal data class NativeRecoveryAudit(val encoded:String) {
    fun json()=JSONObject(encoded)
    fun intake():JSONObject {
        val audit=json();val coverage=controlV2SourceEvidenceRules.getJSONObject("coverage")
        require(audit.keys().asSequence().toSet()==setOf("coverageRevision","catalogSha256","sources"))
        require(audit.number("coverageRevision")==coverage.number("coverageRevision"))
        // D370 and the 2.7.7 inventory revise OWNER evidence only. The native
        // sources and projection are identical for these pinned catalogs.
        val hash=audit.text("catalogSha256")
        require(hash==coverage.text("catalogSha256") || hash in previousOwnerCatalogHashes)
        val rules=controlV2SourceEvidenceRules.getJSONObject("coverage").getJSONObject("nativeReplyAggregation")
        val groups=rules.getJSONObject("byReadKey");val reads=obj()
        val expected=groups.keys().asSequence().flatMap {key ->groups.getJSONArray(key).let {a ->(0 until a.length()).map {a.getString(it)}}.asSequence()}.toSet()
        require(audit.getJSONObject("sources").keys().asSequence().toSet()==expected)
        groups.keys().forEach {key ->val ids=groups.getJSONArray(key);val states=(0 until ids.length()).map {NativeHistoryRead.entries.single {v ->v.wire==audit.getJSONObject("sources").getString(ids.getString(it))}};reads.put(key,states.maxBy {it.priority}.wire)}
        return obj("version" to controlV2Schemas.getJSONObject("nativeIntakeReadSet").getJSONObject("properties").getJSONObject("version").get("const"),"reads" to reads)
    }
    companion object {
        private val previousOwnerCatalogHashes = setOf(
            "44c60612cb10f04ffe2ab5ef6a627013447b6c90efe75c28a1488594372b9d03",
            "a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1",
        )
        fun fromStatuses(values:Map<String,NativeHistoryRead>):NativeRecoveryAudit {
            val coverage=controlV2SourceEvidenceRules.getJSONObject("coverage")
            return NativeRecoveryAudit(canonical(obj("coverageRevision" to coverage.number("coverageRevision"),"catalogSha256" to coverage.text("catalogSha256"),"sources" to JSONObject().apply {values.forEach {(k,v)->put(k,v.wire)}})))
        }
    }
}
