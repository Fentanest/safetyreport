package com.fentanest.community_attestation

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.RecoveryReadStorage.InventoryLock
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.CheckedAtomicState
import com.fentanest.app_file_storage.HeldStateLock

/** One typed writer for every engine. Does not accept print/exception/HTTP text. */
class NativeWorkLogStore(
    private val root: File,
    private val codes: JSONObject,
    private val now: () -> Long = System::currentTimeMillis,
    private val maxBytes: Long = 20L*1024*1024,
    private val installId:String?=null,
    private val fault:(String)->Unit={}, // deterministic IO crash points for file-backed tests
    context:Context,
    private val scheduleTransferForTest:((()->Unit,Long,java.util.concurrent.TimeUnit)->Unit)?=null,
) {
    private val app=context.applicationContext
    init {require(root.canonicalFile==File(app.noBackupFilesDir,"work_logs").canonicalFile)}
    private var stateStorage:CheckedAtomicState?=null
    private var writerProof:HeldStateLock?=null
    private fun logFile(name:String)=NativeStorage.workLogFile(app,name,checkNotNull(writerProof),fault)
    private fun parseState(bytes: ByteArray): JSONObject {
        val state = ControlRecoveryJson.objectFrom(bytes, bytes.size)
        val version = if (state.has("format_version")) workLogSequence(state, "format_version") else 1L
        require(version in 1L..2L) { "work_log_schema_unsupported" }
        WorkLogCleanupProvenance.validateState(codes, state)
        return state
    }
    private fun validateState(bytes: ByteArray) { parseState(bytes) }
    private val mutex = InventoryLock.WORK_LOG
    private var recovered=false
    private data class Transfer(val id:String,val descriptor:NativeFileLocks.Handle)
    private val transfers=mutableMapOf<String,Transfer>()
    private val leaseTimer=java.util.concurrent.Executors.newSingleThreadScheduledExecutor()
    private val uuid=Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
    companion object {
        @Volatile private var instance: NativeWorkLogStore?=null
        fun detached(engine:String) { instance?.interruptEngine(engine) }
        fun get(context: Context): NativeWorkLogStore = instance ?: synchronized(this) {
            instance ?: NativeWorkLogStore(File(context.noBackupFilesDir,"work_logs"),
                JSONObject(context.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() }),installId=NativeInstallation.id(context),context=context)
                .also { instance=it }
        }
    }
    private fun <T> locked(block:(JSONObject)->T):T=synchronized(mutex) {
        NativeStorage.workLogDirectory(app)
        NativeFileLocks.acquire(root,"writer.lock").use { descriptor ->
            val held=descriptor.stateProof()
            val backup=File(root,"state.json.bak").exists()
            val file=NativeStorage.checkedState(app,File(root,"state.json").path,held)
            stateStorage=file;writerProof=held
            try {
            var loaded: JSONObject? = null
            file.read { loaded = parseState(it) }
            val state=loaded ?: JSONObject().put("format_version",2).put("install_id",installId?:UUID.randomUUID().toString())
                    .put("store_generation",UUID.randomUUID().toString()).put("execution_high_water",0)
                    .put("streams",JSONObject()).put("current",JSONObject()).put("active",JSONObject())
            // Complete a committed deletion before scan can truncate a replacement
            // or a recovered active execution can append to the same day.
            if (state.has(WorkLogCleanupProvenance.PENDING)) finishCleanup(state, resuming = true)
            if(state.optInt("format_version",1)==1) migrate(state)
            // Repair is also necessary after an IO error in this live process. It must
            // not interrupt the other engines' surviving executions (Astra R1).
            if(!recovered||backup||state.has("pending_append")) {
                scan(state)
                repairAppend(state)
                save(state)
            }
            cleanup(state)
            if(!recovered) {
                for(id in state.getJSONObject("active").keys().asSequence().toList())
                    terminal(state,id,"interrupted",JSONObject().put("failed",1))
                recovered=true
            }
            block(state)
            } finally {stateStorage=null;writerProof=null}
        }
    }
    private fun save(state:JSONObject) {
        fault("save_before")
        NativeStorage.commitState(checkNotNull(stateStorage),state.toString().toByteArray(Charsets.UTF_8),::validateState)
        fault("save_after")
    }
    private fun days()=root.listFiles { f->Regex("^\\d{4}-\\d{2}-\\d{2}\\.jsonl$").matches(f.name) }?.sortedBy { it.name } ?: emptyList()
    private fun day(time:Long)=SimpleDateFormat("yyyy-MM-dd",Locale.US).format(Date(time))
    private fun utc(time:Long)=SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",Locale.US).apply {timeZone=TimeZone.getTimeZone("UTC")}.format(Date(time))
    private fun rows(file:File):List<JSONObject> = file.useLines { lines->lines.filter { it.isNotEmpty() }.map { JSONObject(it) }.toList() }
    private val batchFields=setOf("contract_version","kind","owner_user_id","install_id","stream_epoch","batch_id","expected_ack_seq","rows","gaps")
    private val safeMax=9007199254740991L
    private fun integer(value:Any,min:Long=0):Long {
        require(value is Int||value is Long)
        return (value as Number).toLong().also {require(it in min..safeMax)}
    }
    private fun executionNumber(state:JSONObject,id:String):Long {
        val prefix=state.getString("store_generation")+":"
        require(id.startsWith(prefix))
        val tail=id.removePrefix(prefix)
        require(Regex("^[1-9][0-9]*$").matches(tail))
        return tail.toLong().also {require(it in 1..safeMax)}
    }
    private fun same(a:Any?,b:Any?):Boolean = when {
        a is JSONObject && b is JSONObject -> a.keys().asSequence().toSet()==b.keys().asSequence().toSet() && a.keys().asSequence().all {same(a.get(it),b.get(it))}
        a is JSONArray && b is JSONArray -> a.length()==b.length() && (0 until a.length()).all {same(a.get(it),b.get(it))}
        a is Number && b is Number -> a.toString()==b.toString()
        else -> a==b
    }
    /** Validated projection: local wrapper fields never escape through read/export/batch. */
    private fun wire(row: JSONObject): JSONObject {
        validateWorkLogRow(codes, row)
        return JSONObject().also { out -> workLogRowFields.forEach { out.put(it, row.get(it)) } }
    }
    private fun validateRecord(state: JSONObject, record: JSONObject) =
        validateStoredWorkLogRecord(codes, state, record)

    private fun matching(scope:JSONObject,record:JSONObject):Boolean {
        require(scope.getString("owner")==record.getString("owner")&&scope.getString("login_epoch")==record.getString("login_epoch")&&scope.getString("wire_run_id")==record.getJSONObject("row").getString("run_id"))
        require(same(scope.get("start_seq"),record.get("start_seq"))&&same(scope.get("start_stream_epoch"),record.get("start_stream_epoch")))
        return true
    }
    private fun scan(state:JSONObject) {
        val seen=mutableSetOf<String>()
        val files = days()
        val retained = retainedDays()
        val overCap = files.sumOf { it.length() } > maxBytes
        for(file in files) {
            val log = logFile(file.name)
            val (length, boundary) = log.completeLineBoundary()
            if (boundary < length) {
                // Keep legacy live-tail repair. A deletion candidate must keep
                // any unexplained tail; only a known torn append can be repaired.
                if (file.name.substring(0, 10) !in retained || overCap) {
                    require(isPreparedTail(state, file, length, boundary)) { "work_log_cleanup_partial_line" }
                }
                log.truncate(length, boundary)
            }
            for(record in rows(file)) {
                validateRecord(state,record)
                val row=record.getJSONObject("row");val epoch=record.getString("stream_epoch");val seq=row.getLong("seq")
                check(seen.add("$epoch:$seq")) {"work_log_sequence_duplicate"}
                val stream=state.getJSONObject("streams").getJSONObject(epoch)
                stream.put("last_seq",maxOf(integer(stream.get("last_seq")),seq))
                if(record.optInt("record_version",1)==2) {
                    val id=record.getString("execution_id")
                    state.put("execution_high_water",maxOf(integer(state.get("execution_high_water")),executionNumber(state,id)))
                    val scope=state.getJSONObject("active").optJSONObject(id)
                    if(record.getBoolean("terminal")&&scope!=null&&matching(scope,record))state.getJSONObject("active").remove(id)
                }
            }
        }
        // Every unACKed reserved seq must be backed by a row, gap or the
        // single write-ahead record. Do not invent gaps on corruption.
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch)
            val rows = seen.filter { it.startsWith("$epoch:") }.map { it.substringAfter(':').toLong() }
            val pending = state.optJSONObject("pending_append")?.getJSONObject("record")
                ?.takeIf { it.getString("stream_epoch") == epoch }
                ?.getJSONObject("row")?.let { integer(it.get("seq"), 1) }
            validateWorkLogCoverage(stream, rows, pending)
        }
    }
    private fun isPreparedTail(state: JSONObject, file: File, length: Long, boundary: Long): Boolean {
        val pending = state.optJSONObject("pending_append") ?: return false
        if (file.name != pending.getString("date") + ".jsonl") return false
        val record = pending.getJSONObject("record")
        validateRecord(state, record)
        val prepared = (record.toString() + "\n").toByteArray(Charsets.UTF_8)
        val tailSize = length - boundary
        if (tailSize >= prepared.size) return false
        return java.io.RandomAccessFile(file, "r").use { input ->
            input.seek(boundary)
            (0 until tailSize.toInt()).all { input.readByte() == prepared[it] }
        }
    }
    private fun migrate(state:JSONObject) {
        scan(state) // Never run v1's terminal-by-run_id active deletion.
        val old=state.getJSONObject("active");val active=JSONObject()
        val generation=UUID.randomUUID().toString();var high=0L
        for(id in old.keys().asSequence().toList().sorted()) {
            require(uuid.matches(id))
            val scope=JSONObject(old.getJSONObject(id).toString())
            validate(scope.getString("owner"),scope.getString("login_epoch"),id,scope.getString("category"),scope.getString("stage"),"interrupted",JSONObject().put("failed",1),0,scope.getString("app_version"))
            scope.put("wire_run_id",id).put("correlation_run_id",JSONObject.NULL).put("correlation_kind","legacy_unknown")
                .put("start_seq",JSONObject.NULL).put("start_stream_epoch",JSONObject.NULL)
            active.put("$generation:${++high}",scope)
        }
        state.put("format_version",2).put("store_generation",generation).put("execution_high_water",high).put("active",active)
        save(state)
        fault("migrated")
    }
    private fun repairAppend(state:JSONObject,fresh:Boolean=false) {
        val pending=state.optJSONObject("pending_append") ?: return
        val record=pending.getJSONObject("record");validateRecord(state,record)
        val preparedId=record.getString("execution_id")
        state.put("execution_high_water",maxOf(integer(state.get("execution_high_water")),executionNumber(state,preparedId)))
        val date=pending.getString("date");require(Regex("^\\d{4}-\\d{2}-\\d{2}$").matches(date))
        val file=File(root,"$date.jsonl")
        // The live writer has just reserved a new seq. Only repair/replay needs
        // the history search; ordinary appends must not reread 20 MiB each time.
        val existing=if(fresh)emptyList() else days().flatMap {rows(it)}.filter {it.getString("stream_epoch")==record.getString("stream_epoch")&&it.getJSONObject("row").getLong("seq")==record.getJSONObject("row").getLong("seq")}
        check(existing.size<=1)
        if(existing.isNotEmpty()) {
            check(same(existing.single(),record)) {"work_log_append_conflict"}
            check(file.exists()&&rows(file).any {same(it,record)})
            // The previous call may have failed after write but before fsync.
            logFile(file.name).sync()
        }
        else {
            val bytes=(record.toString()+"\n").toByteArray(Charsets.UTF_8)
            logFile(file.name).append(file.length(),bytes)
        }
        val id=record.getString("execution_id")
        if(record.getBoolean("terminal"))state.getJSONObject("active").remove(id)
        else state.getJSONObject("active").put(id,pending.getJSONObject("scope"))
        state.remove("pending_append");save(state);fault("committed")
    }
    private fun stream(state:JSONObject,owner:String):Pair<String,JSONObject> {
        val current=state.getJSONObject("current")
        if(!current.has(owner)) {
            val epoch=UUID.randomUUID().toString()
            current.put(owner,epoch)
            state.getJSONObject("streams").put(epoch,JSONObject().put("owner",owner).put("last_seq",0).put("ack_seq",0).put("gaps",JSONArray()))
            save(state)
        }
        val epoch=current.getString(owner)
        return epoch to state.getJSONObject("streams").getJSONObject(epoch)
    }
    private fun validate(owner: String, loginEpoch: String, run: String, category: String, stage: String, result: String, counts: JSONObject, duration: Long, version: String) =
        validateWorkLogFields(codes, owner, loginEpoch, run, category, stage, result, counts, duration, version)

    private fun append(state:JSONObject,id:String,scope:JSONObject,result:String,counts:JSONObject,duration:Long,terminal:Boolean):JSONObject {
        validate(scope.getString("owner"),scope.getString("login_epoch"),scope.getString("wire_run_id"),scope.getString("category"),scope.getString("stage"),result,counts,duration,scope.getString("app_version"))
        val (epoch,stream)=stream(state,scope.getString("owner"));val seq=integer(stream.get("last_seq"))+1
        check(seq in 1..safeMax)
        val row=JSONObject().put("seq",seq).put("occurred_at_client",utc(now())).put("run_id",scope.getString("wire_run_id"))
            .put("category",scope.getString("category")).put("stage",scope.getString("stage")).put("result_code",result)
            .put("counts",counts).put("duration_ms",duration).put("app_version",scope.getString("app_version"))
        wire(row)
        val record=JSONObject().put("owner",scope.getString("owner")).put("login_epoch",scope.getString("login_epoch"))
            .put("install_id",state.getString("install_id")).put("stream_epoch",epoch).put("row",row).put("terminal",terminal)
            .put("record_version",2).put("execution_id",id).put("start_stream_epoch",scope.get("start_stream_epoch")).put("start_seq",scope.get("start_seq"))
            .put("correlation_run_id",scope.get("correlation_run_id")).put("correlation_kind",scope.get("correlation_kind"))
        stream.put("last_seq",seq)
        state.put("pending_append",JSONObject().put("record",record).put("date",day(now())).put("scope",scope))
        save(state);fault("prepared");repairAppend(state,fresh=true)
        cleanup(state) // enforce the cap before returning, not on the next call
        return record
    }
    fun begin(owner:String?,loginEpoch:String,correlationRunId:String?,category:String,stage:String,version:String,engine:String="native"):Map<String,Any?> = locked {state->
        val bound=owner ?: "unbound";val wireId=correlationRunId ?: UUID.randomUUID().toString()
        validate(bound,loginEpoch,wireId,category,stage,"started",JSONObject().put("attempted",0),0,version)
        if(correlationRunId!=null)require(bound!="unbound"&&loginEpoch!="unbound")
        val (epoch,stream)=stream(state,bound)
        val no=integer(state.get("execution_high_water"))+1;check(no in 1..safeMax)
        val id="${state.getString("store_generation")}:$no"
        check(!state.getJSONObject("active").has(id))
        val scope=JSONObject().put("owner",bound).put("login_epoch",loginEpoch).put("category",category).put("stage",stage)
            .put("started_ms",now()).put("app_version",version).put("engine",engine).put("wire_run_id",wireId)
            .put("correlation_run_id",correlationRunId ?: JSONObject.NULL).put("correlation_kind",if(correlationRunId==null)"unbound" else "keyed")
            .put("start_stream_epoch",epoch).put("start_seq",stream.getLong("last_seq")+1)
        state.put("execution_high_water",no);state.getJSONObject("active").put(id,scope)
        val record=append(state,id,scope,"started",JSONObject().put("attempted",0),0,false)
        mapOf("execution_id" to id,"wire_run_id" to wireId,"correlation_run_id" to correlationRunId,"stream_epoch" to record.getString("stream_epoch"),"start_seq" to record.getJSONObject("row").getLong("seq"))
    }
    private fun terminal(state:JSONObject,id:String,result:String,counts:JSONObject) {
        executionNumber(state,id)
        val scope=state.getJSONObject("active").optJSONObject(id) ?: error("work_log_run_missing")
        append(state,id,scope,result,counts,maxOf(0,now()-scope.getLong("started_ms")),true)
    }
    fun finish(executionId:String,result:String,counts:JSONObject):Unit = locked {state->terminal(state,executionId,result,counts)}
    fun interruptEngine(engine:String):Unit = locked {state->
        for(id in state.getJSONObject("active").keys().asSequence().toList())
            if(state.getJSONObject("active").getJSONObject(id).optString("engine")==engine)
                terminal(state,id,"interrupted",JSONObject().put("failed",1))
    }
    private fun addGap(stream:JSONObject,seq:Long,reason:String="retention") {
        if(seq<=stream.getLong("ack_seq"))return
        val old=stream.getJSONArray("gaps")
        val ranges=(0 until old.length()).map {old.getJSONObject(it)}.toMutableList()
        if(ranges.any {seq in it.getLong("from_seq")..it.getLong("to_seq")})return
        ranges.add(JSONObject().put("from_seq",seq).put("to_seq",seq).put("reason",reason));ranges.sortBy {it.getLong("from_seq")}
        val merged=mutableListOf<JSONObject>()
        for(range in ranges) {
            val last=merged.lastOrNull()
            if(last!=null&&last.getString("reason")==range.getString("reason")&&range.getLong("from_seq")==last.getLong("to_seq")+1&&range.getLong("to_seq")-last.getLong("from_seq")<100000)last.put("to_seq",range.getLong("to_seq"))
            else merged.add(JSONObject(range.toString()))
        }
        stream.put("gaps",JSONArray(merged))
    }
    private fun trimGaps(stream:JSONObject,ack:Long) {
        val remaining=JSONArray();val old=stream.getJSONArray("gaps")
        for(i in 0 until old.length()) {val gap=old.getJSONObject(i);if(gap.getLong("to_seq")>ack)remaining.put(JSONObject(gap.toString()).put("from_seq",maxOf(ack+1,gap.getLong("from_seq"))))}
        stream.put("gaps",remaining)
    }
    private fun pendingEnd(batch:JSONObject):Long {
        val rows=batch.getJSONArray("rows");val gaps=batch.getJSONArray("gaps")
        return maxOf(batch.getLong("expected_ack_seq"),(0 until rows.length()).maxOfOrNull {rows.getJSONObject(it).getLong("seq")}?:0,(0 until gaps.length()).maxOfOrNull {gaps.getJSONObject(it).getLong("to_seq")}?:0)
    }
    private fun retainedDays(): ClosedRange<String> {
        val time = now()
        val cutoff = Calendar.getInstance().apply { timeInMillis = time; add(Calendar.DAY_OF_YEAR, -13) }
        return day(cutoff.timeInMillis)..day(time)
    }

    private fun cleanupBytes(file: File): ByteArray {
        logFile(file.name) // Validate the private path and writer lock before opening it.
        require(file.isFile) { "work_log_cleanup_file_required" }
        fault("cleanup_read")
        return file.readBytes()
    }

    private fun cleanup(state: JSONObject) {
        val retained = retainedDays()
        val files = days()
        var size = files.sumOf { it.length() }
        for (file in files) {
            if (file.name.substring(0, 10) in retained && size <= maxBytes) continue
            val bytes = cleanupBytes(file)
            val rows = WorkLogCleanupProvenance.readRows(codes, state, bytes)
            val identity = WorkLogCleanupProvenance.identity(state, file.name, bytes)
            val receipt = WorkLogCleanupProvenance.newReceipt(state, identity, rows)
            val streams = state.getJSONObject("streams")
            for (row in rows) {
                val stream = streams.getJSONObject(row.epoch)
                val pending = stream.optJSONObject("pending")
                if (pending != null && (0 until pending.getJSONArray("rows").length()).any {
                        pending.getJSONArray("rows").getJSONObject(it).getLong("seq") == row.seq
                    }) {
                    stream.put("probe", obj("batch_id" to pending.getString("batch_id"),
                        "max_seq" to pendingEnd(pending), "expected_ack_seq" to pending.getLong("expected_ack_seq")))
                    stream.remove("pending")
                }
                addGap(stream, row.seq)
            }
            WorkLogCleanupProvenance.markPending(state, identity, receipt)
            save(state)
            finishCleanup(state, resuming = false)
            size -= bytes.size
        }
    }

    private fun finishCleanup(state: JSONObject, resuming: Boolean) {
        val pending = state.getJSONObject(WorkLogCleanupProvenance.PENDING)
        val file = File(root, pending.getString("file_name"))
        val proof = checkNotNull(writerProof)
        // A previous rename may have succeeded without a successful directory
        // fsync. Establish durability on retry before removing any bytes.
        if (resuming) NativeStorage.syncWorkLogDirectory(app, proof)
        logFile(file.name) // Reject links, including a dangling replacement.
        if (file.exists()) {
            if (resuming) WorkLogCleanupProvenance.verifyPendingFile(codes, state, pending, cleanupBytes(file))
            fault("cleanup_before_unlink")
            NativeStorage.removeWorkLogFile(app, file.name, proof)
            fault("cleanup_after_unlink")
        } else {
            check(resuming) { "work_log_cleanup_file_missing" }
            // The sync above also makes an already completed unlink durable.
        }
        state.remove(WorkLogCleanupProvenance.PENDING)
        save(state)
    }
    fun dates(owner:String):List<String> = locked { _->
        require(uuid.matches(owner))
        days().filter {file->file.useLines {lines->lines.any {JSONObject(it).getString("owner")==owner}}}.map {it.name.substring(0,10)}.reversed()
    }
    fun read(owner:String,date:String,category:String?,offset:Int=0,limit:Int=200):List<String> = locked { _->
        require(uuid.matches(owner)&&Regex("^\\d{4}-\\d{2}-\\d{2}$").matches(date))
        require(category==null||codes.getJSONObject("categories").has(category))
        val file=File(root,"$date.jsonl")
        require(offset>=0&&limit in 1..500)
        if(!file.exists())emptyList() else file.useLines {lines->lines.map {JSONObject(it)}.filter {it.getString("owner")==owner&&(category==null||it.getJSONObject("row").getString("category")==category)}.drop(offset).take(limit).map {wire(it.getJSONObject("row")).toString()}.toList()}
    }
    /** One immutable in-flight batch per stream. Owner is checked again at send/ACK. */
    fun nextBatch(owner:String):String? = locked {state->
        require(uuid.matches(owner))
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch)
            if(stream.getString("owner")!=owner||stream.optBoolean("blocked")||stream.has("probe"))continue
            if(stream.has("pending")) {
                val pending=stream.getJSONObject("pending")
                require(pending.keys().asSequence().toSet()==batchFields)
                for(i in 0 until pending.getJSONArray("rows").length())wire(pending.getJSONArray("rows").getJSONObject(i))
                require(pending.toString().toByteArray(Charsets.UTF_8).size<=16384)
                return@locked pending.toString()
            }
            val ack=stream.getLong("ack_seq")
            if(ack>=stream.getLong("last_seq"))continue
            val earliest=java.util.PriorityQueue<JSONObject>(compareByDescending {it.getLong("seq")})
            for(file in days())file.forEachLine {line->
                val record=JSONObject(line)
                if(record.getString("owner")==owner&&record.getString("stream_epoch")==epoch) {
                    val row=wire(record.getJSONObject("row"))
                    val skipped=stream.getJSONArray("gaps")
                    if(row.getLong("seq")>ack&&(0 until skipped.length()).none {val gap=skipped.getJSONObject(it);row.getLong("seq") in gap.getLong("from_seq")..gap.getLong("to_seq")}) {earliest.add(row);if(earliest.size>32)earliest.poll()}
                }
            }
            val available=earliest.associateBy {it.getLong("seq")}
            val gaps=(0 until stream.getJSONArray("gaps").length()).map {stream.getJSONArray("gaps").getJSONObject(it)}.associateBy {it.getLong("from_seq")}
            val batch=JSONObject().put("contract_version",1).put("kind","work_log").put("owner_user_id",owner).put("install_id",state.getString("install_id")).put("stream_epoch",epoch).put("batch_id",UUID.randomUUID().toString()).put("expected_ack_seq",ack).put("rows",JSONArray()).put("gaps",JSONArray())
            var next=ack+1
            while(next<=stream.getLong("last_seq")&&batch.getJSONArray("rows").length()<stream.optInt("row_limit",32)&&batch.getJSONArray("gaps").length()<stream.optInt("gap_limit",32)) {
                val row=available[next];val gap=gaps[next]
                check(row!=null||gap!=null) {"work_log_sequence_gap"}
                val target=if(row!=null)batch.getJSONArray("rows") else batch.getJSONArray("gaps")
                target.put(row?:gap)
                if(batch.toString().toByteArray().size>16384){target.remove(target.length()-1);break}
                next=if(row!=null)next+1 else gap!!.getLong("to_seq")+1
            }
            check(batch.getJSONArray("rows").length()+batch.getJSONArray("gaps").length()>0)
            stream.put("pending",batch);save(state)
            return@locked batch.toString()
        }
        null
    }
    fun acknowledge(owner:String,ack:JSONObject):Unit = locked {state->
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch)
            val batch=stream.optJSONObject("pending") ?: continue
            if(stream.getString("owner")!=owner||batch.getString("batch_id")!=ack.optString("batch_id"))continue
            val rows=batch.getJSONArray("rows");val gaps=batch.getJSONArray("gaps")
            val last=maxOf(batch.getLong("expected_ack_seq"),(0 until rows.length()).maxOfOrNull {rows.getJSONObject(it).getLong("seq")}?:0,(0 until gaps.length()).maxOfOrNull {gaps.getJSONObject(it).getLong("to_seq")}?:0)
            val lost=(0 until gaps.length()).sumOf {gaps.getJSONObject(it).getLong("to_seq")-gaps.getJSONObject(it).getLong("from_seq")+1}
            fun exact(key:String):Long {val value=ack.get(key);require(value is Int||value is Long);return (value as Number).toLong()}
            require(exact("contract_version")==1L&&ack.optString("kind")=="work_log"&&exact("ack_seq")==last&&exact("received_count")==rows.length().toLong()&&exact("lost_count")==lost)
            stream.put("ack_seq",last);stream.remove("pending")
            trimGaps(stream,last)
            save(state);return@locked
        }
        error("work_log_ack_mismatch")
    }
    fun metadata(owner:String):Map<String,Any> = locked {state->
        require(uuid.matches(owner))
        mapOf("install_id" to state.getString("install_id"),"pending_streams" to state.getJSONObject("streams").keys().asSequence().count {val stream=state.getJSONObject("streams").getJSONObject(it);stream.getString("owner")==owner&&stream.getLong("last_seq")>stream.getLong("ack_seq")})
    }
    fun claimTransfer(owner:String,id:String):Boolean = synchronized(mutex) {
        require(uuid.matches(owner)&&uuid.matches(id));NativeStorage.workLogDirectory(app)
        if(transfers.containsKey(owner))return@synchronized transfers[owner]!!.id==id&&transfers[owner]!!.descriptor.valid()
        val descriptor=NativeFileLocks.tryAcquire(root,"send-$owner.lock")?:return@synchronized false
        transfers[owner]=Transfer(id,descriptor)
        val expiry={releaseTransfer(owner,id)}
        if(scheduleTransferForTest!=null)scheduleTransferForTest.invoke(expiry,90,java.util.concurrent.TimeUnit.SECONDS)
        else leaseTimer.schedule(expiry,90,java.util.concurrent.TimeUnit.SECONDS)
        true
    }
    fun releaseTransfer(owner:String,id:String):Unit = synchronized(mutex) {
        val transfer=transfers[owner]
        if(transfer?.id==id){transfers.remove(owner);transfer.descriptor.close()}
    }
    fun ownsTransfer(owner:String,id:String):Boolean = synchronized(mutex) {transfers[owner]?.id==id}
    fun requestProbe(owner:String):Unit = locked {state->
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch);val batch=stream.optJSONObject("pending")?:continue
            if(stream.getString("owner")!=owner)continue
            stream.put("probe",JSONObject().put("batch_id",batch.getString("batch_id")).put("max_seq",pendingEnd(batch)).put("expected_ack_seq",batch.getLong("expected_ack_seq")))
            stream.remove("pending");save(state);return@locked
        }
    }
    fun rejectPending(owner:String,code:String,index:Int?):Unit = locked {state->
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch);val batch=stream.optJSONObject("pending")?:continue
            if(stream.getString("owner")!=owner)continue
            val rows=batch.getJSONArray("rows");val gaps=batch.getJSONArray("gaps")
            when {
                code=="body_too_large"&&rows.length()>1 -> stream.put("row_limit",maxOf(1,rows.length()/2))
                code=="body_too_large"&&gaps.length()>1 -> stream.put("gap_limit",maxOf(1,gaps.length()/2))
                code=="body_too_large"&&rows.length()==1 -> addGap(stream,rows.getJSONObject(0).getLong("seq"),"oversize")
                code=="invalid_row"&&index!=null&&index in 0 until rows.length() -> addGap(stream,rows.getJSONObject(index).getLong("seq"),"schema_invalid")
                else -> {stream.put("blocked",true).put("blocked_reason",if(code=="batch_conflict")"stream_conflict" else "invalid_payload");if(code=="batch_conflict"&&state.getJSONObject("current").optString(owner)==epoch)state.getJSONObject("current").remove(owner);save(state);return@locked}
            }
            stream.remove("pending");save(state);return@locked
        }
    }
    fun pendingProbe(owner:String):String? = locked {state->
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch)
            if(stream.getString("owner")==owner&&stream.has("probe")&&!stream.optBoolean("blocked"))return@locked JSONObject(stream.getJSONObject("probe").toString()).put("install_id",state.getString("install_id")).put("stream_epoch",epoch).toString()
        }
        null
    }
    fun resolveProbe(owner:String,epoch:String,serverAck:Long?,exists:Boolean):String = locked {state->
        val stream=state.getJSONObject("streams").getJSONObject(epoch)
        require(stream.getString("owner")==owner&&stream.has("probe"))
        if(!exists||serverAck==null||serverAck>stream.getLong("last_seq")||serverAck<stream.getLong("ack_seq")) {
            stream.put("blocked",true).put("blocked_reason","stream_conflict")
            if(state.getJSONObject("current").optString(owner)==epoch)state.getJSONObject("current").remove(owner)
            save(state);return@locked "stream_conflict"
        }
        stream.put("ack_seq",serverAck);trimGaps(stream,serverAck);stream.remove("probe");save(state)
        "resolved"
    }
    fun export(owner:String,date:String,category:String?,directory:File):String = locked { _->
        require(uuid.matches(owner)&&Regex("^\\d{4}-\\d{2}-\\d{2}$").matches(date))
        require(category==null||codes.getJSONObject("categories").has(category))
        val name="work-log-$date-${UUID.randomUUID()}.jsonl"
        val file=File(root,"$date.jsonl")
        val copy=if(file.exists()) file.useLines { lines ->
            val chunks=lines.map {line ->
                val record=JSONObject(line);val row=wire(record.getJSONObject("row"))
                if(record.getString("owner")==owner&&(category==null||row.getString("category")==category))
                    (row.toString()+"\n").toByteArray(Charsets.UTF_8) else null
            }.filterNotNull()
            NativeStorage.exportWorkLog(app,directory,name,chunks)
        } else NativeStorage.exportWorkLog(app,directory,name,emptySequence())
        copy.path
    }

}

internal val workLogUuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
internal val workLogAppVersion = Regex("""[0-9]+[.][0-9]+[.][0-9]+(?:[+][0-9]+)?""")
private val workLogRowFields = setOf("seq", "occurred_at_client", "run_id", "category", "stage", "result_code", "counts", "duration_ms", "app_version")

private fun validateWorkLogFields(codes: JSONObject, owner: String, loginEpoch: String, run: String, category: String, stage: String, result: String, counts: JSONObject, duration: Long, version: String) {
    require(owner == "unbound" || workLogUuid.matches(owner))
    require(loginEpoch == "unbound" || Regex("[0-9a-f]{64}").matches(loginEpoch))
    require(workLogUuid.matches(run) && codes.getJSONObject("categories").has(category) &&
        codes.getJSONObject("stages").has(stage) && codes.getJSONObject("result_codes").has(result))
    require(duration in 0..9007199254740991L && workLogAppVersion.matches(version) && version.length <= 32)
    require(counts.length() in 1..4)
    for (key in counts.keys()) {
        require(key in setOf("attempted", "succeeded", "waiting", "failed"))
        workLogSequence(counts, key)
    }
}

private fun validateWorkLogRow(codes: JSONObject, row: JSONObject) {
    require(row.keys().asSequence().toSet() == workLogRowFields)
    require(workLogSequence(row, "seq") > 0)
    require(Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:[.][0-9]{1,6})?Z""").matches(row.getString("occurred_at_client")))
    validateWorkLogFields(codes, "unbound", "unbound", row.getString("run_id"), row.getString("category"),
        row.getString("stage"), row.getString("result_code"), row.getJSONObject("counts"),
        workLogSequence(row, "duration_ms"), row.getString("app_version"))
    require(row.toString().toByteArray(Charsets.UTF_8).size <= 1024)
}

internal fun validateStoredWorkLogRecord(codes: JSONObject, state: JSONObject, record: JSONObject) {
    val row = record.getJSONObject("row")
    validateWorkLogRow(codes, row)
    val owner = record.getString("owner")
    val loginEpoch = record.getString("login_epoch")
    require(owner == "unbound" || workLogUuid.matches(owner))
    require(loginEpoch == "unbound" || Regex("[0-9a-f]{64}").matches(loginEpoch))
    require(record.get("terminal") is Boolean)
    require(record.getString("install_id") == state.getString("install_id"))
    val stream = state.getJSONObject("streams").getJSONObject(record.getString("stream_epoch"))
    require(stream.getString("owner") == owner)
    when (if (record.has("record_version")) workLogSequence(record, "record_version") else 1L) {
        1L -> require(!record.has("execution_id"))
        2L -> {
            val prefix = state.getString("store_generation") + ":"
            val id = record.getString("execution_id")
            require(id.startsWith(prefix) && Regex("[1-9][0-9]*").matches(id.removePrefix(prefix)))
            require(id.removePrefix(prefix).toLong() in 1..9007199254740991L)
            val correlation = record.opt("correlation_run_id")
            when (record.getString("correlation_kind")) {
                "keyed" -> require(correlation is String && workLogUuid.matches(correlation) &&
                    correlation == row.getString("run_id") && owner != "unbound" && loginEpoch != "unbound")
                "unbound", "legacy_unknown" -> require(correlation == JSONObject.NULL)
                else -> throw IllegalArgumentException("work_log_correlation_invalid")
            }
            if (record.isNull("start_seq") || record.isNull("start_stream_epoch")) {
                require(record.getString("correlation_kind") == "legacy_unknown" &&
                    record.isNull("start_seq") && record.isNull("start_stream_epoch"))
            } else {
                require(workLogUuid.matches(record.getString("start_stream_epoch")))
                require(workLogSequence(record, "start_seq") > 0)
            }
        }
        else -> throw IllegalArgumentException("work_log_record_unsupported")
    }
}

/** Validates one writer stream without trimming, filling, or updating it. */
internal fun workLogGaps(stream: JSONObject): List<LongRange> {
    val ack = workLogSequence(stream, "ack_seq")
    val last = workLogSequence(stream, "last_seq")
    require(ack <= last)
    val gaps = stream.getJSONArray("gaps")
    var previous = ack
    return (0 until gaps.length()).map { index ->
        val gap = gaps.getJSONObject(index)
        require(gap.keys().asSequence().toSet() == setOf("from_seq", "to_seq", "reason"))
        val from = workLogSequence(gap, "from_seq")
        val to = workLogSequence(gap, "to_seq")
        require(from > previous && from <= to && to <= last && to - from < 100000)
        require(gap.get("reason") in setOf("retention", "oversize", "schema_invalid"))
        previous = to
        from..to
    }
}

internal fun workLogSequence(row: JSONObject, key: String): Long {
    val n = row.get(key)
    require(n is Int || n is Long)
    return (n as Number).toLong().also { require(it in 0..9007199254740991L) }
}

internal fun validateWorkLogCoverage(stream: JSONObject, rows: List<Long>, pending: Long?) {
    val ack = workLogSequence(stream, "ack_seq")
    val last = workLogSequence(stream, "last_seq")
    val gaps = workLogGaps(stream)
    require(rows.size == rows.toSet().size)
    val ranges = gaps + (rows + listOfNotNull(pending)).map {
        require(it in 1..last)
        it..it
    }
    var covered = ack
    for (range in ranges.sortedBy { it.first }) {
        if (range.last <= covered) continue
        require(range.first <= covered + 1) { "work_log_sequence_gap" }
        covered = range.last
    }
    require(covered == last) { "work_log_sequence_gap" }
}

/** Read-only validation for batch state already reserved by the writer. */
internal fun validatePendingWorkLogState(codes: JSONObject, state: JSONObject, epoch: String, stream: JSONObject) {
    val owner = stream.getString("owner")
    require(owner == "unbound" || workLogUuid.matches(owner))
    val ack = workLogSequence(stream, "ack_seq")
    val last = workLogSequence(stream, "last_seq")
    require(!(stream.has("pending") && stream.has("probe")))
    if (stream.has("pending")) {
        val pending = stream.getJSONObject("pending")
        require(pending.keys().asSequence().toSet() ==
            setOf("contract_version", "kind", "owner_user_id", "install_id", "stream_epoch", "batch_id", "expected_ack_seq", "rows", "gaps"))
        require(workLogSequence(pending, "contract_version") == 1L && pending.getString("kind") == "work_log")
        require(workLogUuid.matches(owner) && pending.getString("owner_user_id") == owner)
        require(pending.getString("install_id") == state.getString("install_id") && pending.getString("stream_epoch") == epoch)
        require(workLogUuid.matches(pending.getString("batch_id")) && workLogSequence(pending, "expected_ack_seq") == ack)
        require(pending.toString().toByteArray(Charsets.UTF_8).size <= 16384)
        val rows = pending.getJSONArray("rows")
        val gaps = pending.getJSONArray("gaps")
        require(rows.length() <= 32 && gaps.length() <= 32 && rows.length() + gaps.length() > 0)
        val sequences = (0 until rows.length()).map {
            val row = rows.getJSONObject(it)
            validateWorkLogRow(codes, row)
            workLogSequence(row, "seq").also { seq -> require(seq > ack) }
        }
        val end = maxOf(sequences.maxOrNull() ?: ack, (0 until gaps.length()).maxOfOrNull {
            workLogSequence(gaps.getJSONObject(it), "to_seq")
        } ?: ack)
        require(end in (ack + 1)..last)
        val batchStream = JSONObject().put("ack_seq", ack).put("last_seq", end).put("gaps", gaps)
        validateWorkLogCoverage(batchStream, sequences, null)
    }
    if (stream.has("probe")) {
        val probe = stream.getJSONObject("probe")
        require(probe.keys().asSequence().toSet() == setOf("batch_id", "max_seq", "expected_ack_seq"))
        require(workLogUuid.matches(owner) && workLogUuid.matches(probe.getString("batch_id")))
        require(workLogSequence(probe, "expected_ack_seq") == ack && workLogSequence(probe, "max_seq") in (ack + 1)..last)
    }
}
