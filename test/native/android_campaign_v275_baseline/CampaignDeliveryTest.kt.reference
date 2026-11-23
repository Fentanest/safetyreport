package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import androidx.work.*
import androidx.work.testing.WorkManagerTestInitHelper
import androidx.work.testing.SynchronousExecutor
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignDeliveryTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private lateinit var file:File
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private val engine=uuid()
    private val database=uuid()
    private var now=System.currentTimeMillis()
    @Before fun setup() {
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
        file=File(app.noBackupFilesDir,"campaign-delivery-${uuid()}.db");db=SQLiteDatabase.openOrCreateDatabase(file,null)
        ledger=CampaignLedger(db,uuid(),{now},{now})
        val b=ledger.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),engine)
        call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)
    }
    @After fun cleanup(){db.close();file.delete()}
    private fun call(m:String,vararg fields:Pair<String,Any?>):JSONObject {
        val s=ledger.observe(engine)
        return ledger.call(m,obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),*fields),engine)
    }
    private fun publish():JSONObject {
        val h=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");call("enterUnit","handle" to h)
        val p=call("acquirePlanner","handle" to h)
        return call("finishDriverWithPlan","handle" to h,"dbUuid" to database,"semantic" to "At","absDueMs" to now+3600000,
            "sampleNowMs" to now,"constraints" to obj("batteryNotLow" to false),"sampleRevision" to p.number("sampleRevision"),"resourcesEnded" to true).getJSONObject("ticket")
    }
    @Test fun fixedUuidKeepSurvivesRepeatedRepairAndDifferentTicketDoesNotCancelOld() {
        val t=publish();val id=t.number("seq").toString();val adapter=CampaignDeliveryAdapter(ledger,AndroidCampaignWork(app))
        assertEquals("Applied",adapter.repair(id));assertEquals("Applied",adapter.repair(id))
        val manager=WorkManager.getInstance(app)
        val first=manager.getWorkInfosForUniqueWork(t.text("uniqueName")).get().single()
        assertEquals(t.text("requestUuid"),first.id.toString());assertFalse(first.state.isFinished)
        now+=500
        val next=publish()
        assertNotEquals(t.text("uniqueName"),next.text("uniqueName"));adapter.repair(next.number("seq").toString())
        assertFalse(manager.getWorkInfoById(first.id).get()!!.state.isFinished)
        assertEquals(1,manager.getWorkInfosForUniqueWork(t.text("uniqueName")).get().size)
        assertEquals(0,ledger.observe(engine).getInt("pendingEffects"))
    }
    @Test fun identityMismatchIsCorruptNotAbsentOrReplace() {
        val t=publish();val manager=WorkManager.getInstance(app)
        val other=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).setInitialDelay(1,java.util.concurrent.TimeUnit.HOURS).build()
        manager.enqueueUniqueWork(t.text("uniqueName"),ExistingWorkPolicy.KEEP,other).result.get()
        assertEquals("RejectedObsolete",CampaignDeliveryAdapter(ledger,AndroidCampaignWork(app)).repair(t.number("seq").toString()))
        assertEquals(other.id,manager.getWorkInfosForUniqueWork(t.text("uniqueName")).get().single().id)
        assertNull(manager.getWorkInfoById(UUID.fromString(t.text("requestUuid"))).get())
    }
    @Test fun oldSchedulerCannotUseCampaignPolicyUpgrade() {
        try {CommunityBackgroundWorker.schedule(app,"ccw:test","community-campaign-wake",null,0,"keep",false);fail()}catch(_:IllegalArgumentException){}
        assertTrue(WorkManager.getInstance(app).getWorkInfosByTag("community-task:community-campaign-wake").get().isEmpty())
    }
    @Test fun matchingUuidWithForeignInputIsNotReplacedOrClaimed() {
        val t=publish();val manager=WorkManager.getInstance(app)
        val bad=OneTimeWorkRequest.Builder(CampaignWakeWorker::class.java).setId(UUID.fromString(t.text("requestUuid")))
            .setInputData(Data.Builder().putString("task","community-campaign-wake").putString("ledgerEpoch",t.text("ledgerEpoch"))
                .putLong("seq",t.number("seq")).putString("intentId",uuid()).putString("requestUuid",t.text("requestUuid")).build())
            .setInitialDelay(1,java.util.concurrent.TimeUnit.HOURS).build()
        manager.enqueueUniqueWork(t.text("uniqueName"),ExistingWorkPolicy.KEEP,bad).result.get()
        assertEquals("RejectedObsolete",CampaignDeliveryAdapter(ledger,AndroidCampaignWork(app)).repair(t.number("seq").toString()))
        assertEquals(bad.id,manager.getWorkInfosForUniqueWork(t.text("uniqueName")).get().single().id)
        assertTrue(ledger.observe(engine).flag("needsEvaluation"))
    }

}
