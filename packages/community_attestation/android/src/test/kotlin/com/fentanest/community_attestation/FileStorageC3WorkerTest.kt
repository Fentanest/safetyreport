package com.fentanest.community_attestation

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.Data
import androidx.work.testing.TestListenableWorkerBuilder
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/** Calls the real singleton producers with only application Context. */
class StorageNoEngineWorker(context:Context,parameters:WorkerParameters):Worker(context,parameters) {
    override fun doWork():Result = try {
        val app=applicationContext
        val install=NativeInstallation.id(app)
        val sequence=AttestationRuntime.get(app).nextSequence("a".repeat(64))
        val logs=NativeWorkLogStore.get(app)
        val owner="11111111-1111-4111-8111-111111111111"
        val h=logs.begin(owner,"b".repeat(64),"33333333-3333-4333-8333-333333333333","upload","upload","2.7.0","native-worker")
        logs.finish(h["execution_id"] as String,"completed",JSONObject().put("succeeded",1))
        Result.success(Data.Builder().putString("install_id",install).putLong("sequence",sequence).build())
    } catch (_:Exception) {Result.retry()}
}
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[24,28,29,33,35])
class FileStorageC3WorkerTest {
    @Before fun setup(){installStorageHostIo()}
    @After fun cleanup(){clearStorageHostIo()}
    @Test fun workerHasNoEngineAndUsesTheSamePersistentProducers() {
        val app=RuntimeEnvironment.getApplication()
        for(n in 1L..2L) {
            val worker=TestListenableWorkerBuilder<StorageNoEngineWorker>(app).build()
            val result=worker.doWork() as androidx.work.ListenableWorker.Result.Success
            assertEquals(n,result.outputData.getLong("sequence",0))
            assertEquals(File(app.noBackupFilesDir,"community_install.id").readText(),result.outputData.getString("install_id"))
        }
        val rows=File(app.noBackupFilesDir,"work_logs").listFiles()!!.filter{it.extension=="jsonl"}.flatMap{it.readLines()}
        assertEquals(4,rows.size)
        assertEquals(listOf(1L,2L,3L,4L),rows.map{JSONObject(it).getJSONObject("row").getLong("seq")})
    }
    @Test fun workerReturnsRetryWithoutRegeneratingIdOrAcknowledgingUncertainSequence() {
        val app=RuntimeEnvironment.getApplication();val id=NativeInstallation.id(app)
        val worker=TestListenableWorkerBuilder<StorageNoEngineWorker>(app).build()
        val result=com.fentanest.app_file_storage.NativeStorage.withIoFaultForTest({point,path ->
            if(point=="write_half"&&path.name=="sequence-${"a".repeat(64)}.new")throw java.io.IOException("synthetic half write")
        }) {worker.doWork()}
        assertTrue(result is androidx.work.ListenableWorker.Result.Retry)
        assertEquals(id,NativeInstallation.id(app))
        val retry=worker.doWork() as androidx.work.ListenableWorker.Result.Success
        assertEquals(1L,retry.outputData.getLong("sequence",0))
        val base=File(app.noBackupFilesDir,"community_attestation/sequence-${"a".repeat(64)}")
        assertEquals("1",base.readText());assertFalse(File(base.path+".new").exists())
        assertTrue(base.parentFile!!.listFiles()!!.any{it.name.startsWith(base.name+".unacknowledged-")})
    }

}
