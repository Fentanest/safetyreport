package com.fentanest.community_attestation

import android.content.Context
import androidx.work.*
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.UUID
import java.util.concurrent.TimeUnit

class LegacyCallbackWorker(context: Context, params: WorkerParameters) : Worker(context,params) {
    override fun doWork(): Result = Result.success()
}
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class CommunityBackgroundWorkerTest {
    private val app get()=RuntimeEnvironment.getApplication()
    @Before fun setup() {
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder()
            .setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
    }
    @Test fun diagnosticWakesCoalesceAndWaitForPeriodicFloor() {
        val unique="diagnostics-${UUID.randomUUID()}"
        val manager=WorkManager.getInstance(app)
        val before=System.currentTimeMillis()
        fun register()=CommunityBackgroundWorker.schedule(app,unique,CommunityBackgroundWorker.DIAGNOSTICS_TASK,
            null,0,"keep",false)
        register()
        val first=manager.getWorkInfosForUniqueWork(unique).get().single()
        assertTrue(first.nextScheduleTimeMillis>=before+TimeUnit.MINUTES.toMillis(15))
        register()
        assertEquals(first.id,manager.getWorkInfosForUniqueWork(unique).get().single().id)
    }
    @Test fun oldQueuedDiagnosticIsDeferredBeforeCreatingAnEngine() {
        app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putLong("diagnostics_last_engine",System.currentTimeMillis()).commit()
        val worker=TestListenableWorkerBuilder<CommunityBackgroundWorker>(app)
            .setInputData(Data.Builder().putString("task",CommunityBackgroundWorker.DIAGNOSTICS_TASK).build()).build()
        assertEquals(ListenableWorker.Result.success(),worker.startWork().get(5,TimeUnit.SECONDS))
    }
    @Test fun repeatedRegistrationPreservesWorkAndCancellationCanRecover() {
        val unique="test-${UUID.randomUUID()}"
        val manager=WorkManager.getInstance(app)
        fun register()=CommunityBackgroundWorker.schedule(app,unique,CommunityBackgroundWorker.STATUS_TASK,
            TimeUnit.MINUTES.toMillis(15),TimeUnit.HOURS.toMillis(1),"keep",false)
        assertEquals(true,register()["registered"])
        val first=manager.getWorkInfosForUniqueWork(unique).get().single().id
        register()
        assertEquals(first,manager.getWorkInfosForUniqueWork(unique).get().single().id)
        manager.cancelUniqueWork(unique).result.get()
        register()
        assertTrue(manager.getWorkInfosForUniqueWork(unique).get().any { !it.state.isFinished && it.id!=first })
    }
    @Test fun oldCallbackWorkerIsUpdatedToFixedEntrypointWithoutDroppingUniqueWork() {
        val manager=WorkManager.getInstance(app)
        val unique="legacy-${UUID.randomUUID()}"
        val old=PeriodicWorkRequest.Builder(LegacyCallbackWorker::class.java,15,TimeUnit.MINUTES).setInitialDelay(1,TimeUnit.HOURS).build()
        manager.enqueueUniquePeriodicWork(unique,ExistingPeriodicWorkPolicy.KEEP,old).result.get()
        CommunityBackgroundWorker.schedule(app,unique,CommunityBackgroundWorker.STATUS_TASK,
            TimeUnit.MINUTES.toMillis(15),TimeUnit.HOURS.toMillis(1),"keep",false)
        val current=manager.getWorkInfosForUniqueWork(unique).get().single()
        assertEquals(old.id,current.id)
        assertTrue(current.tags.contains(CommunityBackgroundWorker::class.java.name))
    }
}
