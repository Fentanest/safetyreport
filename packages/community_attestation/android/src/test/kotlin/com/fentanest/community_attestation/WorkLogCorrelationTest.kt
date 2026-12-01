package com.fentanest.community_attestation

import io.flutter.plugin.common.MethodCall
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
import java.io.IOException
import java.util.UUID
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class WorkLogCorrelationTest {
    @Before fun storageBackend() {installStorageHostIo()}
    @After fun storageBackendDone() {clearStorageHostIo()}

    private lateinit var root:File
    private lateinit var codes:JSONObject
    private var time=1793059200000L
    private val owner="11111111-1111-4111-8111-111111111111"
    private val other="22222222-2222-4222-8222-222222222222"
    private val k="33333333-3333-4333-8333-333333333333"
    private val epoch="a".repeat(64)
    private var fail:String?=null
    private var failSkip=0
    private fun store()=NativeWorkLogStore(root,codes,{time},fault={point->if(point==fail&&failSkip--<=0){fail=null;failSkip=0;throw IOException(point)}},context=RuntimeEnvironment.getApplication())
    @Before fun setup() {
        root=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"work_logs")
        codes=JSONObject(RuntimeEnvironment.getApplication().assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
    }
    @After fun cleanup(){root.deleteRecursively()}
    private fun begin(s:NativeWorkLogStore,corr:String?=k,account:String?=owner,login:String=epoch,engine:String="a") = s.begin(account,login,corr,"upload","upload","2.7.0",engine)
    private fun finish(s:NativeWorkLogStore,h:Map<String,Any?>)=s.finish(h["execution_id"] as String,"completed",JSONObject().put("succeeded",1))
    private fun state()=JSONObject(File(root,"state.json").readText())
    private fun records()=root.listFiles()!!.filter {it.extension=="jsonl"}.sortedBy {it.name}.flatMap {it.readLines().map(::JSONObject)}
    private fun results()=records().map {it.getJSONObject("row").getString("result_code")}
    private fun ack(b:JSONObject)=JSONObject().put("contract_version",1).put("kind","work_log").put("batch_id",b.getString("batch_id"))
        .put("ack_seq",b.getJSONArray("rows").getJSONObject(b.getJSONArray("rows").length()-1).getLong("seq"))
        .put("received_count",b.getJSONArray("rows").length()).put("lost_count",0)
    private fun legacy() {
        val st=state();val active=JSONObject()
        for(id in st.getJSONObject("active").keys()) {
            val scope=JSONObject(st.getJSONObject("active").getJSONObject(id).toString())
            val wire=scope.getString("wire_run_id")
            listOf("wire_run_id","correlation_run_id","correlation_kind","start_seq","start_stream_epoch").forEach {scope.remove(it)}
            active.put(wire,scope)
        }
        st.put("format_version",1).put("active",active);st.remove("store_generation");st.remove("execution_high_water")
        st.remove("cleanup_provenance") // The v1 fixture cannot carry v2 cleanup receipts.
        File(root,"state.json").writeText(st.toString())
        root.listFiles()!!.filter {it.extension=="jsonl"}.forEach {file->
            val old=file.readLines().map {line->JSONObject(line).also {r->listOf("record_version","execution_id","correlation_run_id","correlation_kind","start_seq","start_stream_epoch").forEach {r.remove(it)}}}
            file.writeText(old.joinToString("\n",postfix="\n"))
        }
    }
    @Test fun repeatedCorrelationOnlyInterruptsNewExecution() {
        val s=store();val a=begin(s);finish(s,a);val b=begin(s)
        assertNotEquals(a["execution_id"],b["execution_id"])
        assertEquals(k,b["wire_run_id"])
        store().metadata(owner)
        assertEquals(listOf("started","completed","started","interrupted"),results())
        assertTrue(records().all {it.getJSONObject("row").getString("run_id")==k})
        assertEquals(b["execution_id"],records().last().getString("execution_id"))
        store().metadata(owner);assertEquals(4,records().size)
        assertEquals(0,state().getJSONObject("active").length())
    }
    @Test fun liveIoRepairDoesNotInterruptAnotherEngine() {
        val s=store();val a=begin(s,engine="a")
        fail="append_half";assertThrows(IOException::class.java){begin(s,engine="b")}
        val prepared=state().getJSONObject("pending_append").getJSONObject("record")
        s.metadata(owner);s.read(owner,s.dates(owner).single(),null)
        assertEquals(listOf("started","started"),results())
        assertEquals(prepared.toString(),records().last().toString())
        finish(s,a)
        assertEquals(listOf("started","started","completed"),results())
        assertEquals(1,state().getJSONObject("active").length())
    }
    @Test fun beginCrashPointsRecoverExactlyOnce() {
        for(point in listOf("save_before","save_after","prepared","append_half","appended","synced","committed")) {
            root.deleteRecursively();val s=store();finish(s,begin(s))
            fail=point;assertThrows(IOException::class.java){begin(s)}
            store().metadata(owner);store().metadata(owner)
            val expected=if(point=="save_before")listOf("started","completed") else listOf("started","completed","started","interrupted")
            assertEquals(point,expected,results())
            assertEquals(point,records().size,records().map {it.getJSONObject("row").getLong("seq")}.distinct().size)
        }
    }
    @Test fun finishCrashPointsReplayOriginalTerminal() {
        for(point in listOf("save_before","save_after","prepared","append_half","appended","synced","committed")) {
            root.deleteRecursively();val s=store();val h=begin(s)
            fail=point;assertThrows(IOException::class.java){finish(s,h)}
            store().metadata(owner);store().metadata(owner)
            assertEquals(point,listOf("started",if(point=="save_before")"interrupted" else "completed"),results())
        }
    }
    @Test fun migrationActiveAndHistoricalTerminalAreNeverMatchedByUuid() {
        val s=store();finish(s,begin(s));begin(s);legacy()
        val old=records().map {it.toString()};val pending=storeLegacyPending()
        val migrated=store();migrated.metadata(owner)
        assertEquals(old,records().take(3).map {it.toString()})
        assertEquals(listOf("started","completed","started","interrupted"),results())
        assertEquals("legacy_unknown",records().last().getString("correlation_kind"))
        assertTrue(records().last().isNull("start_seq"))
        assertEquals(pending,migrated.nextBatch(owner))
        store().metadata(owner);assertEquals(4,records().size)
    }
    // Build a v1 frozen batch without invoking the v2 writer/migrator.
    private fun storeLegacyPending():String {
        val st=state();val ep=st.getJSONObject("current").getString(owner)
        val b=JSONObject().put("contract_version",1).put("kind","work_log").put("owner_user_id",owner)
            .put("install_id",st.getString("install_id")).put("stream_epoch",ep).put("batch_id",UUID.randomUUID().toString())
            .put("expected_ack_seq",0).put("rows",org.json.JSONArray(records().map {it.getJSONObject("row")})).put("gaps",org.json.JSONArray())
        st.getJSONObject("streams").getJSONObject(ep).put("pending",b)
        File(root,"state.json").writeText(st.toString());return b.toString()
    }
    @Test fun migrationCommitCrashAndBackupAreIdempotent() {
        for(point in listOf("save_before","save_after","migrated")) {
            root.deleteRecursively();begin(store());legacy()
            fail=point;assertThrows(IOException::class.java){store().metadata(owner)}
            store().metadata(owner);store().metadata(owner)
            assertEquals(point,listOf("started","interrupted"),results())
            assertEquals(2,state().getInt("format_version"))
        }
    }
    @Test fun legacyTerminalOnlyAndEmptyDoNotInventActive() {
        val s=store();finish(s,begin(s));legacy();store().metadata(owner)
        assertEquals(listOf("started","completed"),results())
        root.deleteRecursively();store().metadata(owner);legacy();store().metadata(owner)
        assertTrue(records().isEmpty())
    }
    @Test fun legacyUnwrittenStartedStillLeavesOneInterrupted() {
        begin(store());legacy();root.listFiles()!!.filter {it.extension=="jsonl"}.forEach {it.delete()}
        val st=state();val ep=st.getJSONObject("current").getString(owner)
        st.getJSONObject("streams").getJSONObject(ep).put("last_seq",0);File(root,"state.json").writeText(st.toString())
        store().metadata(owner);store().metadata(owner)
        assertEquals(listOf("interrupted"),results())
    }
    @Test fun oldPendingRetransmissionIsFrozenAndRequiresExactAck() {
        val s=store();finish(s,begin(s));val first=s.nextBatch(owner)!!;legacy()
        val restarted=store();assertEquals(first,restarted.nextBatch(owner))
        assertThrows(IllegalArgumentException::class.java){restarted.acknowledge(owner,ack(JSONObject(first)).put("ack_seq",999))}
        assertEquals(first,restarted.nextBatch(owner))
        restarted.acknowledge(owner,ack(JSONObject(first)));assertNull(restarted.nextBatch(owner))
    }
    @Test fun oldProbeGapsAndBlockedStateSurviveMigration() {
        val s=store();finish(s,begin(s));s.nextBatch(owner);s.requestProbe(owner);legacy()
        val before=state().getJSONObject("streams").toString()
        store().metadata(owner);assertEquals(before,state().getJSONObject("streams").toString())
        assertNotNull(store().pendingProbe(owner))
        store().resolveProbe(owner,state().getJSONObject("current").getString(owner),0,true)
        assertNotNull(store().nextBatch(owner))
    }
    @Test fun backupRestorationCannotReissueLoggedExecutionOrSequence() {
        val s=store();finish(s,begin(s));val backup=File(root,"state.json").readText()
        val b=begin(s);finish(s,b)
        File(root,"state.json.bak").writeText(backup)
        val restarted=store();val c=begin(restarted)
        assertTrue((c["execution_id"] as String).substringAfter(':').toLong()>(b["execution_id"] as String).substringAfter(':').toLong())
        assertEquals(5L,c["start_seq"])
        finish(restarted,c)
    }
    @Test fun duplicateAndForeignFinishCannotTouchOtherExecution() {
        val s=store();val a=begin(s);val b=begin(s);finish(s,a)
        val before=state().toString()
        assertThrows(Exception::class.java){finish(s,a)}
        assertThrows(Exception::class.java){s.finish("${UUID.randomUUID()}:1","completed",JSONObject().put("failed",0))}
        assertEquals(before,state().toString());finish(s,b)
    }
    @Test fun detachOnlyInterruptsItsEngineAndKeepsEpochAttribution() {
        val s=store();val a=begin(s,login=epoch,engine="a")
        val b=begin(s,login="b".repeat(64),engine="b")
        begin(s,account=other,engine="c");begin(s,corr=null,account=null,login="unbound",engine="d")
        s.interruptEngine("b");finish(s,a)
        assertEquals(epoch,records().last().getString("login_epoch"))
        assertEquals(b["execution_id"],records()[4].getString("execution_id"))
        assertEquals("b".repeat(64),records()[4].getString("login_epoch"))
        val userB=JSONObject(s.nextBatch(other)!!);assertEquals(1,userB.getJSONArray("rows").length())
        assertThrows(Exception::class.java){s.acknowledge(other,ack(JSONObject(s.nextBatch(owner)!!)))}
        assertEquals(2,state().getJSONObject("active").length())
    }
    @Test fun projectionsAndLimitsNeverExposeExecutionMetadata() {
        val s=store();repeat(25){finish(s,begin(s))}
        val batch=JSONObject(s.nextBatch(owner)!!)
        assertEquals(32,batch.getJSONArray("rows").length());assertTrue(batch.toString().toByteArray().size<=16384)
        val expected=setOf("seq","occurred_at_client","run_id","category","stage","result_code","counts","duration_ms","app_version")
        val read=s.read(owner,s.dates(owner).single(),null)
        assertEquals(50,read.size)
        for(row in read.map(::JSONObject)){assertEquals(expected,row.keys().asSequence().toSet());assertTrue(row.toString().toByteArray().size<=1024)}
        val exported=File(s.export(owner,s.dates(owner).single(),null,File(RuntimeEnvironment.getApplication().cacheDir,"work_log_export")))
        assertEquals(read.map {JSONObject(it).toString()},exported.readLines().map {JSONObject(it).toString()})
        assertFalse(batch.toString().contains("execution_id"));assertFalse(exported.readText().contains("login_epoch"))
    }
    @Test fun counterSurvivesRetentionAndLegacyPendingBecomesProbeBeforePayloadDeletion() {
        val s=store();val a=begin(s);finish(s,a);s.nextBatch(owner);legacy()
        val migrated=store();migrated.metadata(owner);val high=state().getLong("execution_high_water")
        time+=TimeUnit.DAYS.toMillis(14);assertTrue(migrated.dates(owner).isEmpty())
        assertNotNull(migrated.pendingProbe(owner));assertFalse(File(root,"state.json").readText().contains("app_version"))
        val b=begin(migrated)
        assertTrue((b["execution_id"] as String).substringAfter(':').toLong()>high)
        val ep=state().getJSONObject("streams").keys().asSequence().first()
        assertTrue(state().getJSONObject("streams").getJSONObject(ep).getJSONArray("gaps").length()>0)
    }
    @Test fun partialTailAndUnknownVersionsFailWithoutResettingState() {
        val s=store();finish(s,begin(s));val f=root.listFiles()!!.single {it.extension=="jsonl"}
        f.appendText("{partial");store().metadata(owner);assertEquals(2,records().size)
        f.appendText("{broken}\n");assertThrows(Exception::class.java){store().metadata(owner)}
        f.writeText(f.readLines().dropLast(1).joinToString("\n",postfix="\n"))
        val st=state().put("format_version",3);File(root,"state.json").writeText(st.toString())
        assertThrows(Exception::class.java){store().metadata(owner)}
        assertEquals(3,state().getInt("format_version"))
    }
    @Test fun conflictingPreparedPayloadIsNotAccepted() {
        val s=store();finish(s,begin(s));fail="synced";assertThrows(IOException::class.java){begin(s)}
        val file=root.listFiles()!!.single {it.extension=="jsonl"};val all=file.readLines().toMutableList()
        all[all.lastIndex]=JSONObject(all.last()).put("terminal",true).toString();file.writeText(all.joinToString("\n",postfix="\n"))
        assertThrows(Exception::class.java){store().metadata(owner)}
        assertTrue(state().has("pending_append"))
    }
    @Test fun apiDispatchRequiresV2AndReturnsAcceptedExecution() {
        val s=store();val args=mutableMapOf<String,Any?>("local_api_version" to 2,"owner_user_id" to owner,"login_epoch" to epoch,"correlation_run_id" to k,"category" to "upload","stage" to "upload")
        @Suppress("UNCHECKED_CAST")
        val h=CommunityAttestationPlugin.dispatchWorkLog(MethodCall("workLogBegin",args),s,"2.7.0","engine") as Map<String,Any?>
        assertEquals(k,h["wire_run_id"]);assertEquals(k,h["correlation_run_id"]);assertTrue((h["execution_id"] as String).contains(':'))
        CommunityAttestationPlugin.dispatchWorkLog(MethodCall("workLogFinish",mapOf("local_api_version" to 2,"execution_id" to h["execution_id"],"result_code" to "checkpoint","counts" to mapOf("attempted" to 0))),s,"2.7.0","engine")
        val before=state().toString()
        for(bad in listOf(args+mapOf("local_api_version" to 1),args+mapOf("run_id" to k),args+mapOf("execution_id" to h["execution_id"])))
            assertThrows(Exception::class.java){CommunityAttestationPlugin.dispatchWorkLog(MethodCall("workLogBegin",bad),s,"2.7.0","engine")}
        assertThrows(Exception::class.java){CommunityAttestationPlugin.dispatchWorkLog(MethodCall("workLogFinish",mapOf("local_api_version" to 2,"run_id" to k)),s,"2.7.0","engine")}
        assertEquals(before,state().toString())
    }
    @Test fun finalAtomicSaveFailuresKeepPreparedIdentityAndTerminal() {
        for(point in listOf("save_before","save_after"))for(finishing in listOf(false,true)) {
            root.deleteRecursively();val s=store();val a=begin(s)
            fail=point;failSkip=1
            assertThrows(IOException::class.java){if(finishing)finish(s,a) else begin(s)}
            store().metadata(owner);store().metadata(owner)
            assertEquals(if(finishing)listOf("started","completed") else listOf("started","started","interrupted","interrupted"),results())
        }
    }
    @Test fun preparedRecordKeepsOriginalDateAcrossMidnight() {
        val s=store();finish(s,begin(s));fail="prepared"
        assertThrows(IOException::class.java){begin(s)}
        val pending=state().getJSONObject("pending_append")
        val record=pending.getJSONObject("record").toString()
        val date=pending.getString("date")
        time+=TimeUnit.DAYS.toMillis(1)
        store().metadata(owner)
        assertTrue(File(root,"$date.jsonl").readLines().contains(record))
        assertEquals(listOf("started","completed","started","interrupted"),results())
    }
    @Test fun completeSequenceHoleAndUnknownLocalRecordVersionFailClosed() {
        val s=store();finish(s,begin(s));finish(s,begin(s))
        val file=root.listFiles()!!.single {it.extension=="jsonl"};val original=file.readLines()
        file.writeText(original.filterIndexed {i,_->i!=1}.joinToString("\n",postfix="\n"))
        assertThrows(Exception::class.java){store().metadata(owner)}
        file.writeText(original.joinToString("\n",postfix="\n"))
        val changed=original.toMutableList();changed[0]=JSONObject(changed[0]).put("record_version",99).toString()
        file.writeText(changed.joinToString("\n",postfix="\n"))
        assertThrows(Exception::class.java){store().metadata(owner)}
    }
    @Test fun wireNegativeFieldsAndNonUuidCorrelationAreRejected() {
        val s=store();s.metadata(owner)
        val before=state().toString()
        assertThrows(Exception::class.java){begin(s,"unknown")}
        assertThrows(Exception::class.java){begin(s,"${UUID.randomUUID()}:1")}
        assertThrows(Exception::class.java){begin(s,k,null,"unbound")}
        assertEquals(before,state().toString())
        finish(s,begin(s))
        val file=root.listFiles()!!.single {it.extension=="jsonl"};val all=file.readLines().toMutableList()
        val first=JSONObject(all.first());first.getJSONObject("row").put("execution_id",first.getString("execution_id"))
        all[0]=first.toString();file.writeText(all.joinToString("\n",postfix="\n"))
        assertThrows(Exception::class.java){store().nextBatch(owner)}
    }
    @Test fun mixedLegacyAndV2RowsKeepFrozenPendingThenContinue() {
        val old=store();finish(old,begin(old));old.nextBatch(owner);legacy()
        val pending=state().getJSONObject("streams").getJSONObject(state().getJSONObject("current").getString(owner)).getJSONObject("pending").toString()
        val s=store();finish(s,begin(s,corr=null));val h=begin(s)
        s.finish(h["execution_id"] as String,"checkpoint",JSONObject().put("attempted",0))
        assertEquals(pending,s.nextBatch(owner));s.acknowledge(owner,ack(JSONObject(pending)))
        val next=JSONObject(s.nextBatch(owner)!!)
        assertEquals(2L,next.getLong("expected_ack_seq"));assertEquals(4,next.getJSONArray("rows").length())
        assertEquals(k,next.getJSONArray("rows").getJSONObject(3).getString("run_id"))
        // Synthetic batch captured in JUnit output for the real JSON Schema check.
        println("M4B_SCHEMA:"+next.toString())
    }

    @Test fun legacyGapPendingAndBlockedProbeRemainUnchanged() {
        for(probing in listOf(false,true)) {
            root.deleteRecursively()
            val s=NativeWorkLogStore(root,codes,{time},10,context=RuntimeEnvironment.getApplication())
            finish(s,begin(s));s.metadata(owner)
            val pending=JSONObject(s.nextBatch(owner)!!)
            assertEquals(0,pending.getJSONArray("rows").length())
            assertTrue(pending.getJSONArray("gaps").length()>0)
            if(probing) {
                s.requestProbe(owner)
                s.resolveProbe(owner,pending.getString("stream_epoch"),null,false)
            }
            legacy();val before=state().getJSONObject("streams").toString()
            store().metadata(owner)
            assertEquals(before,state().getJSONObject("streams").toString())
            if(!probing)assertEquals(pending.toString(),store().nextBatch(owner))
        }
    }
    @Test fun exhaustedExecutionCounterFailsWithoutRotatingGeneration() {
        val s=store();finish(s,begin(s));val st=state()
        st.put("execution_high_water",9007199254740991L)
        File(root,"state.json").writeText(st.toString())
        assertThrows(Exception::class.java){begin(s)}
        assertEquals(st.getString("store_generation"),state().getString("store_generation"))
        assertEquals(9007199254740991L,state().getLong("execution_high_water"))
    }

}
