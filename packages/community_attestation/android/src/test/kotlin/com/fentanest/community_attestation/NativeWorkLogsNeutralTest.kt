package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** D251 work-log rule (contract intake-source-coverage nativeWork.workLogs, optlink-4.9.1):
 * only schedule/schedule rows with a neutral result (started, not_eligible, deferred,
 * bootstrap_failed, interrupted) are silent — including account-owned rows; a completed
 * (= executed) row is a trace. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeWorkLogsNeutralTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-worklogs-").toFile();private val prefix="nwl-"+uuid().take(8)
        val app:Context=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("$prefix-$name",mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(app,root){owner.storageProof().check()}
        }
        fun worklogs():String {
            val probe=ControlRecoveryProbe(io).inspect()
            return ControlRecoveryInventory(app,io,probe).capture().let {
                JSONObject(it.encoded).getJSONObject("sources").text("native.shared_worklogs")
            }
        }
        fun scheduleRow(result:String?,owner:String="unbound") {
            val codes=JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
            val store=NativeWorkLogStore(File(root,"work_logs"),codes,installId=uuid(),context=app)
            val h=store.begin(owner,"unbound",null,"schedule","schedule","2.7.5","test-producer")
            if(result!=null)store.finish(h["execution_id"] as String,result,JSONObject().put("succeeded",1))
        }
        override fun close() {(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}
    }

    @Test fun unfinishedScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow(null)
        assertEquals("absent",w.worklogs())
    }
    @Test fun notEligibleScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow("not_eligible")
        assertEquals("absent",w.worklogs())
    }
    @Test fun deferredScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow("deferred")
        assertEquals("absent",w.worklogs())
    }
    @Test fun bootstrapFailedScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow("bootstrap_failed")
        assertEquals("absent",w.worklogs())
    }
    @Test fun interruptedScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow("interrupted")
        assertEquals("absent",w.worklogs())
    }
    @Test fun accountOwnedNeutralScheduleRowIsNeutral()=World().use {w ->
        w.scheduleRow("not_eligible",owner=uuid())
        assertEquals("absent",w.worklogs())
    }
    @Test fun completedScheduleRowIsTrace()=World().use {w ->
        w.scheduleRow("completed")
        assertEquals("present",w.worklogs())
    }
    @Test fun accountOwnedCompletedScheduleRowIsTrace()=World().use {w ->
        w.scheduleRow("completed",owner=uuid())
        assertEquals("present",w.worklogs())
    }
    @Test fun unknownResultScheduleRowIsTrace()=World().use {w ->
        w.scheduleRow("checkpoint")
        assertEquals("present",w.worklogs())
    }
    @Test fun scheduleCategoryWithNonScheduleStageIsTrace()=World().use {w ->
        val codes=JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
        val store=NativeWorkLogStore(File(w.root,"work_logs"),codes,installId=uuid(),context=w.app)
        val h=store.begin("unbound","unbound",null,"schedule","auth","2.7.5","test-producer")
        store.finish(h["execution_id"] as String,"not_eligible",JSONObject().put("succeeded",1))
        assertEquals("present",w.worklogs())
    }
    @Test fun uploadRowStaysTrace()=World().use {w ->
        val codes=JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
        val store=NativeWorkLogStore(File(w.root,"work_logs"),codes,installId=uuid(),context=w.app)
        val h=store.begin("unbound","unbound",null,"upload","upload","2.7.5","test-producer")
        store.finish(h["execution_id"] as String,"completed",JSONObject().put("succeeded",1))
        assertEquals("present",w.worklogs())
    }
}
