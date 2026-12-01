package com.fentanest.community_attestation

import android.content.Context
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class NativeWorkLogStoreTest {
    @Before fun storageBackend() {installStorageHostIo()}
    @After fun storageBackendDone() {clearStorageHostIo()}

    private lateinit var root:File
    private lateinit var codes:JSONObject
    private var time=1793059200000L
    private val owner="11111111-1111-4111-8111-111111111111"
    private val other="22222222-2222-4222-8222-222222222222"
    private val epoch="a".repeat(64)
    @Before fun setup() {
        root=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"work_logs")
        codes=JSONObject(RuntimeEnvironment.getApplication().assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
    }
    @After fun cleanup(){root.deleteRecursively()}
    private fun store(max:Long=20L*1024*1024)=NativeWorkLogStore(root,codes,{time},max,context=RuntimeEnvironment.getApplication())
    private fun complete(s:NativeWorkLogStore,account:String=owner):String {
        val run=UUID.randomUUID().toString();val handle=s.begin(account,epoch,run,"sync","prepare_raw","2.7.0");s.finish(handle["execution_id"] as String,"completed",JSONObject().put("succeeded",2));return run
    }
    private fun ack(batch:JSONObject)=JSONObject().put("contract_version",1).put("kind","work_log").put("batch_id",batch.getString("batch_id"))
        .put("ack_seq",batch.getJSONArray("rows").getJSONObject(batch.getJSONArray("rows").length()-1).getLong("seq"))
        .put("received_count",batch.getJSONArray("rows").length()).put("lost_count",0)
    @Test fun allEnginesShareASequenceAndOwnerBoundRuns() {
        val s=store();val pool=Executors.newFixedThreadPool(4)
        try {(1..10).map {pool.submit {complete(s)}}.forEach {it.get(10,TimeUnit.SECONDS)}}finally{pool.shutdownNow()}
        complete(s,other)
        val batch=JSONObject(s.nextBatch(owner)!!)
        assertEquals(20,batch.getJSONArray("rows").length())
        assertEquals((1L..20).toList(),(0 until 20).map {batch.getJSONArray("rows").getJSONObject(it).getLong("seq")})
        assertEquals(2,JSONObject(s.nextBatch(other)!!).getJSONArray("rows").length())
        assertThrows(Exception::class.java){s.acknowledge(other,ack(batch))}
    }
    @Test fun restartedWriterRepairsPartialTailAndMarksOnlyUnfinishedRun() {
        val first=store();complete(first)
        val run=UUID.randomUUID().toString();first.begin(owner,epoch,run,"upload","upload","2.7.0")
        root.listFiles()!!.single {it.extension=="jsonl"}.appendText("{broken")
        val restarted=store();val batch=JSONObject(restarted.nextBatch(owner)!!)
        val rows=batch.getJSONArray("rows")
        assertEquals(4,rows.length());assertEquals("interrupted",rows.getJSONObject(3).getString("result_code"))
        assertEquals(run,rows.getJSONObject(3).getString("run_id"))
        assertEquals(batch.toString(),store().nextBatch(owner))
    }
    @Test fun batchSurvivesRestartAndOnlyExactAckAdvances() {
        val s=store();complete(s);val first=s.nextBatch(owner)!!
        val restarted=store();assertEquals(first,restarted.nextBatch(owner))
        val batch=JSONObject(first)
        assertThrows(IllegalArgumentException::class.java){restarted.acknowledge(owner,ack(batch).put("ack_seq",999))}
        assertEquals(first,restarted.nextBatch(owner))
        restarted.acknowledge(owner,ack(batch));assertNull(restarted.nextBatch(owner))
    }
    @Test fun fourteenDayRetentionDropsPayloadAndResolvesLostAckBeforeGap() {
        val s=store();complete(s);val batch=JSONObject(s.nextBatch(owner)!!)
        time+=TimeUnit.DAYS.toMillis(14)
        assertTrue(s.dates(owner).isEmpty())
        assertNull(s.nextBatch(owner))
        val probe=JSONObject(s.pendingProbe(owner)!!)
        assertEquals(batch.getString("batch_id"),probe.getString("batch_id"))
        val stateBytes = File(root,"state.json").readText()
        assertFalse(stateBytes.contains("\"rows\""))
        assertFalse(stateBytes.contains("\"run_id\""))
        assertFalse(stateBytes.contains("\"execution_id\""))
        s.resolveProbe(owner,probe.getString("stream_epoch"),0,true)
        val gap=JSONObject(s.nextBatch(owner)!!)
        assertEquals(0,gap.getJSONArray("rows").length())
        assertEquals(1,gap.getJSONArray("gaps").getJSONObject(0).getLong("from_seq"))
        assertEquals(2,gap.getJSONArray("gaps").getJSONObject(0).getLong("to_seq"))
    }
    @Test fun serverReceivedExpiredBatchDoesNotCountAsLostLogs() {
        val s=store();complete(s);s.nextBatch(owner);time+=TimeUnit.DAYS.toMillis(14)
        val probe=JSONObject(s.pendingProbe(owner)!!)
        s.resolveProbe(owner,probe.getString("stream_epoch"),2,true)
        assertNull(s.nextBatch(owner));assertNull(s.pendingProbe(owner))
    }
    @Test fun sizeCapAndMissingServerStreamRotateEpochWithoutLeakingOldOwner() {
        val s=store(10);complete(s)
        assertTrue(root.listFiles()!!.filter {it.extension=="jsonl"}.sumOf {it.length()}<=10)
        assertTrue(s.dates(owner).isEmpty())
        val gap=JSONObject(s.nextBatch(owner)!!)
        assertEquals(0,gap.getJSONArray("rows").length())
        assertEquals(owner,gap.getString("owner_user_id"))
        assertNull(s.nextBatch(other))
    }
    @Test fun freeTextCannotBeRecordedAndExportIsAnOwnedCopy() {
        val s=store();val run=UUID.randomUUID().toString()
        assertThrows(IllegalArgumentException::class.java){s.begin(owner,epoch,run,"token:secret","upload","2.7.0")}
        complete(s);complete(s,other)
        val date=s.dates(owner).single()
        val copy=File(s.export(owner,date,null,File(RuntimeEnvironment.getApplication().cacheDir,"work_log_export")))
        assertTrue(copy.exists());assertFalse(copy.readText().contains(other))
        assertEquals(2,copy.readLines().size)
        assertFalse(copy.readText().contains("owner"))
    }
}
