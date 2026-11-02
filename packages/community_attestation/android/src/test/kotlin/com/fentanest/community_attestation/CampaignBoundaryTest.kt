package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import androidx.work.Data
import androidx.work.testing.TestListenableWorkerBuilder
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class CampaignBoundaryTest {
    @Test fun unsupportedProcessHasNoFilesystemAccess() {
        val app=RuntimeEnvironment.getApplication()
        val other=object:ContextWrapper(app){
            override fun getApplicationContext():Context=this
            override fun getPackageName()="unsupported.other.process"
            override fun getNoBackupFilesDir():File=throw AssertionError("filesystem accessed before process check")
        }
        try{CampaignControl.get(other);fail()}catch(e:ControlError){assertEquals("UnsupportedProcess",e.code)}
    }
    @Test fun malformedWakeCannotOpenLedgerOrConstructEngine() {
        val app=RuntimeEnvironment.getApplication()
        val file=File(app.noBackupFilesDir,"campaign_control_v1.db")
        assertFalse(file.exists())
        val worker=TestListenableWorkerBuilder.from(app,CampaignWakeWorker::class.java)
            .setInputData(Data.Builder().putString("task","community-campaign-wake").putString("requestUuid","foreign").build()).build()
        worker.startWork().get(5,TimeUnit.SECONDS)
        assertFalse(file.exists());assertTrue(CampaignControl.runningWorkers.isEmpty())
    }
    @Test fun validationRejectsExtraArgumentsAndWrongNumberTypesBeforeAuthorityAccess() {
        val base=obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to uuid(),"processEpoch" to uuid(),"ownerId" to "owner","ttlMs" to 1000L)
        for(bad in listOf(JSONObjectCopy(base).put("ttlMs",1000.5),JSONObjectCopy(base).put("extra","untracked"))) {
            try{validateControlInput("acquireStop",bad);fail()}catch(e:ControlError){assertEquals("Invalid",e.code)}
        }
    }
    private fun JSONObjectCopy(v:org.json.JSONObject)=org.json.JSONObject(v.toString())
}
