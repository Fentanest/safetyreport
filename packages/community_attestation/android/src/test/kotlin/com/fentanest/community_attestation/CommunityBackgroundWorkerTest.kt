package com.fentanest.community_attestation

import android.content.Context
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import com.fentanest.app_file_storage.PersonalLoginWork
import org.junit.After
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
        installStorageHostIo()
        app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit().clear().commit()
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder()
            .setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
    }
    @After fun teardown() = clearStorageHostIo()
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
    // D204 replaces pre-Dart deferral with the actual Worker/Plugin policy-first tests in
    // OwnedCommunityWorkerTest. The budget/cadence and legacy-chain values below remain unchanged.
    @Test fun twentyEarlyCallsCoalesceAtTheRemainingDeadline() {
        val now=System.currentTimeMillis()
        val interval=TimeUnit.MINUTES.toMillis(15)
        var executions=0
        if(CommunityBackgroundWorker.admitDiagnostics(app,now))executions++
        val prefs=app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
        repeat(20) {
            val at=System.currentTimeMillis()
            val remaining=CommunityBackgroundWorker.diagnosticsRemaining(now,at)
            if(CommunityBackgroundWorker.admitDiagnostics(app,at))executions++
            val next=WorkManager.getInstance(app).getWorkInfosForUniqueWork("community-diagnostics-next-v2:$now").get().single()
            assertTrue(next.nextScheduleTimeMillis >= at+remaining)
        }
        assertEquals(1,executions)
        assertEquals(now,prefs.getLong("diagnostics_last_engine",0))
        val manager=WorkManager.getInstance(app)
        val pending=manager.getWorkInfosForUniqueWork("community-diagnostics-next-v2:$now").get().filter { !it.state.isFinished }
        assertEquals(1,pending.size)
        assertTrue(pending.single().nextScheduleTimeMillis >= now+interval)
        assertTrue(CommunityBackgroundWorker.admitDiagnostics(app,now+interval))
    }
    @Test fun upgradeCancelsEveryOldMinuteChildAndKeepsReplacement() {
        val manager=WorkManager.getInstance(app)
        val unique="community-diagnostics-retry-v1"
        repeat(20) {
            val request=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java)
                .setInitialDelay(1,TimeUnit.MINUTES).build()
            manager.enqueueUniqueWork(unique,ExistingWorkPolicy.APPEND_OR_REPLACE,request).result.get()
        }
        assertEquals(20,manager.getWorkInfosForUniqueWork(unique).get().size)
        val now=System.currentTimeMillis()
        app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putLong("diagnostics_last_engine",now-TimeUnit.MINUTES.toMillis(5)).commit()
        assertFalse(CommunityBackgroundWorker.admitDiagnostics(app,now))
        assertEquals(20,manager.getWorkInfosForUniqueWork(unique).get().size)
        assertTrue(manager.getWorkInfosForUniqueWork(unique).get().all { it.state==WorkInfo.State.CANCELLED })
        val next=manager.getWorkInfosByTag("community-task:${CommunityBackgroundWorker.DIAGNOSTICS_TASK}").get().single { !it.state.isFinished }
        assertTrue(next.nextScheduleTimeMillis >= now+TimeUnit.MINUTES.toMillis(10))
    }
    @Test fun diagnosticRegistrationUsesRemainingTimeAndNeverAppends() {
        val manager=WorkManager.getInstance(app)
        val now=System.currentTimeMillis()
        app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putLong("diagnostics_last_engine",now-TimeUnit.MINUTES.toMillis(5)).commit()
        repeat(20) {
            CommunityBackgroundWorker.schedule(app,"community-diagnostics-retry-v2",CommunityBackgroundWorker.DIAGNOSTICS_TASK,
                null,0,"update",false)
        }
        val next=manager.getWorkInfosForUniqueWork("community-diagnostics-retry-v2").get().single()
        assertTrue(next.nextScheduleTimeMillis>=now+TimeUnit.MINUTES.toMillis(10))
        assertTrue(next.nextScheduleTimeMillis<now+TimeUnit.MINUTES.toMillis(11))
    }
    @Test fun registrationRetiresLegacyChainButOtherTasksKeepTheirDelay() {
        val manager=WorkManager.getInstance(app)
        val old=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).setInitialDelay(1,TimeUnit.HOURS).build()
        manager.enqueueUniqueWork("community-diagnostics-retry-v1",ExistingWorkPolicy.KEEP,old).result.get()
        CommunityBackgroundWorker.schedule(app,"community-diagnostics-periodic-v1",CommunityBackgroundWorker.DIAGNOSTICS_TASK,
            TimeUnit.MINUTES.toMillis(15),0,"keep",false)
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(old.id).get()!!.state)
        val before=System.currentTimeMillis()
        CommunityBackgroundWorker.schedule(app,"other-task","community-cloud-recovery",null,60000,"keep",false)
        val next=manager.getWorkInfosForUniqueWork("other-task").get().single().nextScheduleTimeMillis
        assertTrue(next>=before+60000)
        assertTrue(next<before+TimeUnit.MINUTES.toMillis(2))
    }
    @Test fun recoveryAndUploadWakeKeepOneQueuedSuccessorWithoutCancellingRunningWork() {
        val manager = WorkManager.getInstance(app) as WorkManagerImpl
        val recoveries = listOf(
            "community-cloud-recovery-v1" to "community-cloud-recovery",
            "community-upload-wake-v3" to "community-upload-periodic",
        )
        for ((unique, task) in recoveries) {
            fun register() = CommunityBackgroundWorker.schedule(
                app, unique, task, null, 30_000, "replace", false
            )
            fun outstanding() = manager.getWorkInfosForUniqueWork(unique).get()
                .filterNot { it.state.isFinished }

            register()
            val first = outstanding().single()
            repeat(10) { register() }
            assertEquals(first.id, outstanding().single().id)
            assertEquals(first.nextScheduleTimeMillis, outstanding().single().nextScheduleTimeMillis)

            manager.workDatabase.workSpecDao().setState(WorkInfo.State.RUNNING, first.id.toString())
            register()
            val successor = outstanding().single { it.id != first.id }
            assertEquals(WorkInfo.State.BLOCKED, successor.state)
            repeat(10) { register() }
            assertEquals(
                mapOf(first.id to WorkInfo.State.RUNNING, successor.id to WorkInfo.State.BLOCKED),
                outstanding().associate { it.id to it.state },
            )
        }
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
    @Test fun personalRegistrationPreservesExistingCadenceAndMixedLegacyBytes() {
        val manager = WorkManager.getInstance(app)
        val worker = CommunityBackgroundWorker::class.java
        val unique = PersonalLoginWork.NAME
        val personal = PeriodicWorkRequest.Builder(worker, 24, TimeUnit.HOURS)
            .setInitialDelay(6, TimeUnit.HOURS)
            .setInputData(Data.Builder().putString("task", PersonalLoginWork.TASK).build())
            .addTag("community-task:${PersonalLoginWork.TASK}")
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED)
                .setRequiresBatteryNotLow(true).build())
            .build()
        manager.enqueueUniquePeriodicWork(unique, ExistingPeriodicWorkPolicy.KEEP, personal).result.get()
        val before = manager.getWorkInfosForUniqueWork(unique).get().single()
        val prefs = app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE)
        assertTrue(prefs.edit().putString(PersonalLoginWork.DEFINITION_KEY, PersonalLoginWork.DEFINITION)
            .putInt(PersonalLoginWork.SCHEMA_KEY, 1)
            .putString(PersonalLoginWork.LAST_KEY, PersonalLoginWork.Last("old", "executed", 10).json().toString())
            .putLong("diagnostics_last_engine", 0).commit())
        val legacy = java.io.File(app.applicationInfo.dataDir, PersonalLoginWork.LEGACY_PATH)
        val bytes = legacy.readBytes()
        assertEquals(10L, CommunityBackgroundWorker.status(app)["last_at_ms"])

        CommunityBackgroundWorker.record(app, PersonalLoginWork.TASK, "native-run", "started")
        repeat(2) {
            CommunityBackgroundWorker.schedule(app, unique, PersonalLoginWork.TASK,
                PersonalLoginWork.FREQUENCY, PersonalLoginWork.DELAY, "keep", true)
        }
        val after = manager.getWorkInfosForUniqueWork(unique).get().single()
        assertEquals(before.id, after.id)
        assertEquals(before.generation, after.generation)
        assertEquals(before.nextScheduleTimeMillis, after.nextScheduleTimeMillis)
        assertEquals(before.constraints, after.constraints)
        assertEquals(after.nextScheduleTimeMillis, CommunityBackgroundWorker.status(app)["next_at_ms"])
        assertTrue(PersonalLoginWork.read(app).registered)
        assertEquals("native-run", PersonalLoginWork.read(app).last?.runId)
        assertEquals("started", CommunityBackgroundWorker.status(app)["last_outcome"])
        assertArrayEquals(bytes, legacy.readBytes())

        CommunityBackgroundWorker.cancelPersonal(app)
        assertTrue(manager.getWorkInfosForUniqueWork(unique).get().all { it.state.isFinished })
        assertArrayEquals(bytes, legacy.readBytes())
    }

    @Test fun personalWorkStatusUsesOnlyTheCommittedLegacyGeneration() {
        val context = object : android.content.ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getSharedPreferences(name: String, mode: Int): android.content.SharedPreferences {
                check(name != "community_native_work") { "legacy prefs loader called" }
                return super.getSharedPreferences(name, mode)
            }
        }
        val base = java.io.File(app.applicationInfo.dataDir, PersonalLoginWork.LEGACY_PATH)
        val backup = java.io.File(base.path + ".bak")
        fun xml(at: Long) = """<map><string name="${PersonalLoginWork.LAST_KEY}">${PersonalLoginWork.Last("old", "executed", at).json()}</string></map>"""
        backup.writeText(xml(10))
        base.writeText(xml(20))
        repeat(2) { assertEquals(10L, CommunityBackgroundWorker.status(context)["last_at_ms"]) }
        backup.writeText("<map/>")
        assertNull("an uncommitted last result is not a fallback", CommunityBackgroundWorker.status(context)["last_at_ms"])
        backup.writeText(xml(10))
        java.io.File(app.noBackupFilesDir, "personal-login-work-v1.json").writeText(
            org.json.JSONObject().put("last", PersonalLoginWork.Last("new", "executed", 30).json().toString()).toString(),
        )
        assertEquals(30L, CommunityBackgroundWorker.status(context)["last_at_ms"])
        assertEquals(xml(10), backup.readText())
        assertEquals(xml(20), base.readText())
    }

    @Test fun personalRegistrationUpgradesTheLegacyWorkerWithoutUsingTheRestoredDefinition() {
        val manager = WorkManager.getInstance(app) as WorkManagerImpl
        val unique = PersonalLoginWork.NAME
        val legacy = PeriodicWorkRequest.Builder(LegacyCallbackWorker::class.java, 24, TimeUnit.HOURS)
            .setInitialDelay(6, TimeUnit.HOURS).build()
        manager.enqueueUniquePeriodicWork(unique, ExistingPeriodicWorkPolicy.KEEP, legacy).result.get()
        assertTrue(app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit()
            .putString(PersonalLoginWork.DEFINITION_KEY, PersonalLoginWork.DEFINITION)
            .putInt(PersonalLoginWork.SCHEMA_KEY, 1).commit())

        CommunityBackgroundWorker.schedule(app, unique, PersonalLoginWork.TASK,
            PersonalLoginWork.FREQUENCY, PersonalLoginWork.DELAY, "keep", true)

        val after = manager.getWorkInfosForUniqueWork(unique).get().single()
        assertEquals(legacy.id, after.id)
        assertEquals(1, after.generation)
        assertEquals(CommunityBackgroundWorker::class.java.name,
            manager.workDatabase.workSpecDao().getWorkSpec(after.id.toString())!!.workerClassName)
        assertTrue(PersonalLoginWork.read(app).registered)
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
