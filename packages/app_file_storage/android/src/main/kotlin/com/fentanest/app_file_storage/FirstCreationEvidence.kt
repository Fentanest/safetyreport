package com.fentanest.app_file_storage

import java.io.File
import java.util.UUID
import org.json.JSONObject

/** Write-free marker read. No store/acknowledge/quarantine/sync. Unknown, legacy
 * or mixed marker evidence blocks (Invalid/Ambiguous), never a silent default. */
sealed interface MarkerPeek {
    data object Absent : MarkerPeek
    data class Ok(val phase:String) : MarkerPeek
    data object Ambiguous : MarkerPeek
    data object Invalid : MarkerPeek
    data object IoFailed : MarkerPeek
}

/** Opt-in only for sequence/installation. The durable preparing witness is
 * created before the first .new. Before any rename/response it becomes the
 * permanent publish_started witness. Unknown/legacy/mixed evidence blocks.
 */
class FirstCreationEvidence internal constructor(
    private val base:File,private val role:String,private val proof:()->Unit,
    private val io:StateIo,private val verify:(File)->Unit,
) {
    private val marker=File(base.path+".creation.json")
    private val markerNew=File(marker.path+".new")
    private val markerBak=File(marker.path+".bak")
    private val orphanPrefix=base.name+".unacknowledged-"
    private fun read():JSONObject? {        proof();for(f in listOf(marker,markerNew,markerBak))verify(f)
        check(!markerNew.exists()&&!markerBak.exists()) {"creation_evidence_ambiguous"}
        if(!marker.exists())return null
        check(marker.isFile&&marker.length() in 1..4096)
        return JSONObject(marker.readText(Charsets.UTF_8)).also {m ->
            check(m.keys().asSequence().toSet()==setOf("format_version","writer","role","file","operation_id","phase"))
            check(m.getInt("format_version")==1&&m.getString("writer")=="checked-return-v1"&&m.getString("role")==role&&m.getString("file")==base.name)
            check(UUID.fromString(m.getString("operation_id")).toString()==m.getString("operation_id"))
            check(m.getString("phase") in setOf("preparing","publish_started"))
        }
    }
    private fun store(value:JSONObject) {
        proof();verify(marker);verify(markerNew)
        val bytes=value.toString().toByteArray(Charsets.UTF_8)
        io.write(markerNew,bytes);proof();io.rename(markerNew,marker)
        io.syncDirectory(marker.parentFile!!)
        check(marker.readBytes().contentEquals(bytes));proof()
    }
    internal fun peekMarker():MarkerPeek {
        try { for(f in listOf(marker,markerNew,markerBak))verify(f) }
        catch(e:IllegalArgumentException) {return MarkerPeek.Invalid}
        catch(e:java.io.IOException) {return MarkerPeek.IoFailed}
        val state=try {listOf(marker,markerNew,markerBak).map {it.peekKind()}}catch(e:java.io.IOException){return MarkerPeek.IoFailed}
        if(state[1]!=0||state[2]!=0)return MarkerPeek.Ambiguous
        if(state[0]==0)return MarkerPeek.Absent
        if(state[0]!=1)return MarkerPeek.Invalid
        val bytes=try {
            if(marker.length() !in 1..4096)return MarkerPeek.Invalid
            marker.readBytes()
        } catch(e:java.io.IOException) {return MarkerPeek.IoFailed}
        val m=try {JSONObject(bytes.toString(Charsets.UTF_8))}catch(e:RuntimeException){return MarkerPeek.Invalid}
        try {
            check(m.keys().asSequence().toSet()==setOf("format_version","writer","role","file","operation_id","phase"))
            check(m.getInt("format_version")==1&&m.getString("writer")=="checked-return-v1"&&m.getString("role")==role&&m.getString("file")==base.name)
            check(UUID.fromString(m.getString("operation_id")).toString()==m.getString("operation_id"))
            check(m.getString("phase") in setOf("preparing","publish_started"))
        } catch(e:RuntimeException) {return MarkerPeek.Invalid}
        return MarkerPeek.Ok(m.getString("phase"))
    }
    fun emptyIsSafe() {        val m=read()
        check(m==null||m.getString("phase")=="preparing") {"creation_history_without_value"}
        if(m==null)check(base.parentFile!!.listFiles()?.none {it.name.startsWith(orphanPrefix)}!=false) {"creation_history_without_witness"}
        // An earlier quarantine rename may have completed before sync failed.
        if(m!=null)io.syncDirectory(base.parentFile!!)
    }
    fun needsReadCommit():Boolean = read()?.getString("phase")=="preparing"
    fun acknowledgeExisting() {
        val m=read()?:return
        if(m.getString("phase")=="preparing")store(m.put("phase","publish_started"))
    }
    fun prepare(hadValue:Boolean) {
        val m=read()
        if(m==null) {
            store(JSONObject().put("format_version",1).put("writer","checked-return-v1").put("role",role).put("file",base.name)
                .put("operation_id",UUID.randomUUID().toString()).put("phase",if(hadValue)"publish_started" else "preparing"))
        } else if(hadValue&&m.getString("phase")=="preparing")store(m.put("phase","publish_started"))
    }
    fun beforePublish() {
        val m=checkNotNull(read())
        if(m.getString("phase")=="preparing")store(m.put("phase","publish_started"))
    }
    fun quarantineUnacknowledged(fresh:File) {
        val m=read()
        check(m?.getString("phase")=="preparing") {"atomic_new_only_preserved"}
        check(!base.exists()&&!File(base.path+".bak").exists())
        verify(fresh);check(fresh.isFile)
        val orphan=File(base.parentFile,orphanPrefix+UUID.randomUUID())
        verify(orphan);check(!orphan.exists())
        io.syncFile(fresh);proof();io.rename(fresh,orphan);io.syncDirectory(base.parentFile!!)
        check(orphan.isFile&&!fresh.exists());proof()
    }
}
