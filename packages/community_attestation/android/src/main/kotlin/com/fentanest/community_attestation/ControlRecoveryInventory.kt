package com.fentanest.community_attestation

import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import androidx.work.Data
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import com.fentanest.app_file_storage.PersonalLoginWork
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.RecoveryReadStorage.Root
import com.fentanest.app_file_storage.RecoverySourceFailure

internal enum class NativeHistoryRead(val wire:String,val priority:Int){ABSENT("absent",0),PRESENT("present",1),UNREADABLE("unreadable",2),MALFORMED("malformed",3)}
/** Original native namespace only. No OWNER/UPLOAD/secure-storage coverage is inferred. */
internal class ControlRecoveryInventory(private val app:Context,private val io:ControlRecoveryIo,private val original:RecoveryProbeResult) {
    internal var failReaderForTest:String?=null
    private val metadata=original.controlMetadata?.let {JSONObject(it)}
    private val source by lazy { RecoveryReadStorage(app) }
    private var inspectAliases = false
    private var inspectSharedHistory = false
    private var validPersonalRegistration = false
    private var unverifiedWorkPrefs = false
    private var validCompletedSharedWork = false
    private var validRetentionGap = false
    private var unfinishedWorkLog = false
    private var validCompletedSchedule = false
    private val probeWork = mutableListOf<LegacyAttestationProbe.Work>()
    private val privateFingerprints = linkedMapOf<String, String>()
    private val aliasWitnesses = linkedMapOf<String, Set<D370AliasRole>>()

    private fun noteAlias(sourceId: String, role: D370AliasRole, databaseName: String = "community.db") {
        if (inspectAliases && source.historicalRootIsAlias(role.root, databaseName)) {
            aliasWitnesses[sourceId] = aliasWitnesses[sourceId].orEmpty() + role
        }
    }

    private fun fields(): List<String> = source.names(Root.NO_BACKUP).orEmpty()
    private fun bytes(root: Root, name: String): ByteArray {
        val bytes = source.bytes(root, name, 32 * 1024 * 1024)
            ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        if (inspectAliases) privateFingerprints["${root.name}:$name"] = digestBytes(bytes)
        return bytes
    }
    private fun json(name: String): JSONObject = ControlRecoveryJson.objectFrom(bytes(Root.NO_BACKUP, name), 32 * 1024 * 1024)
    private fun found(value:Boolean)=if(value)NativeHistoryRead.PRESENT else NativeHistoryRead.ABSENT
    private fun lineage():List<String> = fields().filter {it.startsWith("campaign_control") && it !in setOf("campaign_control_v1.db","campaign_control_v1.db-wal","campaign_control_v1.db-shm","campaign_control_v1.db-journal","campaign_owner.lock") && !it.startsWith("campaign_control_probe-")}
    private fun history(ignoreOwnJournal: Boolean = false):NativeHistoryRead {
        source.verifyControlLineage()
        // The same OWNER directory status ControlFamilyVerdict gives every entry point. Here it is not an open
        // verdict but this reader's own question — "can the history be read?": a manifest nobody can parse is
        // `malformed` history (IllegalArgumentException below); any other status is history present or absent by
        // the lineage names that follow.
        val decision=ControlFamilyVerdict.quarantineStatus(app)
        require(decision!="blocked_manifest")
        val records=lineage()
        for(f in records) {
            if (source.size(Root.NO_BACKUP, f) == null) throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            when {
                f.startsWith("campaign_control_recovery_v1.json")->RecoveryPlan.parse(json(f))
                f.contains(".manifest.json")->com.fentanest.app_file_storage.QuarantineManifest.parse(io.file("campaign_control_v1.db"),bytes(Root.NO_BACKUP, f).decodeToString())
                f.contains(".corrupt.") || f.contains(".stage-")->Unit // paired inventory is separately validated by coordinator; presence is history
                // OWNER publication journal of a native candidate: strictly parsed; the stage/tmp/lock
                // names are presence-only history like the stage above.
                f==ControlPublishNames.JOURNAL->com.fentanest.app_file_storage.FilePublishPhaseWriter(io.file(f)).read() ?: throw IllegalArgumentException("publication journal vanished")
                f in ControlPublishNames.ALL || RestartControlPortImpl.isLineageName(f)->Unit
                else->throw IllegalArgumentException("unsupported native lineage")
            }
        }
        val originalRecords = if (ignoreOwnJournal) records.filterNot {
            it in setOf("campaign_control_recovery_v1.json", "campaign_control_recovery_v1.json.new")
        } else records
        if (originalRecords.isNotEmpty()) noteAlias("file.control_history", D370AliasRole.NO_BACKUP)
        return found(originalRecords.isNotEmpty() || com.fentanest.app_file_storage.TransferQuarantine.hasUserRestartHistory(app))
    }
    private fun creation():NativeHistoryRead=found(metadata?.has("recoveryCandidate")==true || lineage().any {it.startsWith("campaign_control_recovery_v1.json") || it.contains(".stage-") || it in ControlPublishNames.ALL})
    private fun activation():NativeHistoryRead {
        val stamp=metadata?.optJSONObject("recoveryCandidate")
        return found(stamp?.has("approvalNonce")==true || metadata?.has("recoveryApproval")==true)
    }
    private fun issuance():NativeHistoryRead {
        val names=listOf("config.json","outbox.json","result.json","token","hash").map {"attestation_spike.$it"}
        val matching = source.names(Root.FILES).orEmpty().filter { it in names }
        for (name in matching) {
            val size = source.size(Root.FILES, name) ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            require(size > 0)
            if (inspectAliases) privateFingerprints["issuance:$name"] = size.toString()
        }
        val prefs=app.getSharedPreferences("attestation_spike",Context.MODE_PRIVATE).all
        require(prefs.keys.all {it=="work_id"})
        prefs["work_id"]?.let {require(it is String);requireRecoveryUuid(it)}
        if (matching.isNotEmpty()) noteAlias("native.issuance_probe", D370AliasRole.FILES)
        return found(matching.isNotEmpty() || prefs.containsKey("work_id"))
    }
    private fun sharedWork(): NativeHistoryRead {
        var positive = false
        val prefs = PersonalLoginWork.legacyPrefs(source)
        for ((key, value) in prefs) {
            if (inspectSharedHistory && inspectSharingWorkPreference(key, value)) {
                positive = true
                continue
            }
            when {
                key == "diagnostics_retry_chain_retired_v2" -> require(value is Boolean)
                key == "diagnostics_last_engine" -> require(value is Number && value.toLong() >= 0)
                key == "definition:${PersonalLoginWork.NAME}" -> require(value == PersonalLoginWork.DEFINITION)
                key == "schema:${PersonalLoginWork.NAME}" -> require(value == 1 || value == 1L)
                key in neutralWorkDefinitions -> require(value == neutralWorkDefinitions.getValue(key))
                key in neutralWorkSchemas -> require((value as? Number)?.toLong() == 1L)
                key in neutralWorkLast || key == PersonalLoginWork.LAST_KEY -> {
                    require(value is String)
                    val row = ControlRecoveryJson.objectFrom(value.toByteArray())
                    require(row.text("task") == key.removePrefix("last:"))
                    require(row.number("at_ms") >= 0)
                    val outcome = row.text("outcome")
                    val personal = key == PersonalLoginWork.LAST_KEY
                    if (personal) {
                        if (PersonalLoginWork.parseLast(value) == null) {
                            positive = true
                            unverifiedWorkPrefs = true
                        }
                    }
                    val registrationFailure = outcome == "schedule_registration_failed" &&
                        row.optString("run_id") == "registration"
                    if (outcome !in neutralWorkOutcomes && !(personal && outcome == "executed") &&
                        !registrationFailure) positive = true
                }
                else -> {
                    positive = true
                    unverifiedWorkPrefs = true
                }
            }
        }
        // CONTROL has accepted either integral XML type for this legacy marker.
        // Ordinary transfer only exempts the int type emitted by the old writer.
        val legacySchema = prefs[PersonalLoginWork.SCHEMA_KEY]
        val legacyRegistration = prefs[PersonalLoginWork.DEFINITION_KEY] == PersonalLoginWork.DEFINITION &&
            (legacySchema == 1 || legacySchema == 1L)
        val personalPrefs = legacyRegistration || PersonalLoginWork.read(app).registered
        if (readWorkSnapshots(source, listOf(Root.NO_BACKUP, Root.DATABASES),
                personalRegistration = { if (inspectSharedHistory && personalPrefs) validPersonalRegistration = true },
                sharedRegistration = if (!inspectSharedHistory) null else { name, task, completed ->
                    val schema = prefs["schema:$name"]
                    if (schema != 1 && schema != 1L) unverifiedWorkPrefs = true
                    if (task == name && name == "community-upload-periodic" &&
                        prefs["definition:$name"] != "fixed-entry-v1|community-upload-periodic|3600000|0|false") {
                        unverifiedWorkPrefs = true
                    }
                    if (completed) validCompletedSharedWork = true
                },
                probeRegistration = if (inspectSharedHistory) {
                    { row -> probeWork.add(row) }
                } else null,
                unclassified = { if (inspectSharedHistory) unverifiedWorkPrefs = true }) { root, copy ->
            if (inspectAliases) privateFingerprints["work:${root.name}"] = copy.contentFingerprint
            val role = if (root == Root.NO_BACKUP) D370AliasRole.NO_BACKUP else D370AliasRole.DATABASES
            noteAlias("native.shared_work", role, "androidx.work.workdb")
        }) positive = true
        return found(positive)
    }

    private fun inspectSharingWorkPreference(key: String, value: Any?): Boolean {
        when {
            key == "definition:community-upload-periodic" ->
                require(value == "fixed-entry-v1|community-upload-periodic|3600000|0|false")
            key.startsWith("schema:") && key.removePrefix("schema:") in sharingWorkNames ->
                require(value == 1 || value == 1L)
            key.startsWith("last:") && key.removePrefix("last:") in sharingWorkNames.values -> {
                require(value is String)
                val row = ControlRecoveryJson.objectFrom(value.toByteArray())
                require(row.keys().asSequence().toSet() == setOf("task", "run_id", "outcome", "at_ms"))
                require(row.text("task") == key.removePrefix("last:") && row.number("at_ms") >= 0)
                val result = row.text("outcome")
                val run = row.text("run_id")
                if (result == "schedule_registration_failed") require(run == "registration")
                else {
                    requireRecoveryUuid(run)
                    require(result in neutralWorkOutcomes + "executed")
                    if (result == "executed") validCompletedSharedWork = true
                }
            }
            else -> return false
        }
        return true
    }
    // Separate producer validation from the existing twelve-source audit.
    private var producerWorkLogs = NativeHistoryRead.UNREADABLE
    private fun workLogs():NativeHistoryRead {
        return source.withInventoryLock(RecoveryReadStorage.InventoryLock.WORK_LOG) { names ->
            var positive=false
            var legacyGap = false
            var onlyRetentionGaps = true
            var producerPositive = false
            val states = mutableMapOf<String, JSONObject>()
            val records = mutableListOf<JSONObject>()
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
            for (file in names) {
                if (file == "writer.lock") continue
                if (Regex("send-[0-9a-f-]{36}[.]lock").matches(file)) {
                    source.verifySendLock(file)
                    continue
                }
                if (source.size(Root.NO_BACKUP, "work_logs/$file") == null) throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
                when {
                    file in setOf("state.json","state.json.bak","state.json.new")->{
                        val state = try {
                            json("work_logs/$file")
                        } catch (error: java.nio.charset.CharacterCodingException) {
                            throw IllegalArgumentException("work_log_state_utf8", error)
                        }
                        require(state.number("format_version") in 1L..2L)
                        WorkLogCleanupProvenance.validateState(codes, state)
                        requireRecoveryUuid(state.text("install_id"))
                        val active=state.getJSONObject("active");active.keys().forEach {key ->category(active.getJSONObject(key))}
                        state.optJSONObject("pending_append")?.getJSONObject("record")?.let(::category)
                        states[file] = state
                        val streams = state.getJSONObject("streams")
                        for (key in streams.keys()) {
                            val stream = streams.getJSONObject(key)
                            require(stream.keys().asSequence().all { it in setOf("owner", "last_seq", "ack_seq", "gaps", "pending", "probe", "blocked", "blocked_reason", "row_limit", "gap_limit") })
                            val gaps = workLogGaps(stream)
                            if (gaps.isNotEmpty()) legacyGap = true
                            val entries = stream.getJSONArray("gaps")
                            if ((0 until entries.length()).any { entries.getJSONObject(it).getString("reason") != "retention" }) {
                                onlyRetentionGaps = false
                            }
                            if (gaps.isNotEmpty() || stream.has("pending") || stream.has("probe")) producerPositive = true
                            if (stream.number("ack_seq") > 0 || stream.has("pending") || stream.has("probe") || stream.optBoolean("blocked")) positive = true
                        }
                    }
                    Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}\\.jsonl").matches(file)->{
                        val bytes = bytes(Root.NO_BACKUP, "work_logs/$file")
                        require(bytes.isEmpty() || bytes.last()=='\n'.code.toByte())
                        bytes.inputStream().bufferedReader().useLines { lines ->
                            lines.forEach { line -> require(line.isNotEmpty()); val record=ControlRecoveryJson.objectFrom(line.toByteArray()); require(record.optInt("record_version",1) in 1..2); category(record); records.add(record) }
                        }
                    }
                    else->throw IllegalArgumentException("unclassified work-log file")
                }
            }
            // AtomicFile treats the backup as committed when it survives.
            val committed = states["state.json.bak"] ?: states["state.json"]
            committed?.optJSONObject(WorkLogCleanupProvenance.PENDING)?.let { pending ->
                val name = pending.getString("file_name")
                if (name in names) {
                    WorkLogCleanupProvenance.verifyPendingFile(codes, committed, pending, bytes(Root.NO_BACKUP, "work_logs/$name"))
                }
            }
            producerWorkLogs = try {
                if (committed == null) {
                    require(records.isEmpty())
                    unfinishedWorkLog = states.isNotEmpty()
                } else {
                    val streams = committed.getJSONObject("streams")
                    val pending = committed.optJSONObject("pending_append")?.getJSONObject("record")
                    val byStream = records.groupBy { it.text("stream_epoch") }
                    for (record in records + listOfNotNull(pending)) {
                        validateStoredWorkLogRecord(codes, committed, record)
                    }
                    for (epoch in streams.keys()) {
                        val stream = streams.getJSONObject(epoch)
                        val sequences = byStream[epoch].orEmpty().map { workLogSequence(it.getJSONObject("row"), "seq") }
                        val pendingSequence = pending?.takeIf { it.text("stream_epoch") == epoch }
                            ?.let { workLogSequence(it.getJSONObject("row"), "seq") }
                        validateWorkLogCoverage(stream, sequences, pendingSequence)
                        validatePendingWorkLogState(codes, committed, epoch, stream)
                    }
                    if (pending != null) producerPositive = true
                    val settled = !committed.has("pending_append") && states.size == 1 &&
                        !committed.has(WorkLogCleanupProvenance.PENDING)
                    val noPending = streams.keys().asSequence().all { epoch ->
                        val stream = streams.getJSONObject(epoch)
                        !stream.has("pending") && !stream.has("probe") && !stream.optBoolean("blocked")
                    }
                    val active = committed.getJSONObject("active")
                    val activeShared = active.keys().asSequence().any { id ->
                        val scope = active.getJSONObject(id)
                        when (scope.text("category")) {
                            "upload", "campaign", "challenge", "attestation", "schedule" -> true
                            "bootstrap" -> scope.text("owner") != "unbound"
                            else -> false
                        }
                    }
                    unfinishedWorkLog = !settled || !noPending || activeShared
                    validRetentionGap = legacyGap && onlyRetentionGaps && !unfinishedWorkLog
                    validCompletedSchedule = records.any {
                        val row = it.getJSONObject("row")
                        row.text("category") == "schedule" && row.text("stage") == "schedule" &&
                            row.text("result_code") == "completed" && it.flag("terminal")
                    }
                }
                found(positive || producerPositive)
            } catch (_: IllegalArgumentException) {
                NativeHistoryRead.MALFORMED
            } catch (_: org.json.JSONException) {
                NativeHistoryRead.MALFORMED
            }
            if (producerWorkLogs in setOf(NativeHistoryRead.PRESENT, NativeHistoryRead.ABSENT)) {
                noteAlias("native.shared_worklogs", D370AliasRole.NO_BACKUP)
            }
            if (legacyGap) NativeHistoryRead.MALFORMED else found(positive)
        } ?: run {
            producerWorkLogs = NativeHistoryRead.ABSENT
            NativeHistoryRead.ABSENT
        }
    }
    private fun unclassified():NativeHistoryRead {
        val allowedControl=Regex("campaign_control_v1\\.db(?:-wal|-shm|-journal)?")
        for(file in fields().filter {it.startsWith("campaign_control")}) {
            if(allowedControl.matches(file) || file.startsWith("campaign_control_recovery_v1.json") || file.contains(".corrupt.") || file.contains(".stage-") || file.contains(".manifest.json") || file.startsWith("campaign_control_probe-") || file in ControlPublishNames.ALL ||
                // D274 O2 check 2: the exact producer names (e.g. the publish stage's -wal/-shm/-journal pair).
                RestartControlPortImpl.isLineageName(file))continue
            throw IllegalArgumentException("unclassified native control file")
        }
        // F6 T2/T3 quarantine namespace (Opus TransferQuarantine.kt): a known item, never
        // counted as residue. Anything else at that name is not the namespace.
        source.names(Root.NO_BACKUP, "transfer-quarantine")?.forEach {
            source.treeSize(Root.NO_BACKUP, "transfer-quarantine/$it")
        }
        val runtime=AttestationRuntime.forRecoveryInventory(app);runtime.inspectRecoveryUnclassified()
        return NativeHistoryRead.ABSENT
    }
    fun capture():NativeRecoveryAudit = captureWithProducerReads().first

    internal fun captureWithProducerReads(): Pair<NativeRecoveryAudit, NativeHistoryRead> =
        captureInventory(ignoreOwnJournal = false, inspectAliases = false).let { it.ordinary to it.producerWorkLogs }

    internal fun captureForD370(ignoreOwnJournal: Boolean): D370NativeInventory =
        captureInventory(ignoreOwnJournal, inspectAliases = true)

    internal data class SharedHistoryRead(
        val capture: D370NativeInventory,
        val validRetentionGap: Boolean,
        val typedWork: Boolean,
        val rejectedWork: Boolean,
        val probe: LegacyAttestationProbe.Read,
    )

    fun captureSharedHistory(): SharedHistoryRead {
        inspectSharedHistory = true
        val capture = captureForD370(ignoreOwnJournal = false)
        val unfinishedCounter = source.withInventoryLock(RecoveryReadStorage.InventoryLock.SEQUENCE) { names ->
            names.any {
                it.startsWith("sequence-") && '.' in it &&
                    !(it.endsWith(".creation.json") && it.removeSuffix(".creation.json") in names)
            }
        } ?: false
        val probe = try {
            LegacyAttestationProbe.classify(LegacyAttestationProbe.Files.capture(source), probeWork)
        } catch (_: Exception) {
            LegacyAttestationProbe.Read(LegacyAttestationProbe.State.UNKNOWN)
        }
        return SharedHistoryRead(
            capture, validRetentionGap,
            validPersonalRegistration || validCompletedSchedule || validCompletedSharedWork,
            unverifiedWorkPrefs || unfinishedCounter || unfinishedWorkLog ||
                capture.producerWorkLogs in setOf(NativeHistoryRead.MALFORMED, NativeHistoryRead.UNREADABLE),
            probe,
        )
    }

    private fun captureInventory(ignoreOwnJournal: Boolean, inspectAliases: Boolean): D370NativeInventory {
        this.inspectAliases = inspectAliases
        aliasWitnesses.clear()
        privateFingerprints.clear()
        producerWorkLogs = NativeHistoryRead.UNREADABLE
        validPersonalRegistration = false
        validCompletedSharedWork = false
        unverifiedWorkPrefs = false
        validRetentionGap = false
        unfinishedWorkLog = false
        validCompletedSchedule = false
        probeWork.clear()
        val required=controlV2SourceEvidenceRules.getJSONObject("coverage").getJSONObject("nativeReplyAggregation").getJSONObject("byReadKey")
        val readers=linkedMapOf<String,()->NativeHistoryRead>(
            "file.control_history" to { history(ignoreOwnJournal) },"native.creation" to ::creation,"native.activation" to ::activation,
            "native.attestation_key" to {NativeHistoryRead.entries.single {it.wire==AttestationRuntime.forRecoveryInventory(app).inspectRecoveryKeyHistory()}},
            "native.sequence_inventory" to {NativeHistoryRead.entries.single {it.wire==AttestationRuntime.forRecoveryInventory(app).inspectRecoveryCounterHistory()}},
            "native.issuance_probe" to ::issuance,"native.shared_work" to ::sharedWork,"native.shared_worklogs" to ::workLogs,
            "native.current_generation" to ::creation,
            "native.control_valid_row" to {if(original.continuity!=null) {if(original.legacyRow=="v275_never_bound")NativeHistoryRead.ABSENT else NativeHistoryRead.PRESENT} else if(original.kind==RecoveryProbeKind.NEEDS_SOURCE)NativeHistoryRead.ABSENT else NativeHistoryRead.MALFORMED},
            "native.original_control_rows" to {NativeHistoryRead.entries.single {it.wire==original.priorRowsStatus}},"native.unclassified" to ::unclassified)
        val expected=required.keys().asSequence().flatMap {key ->required.getJSONArray(key).let {a ->(0 until a.length()).map {a.getString(it)}}.asSequence()}.toSet()
        val statuses=linkedMapOf<String,NativeHistoryRead>()
        for(id in expected)statuses[id]=try {
            if(id==failReaderForTest)throw java.io.IOException("injected actual reader failure")
            (readers[id] ?: throw java.io.IOException("required reader missing"))()
        }catch(error:RecoverySourceFailure){if(error.kind==RecoverySourceFailure.Kind.unsafePath)NativeHistoryRead.MALFORMED else NativeHistoryRead.UNREADABLE}catch(_:IllegalArgumentException){NativeHistoryRead.MALFORMED}catch(_:org.json.JSONException){NativeHistoryRead.MALFORMED}catch(_:Exception){NativeHistoryRead.UNREADABLE}
        if(readers.keys!=expected)throw ControlError("Fault")
        val ordinaryWorkLogs = statuses.getValue("native.shared_worklogs")
        if (ordinaryWorkLogs == NativeHistoryRead.UNREADABLE ||
            (ordinaryWorkLogs == NativeHistoryRead.MALFORMED && producerWorkLogs == NativeHistoryRead.UNREADABLE)) {
            producerWorkLogs = ordinaryWorkLogs
        }
        return D370NativeInventory(
            NativeRecoveryAudit.fromStatuses(statuses), producerWorkLogs, aliasWitnesses.toMap(),
            digest(canonical(JSONObject(privateFingerprints))),
        )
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
 * schedule/schedule result_codes are neutral; completed and request_failed are traces. */
private val neutralWorkLogResults=setOf("started","not_eligible","deferred","bootstrap_failed","interrupted")
private val neutralWorkNames=setOf("community-status-check-v3","community-diagnostics-periodic-v1","community-diagnostics-v1")
private val neutralWorkTags=setOf("community-task:community-status-check-v3","community-task:community-diagnostics-v1","com.fentanest.community_attestation.CommunityBackgroundWorker")
private val neutralWorkClass="com.fentanest.community_attestation.CommunityBackgroundWorker"
private const val notificationWorkClass="com.fentanest.mysafetyreport.NotificationWork"
private val notificationWorkNames=setOf("notification-processing","notification-processing-recovery")
private val personalLoginData=Data.Builder().putString("task",PersonalLoginWork.TASK).build()
private val sharingWorkNames = mapOf(
    "community-upload-periodic" to "community-upload-periodic",
    "community-upload-wake-v3" to "community-upload-periodic",
    "community-midnight" to "community-midnight",
    "community-cloud-recovery-v1" to "community-cloud-recovery",
    "community-upload-resume-v1" to "community-upload-resume",
)
private val communityDiagnosticsNext=Regex("^community-diagnostics-next-v2:[0-9]+$")
internal fun readWorkSnapshots(
    source: RecoveryReadStorage,
    roots: List<Root>,
    personalRegistration: () -> Unit = {},
    sharedRegistration: ((String, String, Boolean) -> Unit)? = null,
    probeRegistration: ((LegacyAttestationProbe.Work) -> Unit)? = null,
    unclassified: () -> Unit = {},
    validated: (Root, RecoveryReadStorage.SqliteCopy) -> Unit = { _, _ -> },
): Boolean {
    val seen = mutableSetOf<Any>()
    var present = false
    for (root in roots) {
        source.sqlite(root, "androidx.work.workdb", retryChanged = true) { copy ->
            if (copy != null) {
                if (seen.add(copy.identity) && readCommunityWorkDbTagsFiles(
                        listOf(copy.file), personalRegistration, sharedRegistration, unclassified, probeRegistration)) present = true
                validated(root, copy)
            }
        }
    }
    return present
}
internal fun readCommunityWorkDbTagsFiles(
    files: List<File>, personalRegistration: () -> Unit = {},
    sharedRegistration: ((String, String, Boolean) -> Unit)? = null,
    unclassified: () -> Unit = {},
    probeRegistration: ((LegacyAttestationProbe.Work) -> Unit)? = null,
): Boolean {
    var found=false
    for(file in files)if(file.exists()) {
        require(file.isFile && file.canonicalFile==file.absoluteFile)
        SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READWRITE,android.database.DatabaseErrorHandler { }).use {db ->
            db.rawQuery("PRAGMA user_version",null).use {require(it.moveToFirst() && it.getLong(0)==24L)}
            db.rawQuery("PRAGMA quick_check",null).use {require(it.moveToFirst() && it.getString(0)=="ok")}
            val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'",null).use {c ->buildSet {while(c.moveToNext())add(c.getString(0))}}
            require(tables.containsAll(setOf("WorkSpec","WorkTag","Dependency","WorkName","SystemIdInfo","WorkProgress","Preference","room_master_table")))
            db.rawQuery("SELECT identity_hash FROM room_master_table WHERE id=42",null).use {require(it.moveToFirst() && it.getString(0) in setOf("08b926448d86528e697981ddd30459f7","149fd8ad55885d3fe3549a37a0163243"))}
            db.rawQuery("PRAGMA foreign_key_check",null).use {require(!it.moveToFirst())}
            fun entries(table: String, column: String): Map<String, Set<String>> =
                db.rawQuery("SELECT work_spec_id,$column FROM $table", null).use { cursor ->
                    val byId = mutableMapOf<String, MutableSet<String>>()
                    while (cursor.moveToNext()) {
                        byId.getOrPut(cursor.getString(0)) { mutableSetOf() }.add(cursor.getString(1))
                    }
                    byId
                }
            val namesById = entries("WorkName", "name")
            val tagsById = entries("WorkTag", "tag")
            val ids = mutableSetOf<String>()
            val columns = db.rawQuery("PRAGMA table_info(WorkSpec)", null).use { cursor ->
                val name = cursor.getColumnIndexOrThrow("name")
                buildSet { while (cursor.moveToNext()) add(cursor.getString(name)) }
            }
            val hasInput = "input" in columns
            val inputColumn = (if (hasInput) ",input" else "") +
                (if (sharedRegistration == null && probeRegistration == null) "" else ",state") +
                (if (probeRegistration != null && "output" in columns) ",output" else "")
            db.rawQuery("SELECT id,worker_class_name$inputColumn FROM WorkSpec", null).use { row ->
                while (row.moveToNext()) {
                    val id = row.getString(0)
                    ids.add(id)
                    val worker = row.getString(1)
                    val names = namesById[id].orEmpty()
                    val tags = tagsById[id].orEmpty()
                    if (probeRegistration != null && (worker == LegacyAttestationProbe.workerClass ||
                            LegacyAttestationProbe.workName in names)) {
                        require(worker == LegacyAttestationProbe.workerClass && names == setOf(LegacyAttestationProbe.workName) &&
                            tags == setOf(worker) && hasInput)
                        requireRecoveryUuid(id)
                        val input = row.getColumnIndexOrThrow("input")
                        require(row.getType(input) == Cursor.FIELD_TYPE_BLOB)
                        val bytes = row.getBlob(input)
                        val data = Data.fromByteArray(bytes).keyValueMap
                        val project = data["cloud_project_number"] as? Long ?: throw IllegalArgumentException("probe_input")
                        require(project >= 0 && bytes.contentEquals(Data.Builder().putLong("cloud_project_number", project).build().toByteArray()))
                        val state = row.getColumnIndexOrThrow("state")
                        val output = row.getColumnIndexOrThrow("output")
                        require(row.getType(state) == Cursor.FIELD_TYPE_INTEGER && row.getInt(state) in 0..5 &&
                            row.getType(output) == Cursor.FIELD_TYPE_BLOB)
                        probeRegistration(LegacyAttestationProbe.Work(id, row.getInt(state),
                            Data.fromByteArray(row.getBlob(output)).keyValueMap))
                        found = true
                        continue
                    }
                    val neutral = when (names.singleOrNull()) {
                        in notificationWorkNames -> worker == notificationWorkClass &&
                            tags == setOf(notificationWorkClass) &&
                            hasInput && matchesPersonalWorkInput(row, Data.EMPTY)
                        PersonalLoginWork.NAME -> worker == neutralWorkClass &&
                            tags == setOf("community-task:${PersonalLoginWork.TASK}", neutralWorkClass) &&
                            hasInput && matchesPersonalWorkInput(row, personalLoginData)
                        else -> worker == neutralWorkClass && names.isNotEmpty() &&
                            names.all { it in neutralWorkNames || communityDiagnosticsNext.matches(it) } &&
                            tags.all { it in neutralWorkTags }
                    }
                    if (neutral && names.singleOrNull() == PersonalLoginWork.NAME) personalRegistration()
                    if (!neutral) {
                        found = true
                        val name = names.singleOrNull()
                        val task = name?.let(sharingWorkNames::get)
                        if (sharedRegistration != null && name != null && task != null &&
                            worker == neutralWorkClass && tags == setOf("community-task:$task", neutralWorkClass) &&
                            hasInput && matchesPersonalWorkInput(row, Data.Builder().putString("task", task).build())) {
                            val state = row.getColumnIndexOrThrow("state")
                            require(row.getType(state) == Cursor.FIELD_TYPE_INTEGER && row.getInt(state) in 0..5)
                            sharedRegistration(name, task, row.getInt(state) == 2)
                        } else unclassified()
                    }
                }
            }
            if (!ids.containsAll(namesById.keys) || !ids.containsAll(tagsById.keys)) {
                found = true
                unclassified()
            }
        }
    }
    return found
}

private fun matchesPersonalWorkInput(row: Cursor, expected: Data): Boolean {
    val input = row.getColumnIndexOrThrow("input")
    if (row.getType(input) != Cursor.FIELD_TYPE_BLOB) return false
    val bytes = row.getBlob(input)
    // WorkManager's decoder can return an empty or partial map after an I/O
    // error. These fixed payloads have a single encoding in the shipped writer.
    return bytes.contentEquals(expected.toByteArray()) &&
        Data.fromByteArray(bytes).keyValueMap == expected.keyValueMap
}

internal data class NativeRecoveryAudit(val encoded:String) {
    fun json()=JSONObject(encoded)
    fun withSourceRead(source: String, status: NativeHistoryRead): NativeRecoveryAudit {
        val value = json()
        val sources = value.getJSONObject("sources")
        require(sources.has(source))
        sources.put(source, status.wire)
        return NativeRecoveryAudit(canonical(value))
    }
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
            "07d074639b4284068b1daf44bbc3841b25c406449ec7c910168c9bf1129dffcb", // D519 retains the source vector and its aggregation.
            "1d15cdbb45429cec5a69fdd267947c8df52ccfc9f1d1ed64ede7883516cb45ed",
            "366646808e8055b0e8dd0cba572aea905d752633be853edb9bee9021136b6abd",
            "755eb70da3901c2feef6d1dc4b066901bbcbf4f4fdd535be3ad6cbd3efb66539", // 2.7.9 retained writer catalog
            "b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee",
            "44c60612cb10f04ffe2ab5ef6a627013447b6c90efe75c28a1488594372b9d03",
            "a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1",
            "6a4af4b4e7f1befafbce4f4bef7b7a4342e130f8bb709e57e6042d7e3ab1e37e", // 2.7.18–2.7.19 shipped catalog (only documentSha256 differs)
            "88e173d0d49c18a361b30354d63a28fd4b5d880f7ead4e2b5fffe45c1ffad3c6", // 2.7.20–2.7.24 shipped catalog (only prefsClassification.sha256 differs)
        )
        fun fromStatuses(values:Map<String,NativeHistoryRead>):NativeRecoveryAudit {
            val coverage=controlV2SourceEvidenceRules.getJSONObject("coverage")
            return NativeRecoveryAudit(canonical(obj("coverageRevision" to coverage.number("coverageRevision"),"catalogSha256" to coverage.text("catalogSha256"),"sources" to JSONObject().apply {values.forEach {(k,v)->put(k,v.wire)}})))
        }
    }
}
