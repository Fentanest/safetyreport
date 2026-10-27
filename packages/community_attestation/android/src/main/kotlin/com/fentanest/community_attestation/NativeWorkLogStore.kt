package com.fentanest.community_attestation

import android.content.Context
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/** One typed writer for every engine. Does not accept print/exception/HTTP text. */
class NativeWorkLogStore(
    private val root: File,
    private val codes: JSONObject,
    private val now: () -> Long = System::currentTimeMillis,
    private val maxBytes: Long = 20L*1024*1024,
    private val installId:String?=null,
) {
    private val mutex=Any()
    private var recovered=false
    private data class Transfer(val id:String,val file:RandomAccessFile,val lock:java.nio.channels.FileLock)
    private val transfers=mutableMapOf<String,Transfer>()
    private val leaseTimer=java.util.concurrent.Executors.newSingleThreadScheduledExecutor()
    private val uuid=Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
    companion object {
        @Volatile private var instance: NativeWorkLogStore?=null
        fun detached(engine:String) { instance?.interruptEngine(engine) }
        fun get(context: Context): NativeWorkLogStore = instance ?: synchronized(this) {
            instance ?: NativeWorkLogStore(File(context.noBackupFilesDir,"work_logs"),
                JSONObject(context.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() }),installId=NativeInstallation.id(context))
                .also { instance=it }
        }
    }
    private fun <T> locked(block:(JSONObject)->T):T=synchronized(mutex) {
        root.mkdirs()
        RandomAccessFile(File(root,"writer.lock"),"rw").use { lock -> lock.channel.lock().use {
            val file=AtomicFile(File(root,"state.json"))
            val state=if(file.baseFile.exists()||File(root,"state.json.bak").exists()) JSONObject(file.openRead().bufferedReader().use { it.readText() })
                else JSONObject().put("format_version",1).put("install_id",installId?:UUID.randomUUID().toString()).put("streams",JSONObject()).put("current",JSONObject()).put("active",JSONObject())
            check(state.optInt("format_version",1)==1) {"work_log_schema_unsupported"}
            if(!recovered) { recover(state);recovered=true }
            cleanup(state)
            block(state)
        }}
    }
    private fun save(state:JSONObject) {
        val file=AtomicFile(File(root,"state.json"));val output=file.startWrite()
        try {output.write(state.toString().toByteArray(Charsets.UTF_8));file.finishWrite(output)}
        catch(e:Exception){file.failWrite(output);throw e}
    }
    private fun days()=root.listFiles { f->Regex("^\\d{4}-\\d{2}-\\d{2}\\.jsonl$").matches(f.name) }?.sortedBy { it.name } ?: emptyList()
    private fun day(time:Long)=SimpleDateFormat("yyyy-MM-dd",Locale.US).format(Date(time))
    private fun utc(time:Long)=SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",Locale.US).apply {timeZone=TimeZone.getTimeZone("UTC")}.format(Date(time))
    private fun rows(file:File):List<JSONObject> = file.useLines { lines->lines.filter { it.isNotEmpty() }.map { JSONObject(it) }.toList() }
    private fun recover(state:JSONObject) {
        // Only a trailing partial line is uncommitted. Invalid complete records fail closed.
        for(file in days()) {
            RandomAccessFile(file,"rw").use { f->
                var size=f.length()
                if(size>0) {f.seek(size-1);if(f.read()!=10){while(size>0){size--;f.seek(size);if(f.read()==10){size++;break}};f.setLength(size);f.fd.sync()}}
            }
            for(row in rows(file)) {
                val stream=state.getJSONObject("streams").optJSONObject(row.getString("stream_epoch")) ?: error("work_log_stream_missing")
                stream.put("last_seq",maxOf(stream.optLong("last_seq"),row.getJSONObject("row").getLong("seq")))
                if(row.optBoolean("terminal"))state.getJSONObject("active").remove(row.getJSONObject("row").getString("run_id"))
            }
        }
        // A new process has no surviving Dart runs. This runs once, not per engine.
        val active=state.getJSONObject("active")
        for(id in active.keys().asSequence().toList()) {
            val run=active.getJSONObject(id)
            append(state,run.getString("owner"),run.getString("login_epoch"),id,run.getString("category"),run.getString("stage"),"interrupted",JSONObject().put("failed",1),maxOf(0,now()-run.getLong("started_ms")),run.getString("app_version"),true)
            active.remove(id)
        }
        save(state)
    }
    private fun stream(state:JSONObject,owner:String):Pair<String,JSONObject> {
        val current=state.getJSONObject("current")
        if(!current.has(owner)) {
            val epoch=UUID.randomUUID().toString()
            current.put(owner,epoch)
            state.getJSONObject("streams").put(epoch,JSONObject().put("owner",owner).put("last_seq",0).put("ack_seq",0).put("gaps",JSONArray()))
            save(state) // identity exists durably before the first append
        }
        val epoch=current.getString(owner)
        return epoch to state.getJSONObject("streams").getJSONObject(epoch)
    }
    private fun validate(owner:String,loginEpoch:String,run:String,category:String,stage:String,result:String,counts:JSONObject,duration:Long,version:String) {
        require(owner=="unbound"||uuid.matches(owner))
        require(loginEpoch=="unbound"||Regex("^[0-9a-f]{64}$").matches(loginEpoch))
        require(uuid.matches(run)&&codes.getJSONObject("categories").has(category)&&codes.getJSONObject("stages").has(stage)&&codes.getJSONObject("result_codes").has(result))
        require(duration in 0..9007199254740991L&&Regex("^[0-9]+\\.[0-9]+\\.[0-9]+(?:\\+[0-9]+)?$").matches(version))
        require(counts.length() in 1..4)
        for(key in counts.keys()) {
            val v=counts.get(key)
            require(key in setOf("attempted","succeeded","waiting","failed") && (v is Int||v is Long) && (v as Number).toLong() in 0..9007199254740991L)
        }
    }
    private fun append(state:JSONObject,owner:String,loginEpoch:String,run:String,category:String,stage:String,result:String,counts:JSONObject,duration:Long,version:String,terminal:Boolean=false):JSONObject {
        validate(owner,loginEpoch,run,category,stage,result,counts,duration,version)
        val (epoch,stream)=stream(state,owner)
        val sequence=stream.getLong("last_seq")+1
        check(sequence in 1..9007199254740991L)
        val wire=JSONObject().put("seq",sequence).put("occurred_at_client",utc(now())).put("run_id",run).put("category",category).put("stage",stage).put("result_code",result).put("counts",counts).put("duration_ms",duration).put("app_version",version)
        require(wire.toString().toByteArray().size<=1024)
        val record=JSONObject().put("owner",owner).put("login_epoch",loginEpoch).put("install_id",state.getString("install_id")).put("stream_epoch",epoch).put("row",wire).put("terminal",terminal)
        FileOutputStream(File(root,"${day(now())}.jsonl"),true).use {it.write((record.toString()+"\n").toByteArray(Charsets.UTF_8));it.fd.sync()}
        stream.put("last_seq",sequence);if(terminal)state.getJSONObject("active").remove(run);save(state);cleanup(state)
        return record
    }
    fun begin(owner:String?,loginEpoch:String,run:String,category:String,stage:String,version:String,engine:String="native"):Map<String,Any> = locked { state->
        val bound=owner ?: "unbound"
        require(!state.getJSONObject("active").has(run))
        validate(bound,loginEpoch,run,category,stage,"started",JSONObject().put("attempted",0),0,version)
        state.getJSONObject("active").put(run,JSONObject().put("owner",bound).put("login_epoch",loginEpoch).put("category",category).put("stage",stage).put("started_ms",now()).put("app_version",version).put("engine",engine));save(state)
        val record=append(state,bound,loginEpoch,run,category,stage,"started",JSONObject().put("attempted",0),0,version)
        mapOf("run_id" to run,"stream_epoch" to record.getString("stream_epoch"))
    }
    fun finish(run:String,result:String,counts:JSONObject):Unit = locked {state->
        val active=state.getJSONObject("active")
        val scope=active.optJSONObject(run) ?: error("work_log_run_missing")
        append(state,scope.getString("owner"),scope.getString("login_epoch"),run,scope.getString("category"),scope.getString("stage"),result,counts,maxOf(0,now()-scope.getLong("started_ms")),scope.getString("app_version"),true)
        active.remove(run);save(state);cleanup(state)
    }
    fun interruptEngine(engine:String):Unit = locked {state->
        val active=state.getJSONObject("active")
        for(id in active.keys().asSequence().toList()) {
            val run=active.getJSONObject(id)
            if(run.optString("engine")!=engine)continue
            append(state,run.getString("owner"),run.getString("login_epoch"),id,run.getString("category"),run.getString("stage"),"interrupted",JSONObject().put("failed",1),maxOf(0,now()-run.getLong("started_ms")),run.getString("app_version"),true)
            active.remove(id)
        }
        save(state)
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
    private fun cleanup(state:JSONObject) {
        val cutoff=Calendar.getInstance().apply {timeInMillis=now();add(Calendar.DAY_OF_YEAR,-13)}.timeInMillis
        var size=days().sumOf {it.length()}
        for(file in days()) {
            if(file.name.substring(0,10) in day(cutoff)..day(now())&&size<=maxBytes)continue
            for(record in rows(file)) {
                val stream=state.getJSONObject("streams").getJSONObject(record.getString("stream_epoch"))
                val seq=record.getJSONObject("row").getLong("seq")
                val pending=stream.optJSONObject("pending")
                if(pending!=null&&(0 until pending.getJSONArray("rows").length()).any {pending.getJSONArray("rows").getJSONObject(it).getLong("seq")==seq}) {
                    stream.put("probe",JSONObject().put("batch_id",pending.getString("batch_id")).put("max_seq",pendingEnd(pending)).put("expected_ack_seq",pending.getLong("expected_ack_seq")))
                    stream.remove("pending") // no expired row payload survives in the cursor file
                }
                addGap(stream,seq)
            }
            save(state) // gap ledger is durable before bytes disappear
            val bytes=file.length();check(file.delete());size-=bytes
        }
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
        if(!file.exists())emptyList() else file.useLines {lines->lines.map {JSONObject(it)}.filter {it.getString("owner")==owner&&(category==null||it.getJSONObject("row").getString("category")==category)}.drop(offset).take(limit).map {it.getJSONObject("row").toString()}.toList()}
    }
    /** One immutable in-flight batch per stream. Owner is checked again at send/ACK. */
    fun nextBatch(owner:String):String? = locked {state->
        require(uuid.matches(owner))
        for(epoch in state.getJSONObject("streams").keys()) {
            val stream=state.getJSONObject("streams").getJSONObject(epoch)
            if(stream.getString("owner")!=owner||stream.optBoolean("blocked")||stream.has("probe"))continue
            if(stream.has("pending"))return@locked stream.getJSONObject("pending").toString()
            val ack=stream.getLong("ack_seq")
            if(ack>=stream.getLong("last_seq"))continue
            val earliest=java.util.PriorityQueue<JSONObject>(compareByDescending {it.getLong("seq")})
            for(file in days())file.forEachLine {line->
                val record=JSONObject(line)
                if(record.getString("owner")==owner&&record.getString("stream_epoch")==epoch) {
                    val row=record.getJSONObject("row")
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
        require(uuid.matches(owner)&&uuid.matches(id));root.mkdirs()
        if(transfers.containsKey(owner))return@synchronized transfers[owner]!!.id==id
        val file=RandomAccessFile(File(root,"send-$owner.lock"),"rw")
        val lock=try {file.channel.tryLock()}catch(_:java.nio.channels.OverlappingFileLockException){null}
        if(lock==null){file.close();return@synchronized false}
        transfers[owner]=Transfer(id,file,lock)
        leaseTimer.schedule({releaseTransfer(owner,id)},90,java.util.concurrent.TimeUnit.SECONDS)
        true
    }
    fun releaseTransfer(owner:String,id:String):Unit = synchronized(mutex) {
        val transfer=transfers[owner]
        if(transfer?.id==id){transfers.remove(owner);transfer.lock.release();transfer.file.close()}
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
        directory.mkdirs();val copy=File(directory,"work-log-$date-${UUID.randomUUID()}.jsonl")
        FileOutputStream(copy).use {out->
            val file=File(root,"$date.jsonl")
            if(file.exists())file.forEachLine {line->val record=JSONObject(line);val row=record.getJSONObject("row");if(record.getString("owner")==owner&&(category==null||row.getString("category")==category))out.write((row.toString()+"\n").toByteArray())}
            out.fd.sync()
        }
        copy.path
    }

}
