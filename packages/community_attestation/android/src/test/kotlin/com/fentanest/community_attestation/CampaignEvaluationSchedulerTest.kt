package com.fentanest.community_attestation

import androidx.work.*
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.TimeUnit

/** Product removal replaces the old scheduler-success requirements with zero-entry tombstone requirements. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class RetiredCampaignWorkerTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private fun noControlOrLogFiles():Set<String> = app.noBackupFilesDir.walkTopDown().filter {it.isFile}.map {it.relativeTo(app.noBackupFilesDir).path}.toSet()
    @Test fun persistedWorkerClassesRetireValidMissingAndCorruptTicketsBeforeAnyControlOrLogIo() {
        val before=noControlOrLogFiles()
        val prefs=app.getSharedPreferences("community_native_work",0).all
        for(data in listOf(Data.EMPTY,Data.Builder().putString("task","community-campaign-wake").putString("requestUuid","corrupt").putLong("seq",1).build())) {
            val wake=TestListenableWorkerBuilder.from(app,CampaignWakeWorker::class.java).setInputData(data).build()
            val recovery=TestListenableWorkerBuilder.from(app,CampaignControlRecoveryWorker::class.java).setInputData(data).build()
            assertEquals(ListenableWorker.Result.success(),wake.startWork().get(10,TimeUnit.SECONDS))
            assertEquals(ListenableWorker.Result.success(),recovery.startWork().get(10,TimeUnit.SECONDS))
        }
        assertEquals(before,noControlOrLogFiles());assertEquals(prefs,app.getSharedPreferences("community_native_work",0).all)
        assertFalse(File(app.noBackupFilesDir,"campaign_control_v1.db").exists());assertTrue(CampaignControl.runningWorkers.isEmpty())
    }
    @Test fun genericWorkerClassifiesRetiredTasksBeforeLogsBootstrapOrEngine() {
        val before=noControlOrLogFiles();val prefs=app.getSharedPreferences("community_native_work",0).all
        for(task in listOf("community-campaign-wake","campaign-control-recovery-v2","campaign-control-drain-v2")) {
            val worker=TestListenableWorkerBuilder.from(app,CommunityBackgroundWorker::class.java).setInputData(Data.Builder().putString("task",task).build()).build()
            assertEquals(ListenableWorker.Result.success(),worker.startWork().get(10,TimeUnit.SECONDS))
        }
        assertEquals(before,noControlOrLogFiles());assertEquals(prefs,app.getSharedPreferences("community_native_work",0).all)
    }
    @Test fun registrationRejectsRetiredNamesBeforeAnyWorkManagerOrPreferenceAccess() {
        for((unique,task) in listOf("normal" to "community-campaign-wake","campaign-control-recovery-v2" to "normal","ccw:old-ticket" to "normal")) {
            try {CommunityBackgroundWorker.schedule(app,unique,task,null,0,"keep",false);fail()}catch(e:IllegalArgumentException){assertEquals("feature_retired",e.message)}
        }
    }
    @Test fun cancellationOnlyTouchesExactCampaignTagAndRecoveryNames() {
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
        val manager=WorkManager.getInstance(app)
        fun request()=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).setInitialDelay(1,TimeUnit.HOURS).build()
        val retired=OneTimeWorkRequest.Builder(CampaignWakeWorker::class.java).setInitialDelay(1,TimeUnit.HOURS).addTag("community-task:community-campaign-wake").build()
        manager.enqueueUniqueWork("ccw:fixture",ExistingWorkPolicy.KEEP,retired).result.get()
        val recovery=request();manager.enqueueUniqueWork("campaign-control-recovery-v2",ExistingWorkPolicy.KEEP,recovery).result.get()
        val upload=request();manager.enqueueUniqueWork("community-upload-wake-v3",ExistingWorkPolicy.KEEP,upload).result.get()
        val notification=request();manager.enqueueUniqueWork("notification-recovery",ExistingWorkPolicy.KEEP,notification).result.get()
        RetiredCampaignWork.cancelExisting(app)
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(retired.id).get()!!.state)
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(recovery.id).get()!!.state)
        assertEquals(WorkInfo.State.ENQUEUED,manager.getWorkInfoById(upload.id).get()!!.state)
        assertEquals(WorkInfo.State.ENQUEUED,manager.getWorkInfoById(notification.id).get()!!.state)
    }
}
