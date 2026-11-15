package com.fentanest.community_attestation

import android.content.Context
import androidx.work.*
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.concurrent.TimeUnit

/** Executes every assigned native case; Dart/integration actors are not synthesized here. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@org.robolectric.annotation.LooperMode(org.robolectric.annotation.LooperMode.Mode.PAUSED)
class CampaignNativeGoldenTest {
    private fun vectors():JSONObject {
        val root=generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}.first {File(it,"contracts/campaign-control-v2/golden-transitions.json").isFile}
        return JSONObject(File(root,"contracts/campaign-control-v2/golden-transitions.json").readText())
    }
    @Test fun allTwentyEightNativeAssignmentsExecuteActualRuntime() {
        val v=vectors();val scenarios=v.getJSONArray("scenarios");var executed=0
        assertEquals(28,(0 until scenarios.length()).count {scenarios.getJSONObject(it).text("executor")=="native_only"})
        for(i in 0 until scenarios.length()) {
            val scenario=scenarios.getJSONObject(i)
            if(scenario.text("executor")!="native_only")continue // owner selection, not skipping an assigned case
            val policy=scenario.getJSONObject("platforms").getJSONObject("android")
            val steps=policy.optJSONArray("steps") ?: scenario.getJSONArray("steps")
            val seed=JSONObject(v.getJSONObject("defaultSeed").toString())
            scenario.optJSONObject("seed")?.let {extra ->extra.keys().forEach {seed.put(it,extra.get(it))}}
            policy.optJSONObject("seed")?.let {extra ->extra.keys().forEach {seed.put(it,extra.get(it))}}
            val platformOnly=scenario.number("caseId")==14L
            val barrierDriver=if(scenario.number("caseId") in 30L..35L)BarrierNativeGoldenDriver() else null
            val processDriver=if(scenario.number("caseId")==38L)BarrierProcessScenario() else null
            val corruptDriver=if(scenario.number("caseId") in setOf(42L,45L))CorruptNativeGoldenDriver() else null
            val callbackDriver=if(scenario.number("caseId")==60L)ActualCallbackNativeGoldenDriver() else null
            val coldOwnerDriver=if(scenario.number("caseId")==51L)RecoveryColdOwnerGoldenDriver() else null
            val driver=if(platformOnly || barrierDriver!=null || processDriver!=null || corruptDriver!=null || callbackDriver!=null || coldOwnerDriver!=null)null else CampaignV2GoldenDriver(v).also {it.reset(seed)}
            try {
                for(j in 0 until steps.length()) {
                    val step=steps.getJSONObject(j)
                    val actual=if(platformOnly)deliverRemovedVariants(step.getJSONObject("args")) else barrierDriver?.act(step.text("action"),step.getJSONObject("args")) ?: processDriver?.act(step.text("action"),step.getJSONObject("args")) ?: corruptDriver?.act(step.text("action"),step.getJSONObject("args")) ?: callbackDriver?.act(step.text("action"),step.getJSONObject("args")) ?: coldOwnerDriver?.act(step.text("action"),step.getJSONObject("args")) ?: driver!!.act(step.text("action"),step.getJSONObject("args"))
                    val expected=step.getJSONObject("expect")
                    if(actual.optString("error")=="Unsupported" && !expected.has("error")) {
                        fail("NOT_IMPLEMENTED native case ${scenario.number("caseId")}/${step.text("action")}; completed=$executed/28, remaining cases NOT_RUN")
                    }
                    expected.keys().forEach {key ->assertEquals("case ${scenario.number("caseId")}/${step.text("action")}/$key",expected.get(key).toString(),actual.get(key).toString())}
                }
            }finally {driver?.close();barrierDriver?.close();processDriver?.close();corruptDriver?.close();coldOwnerDriver?.close()}
            executed++
            println("native case ${scenario.number("caseId")}: PASS ($executed/28)")
        }
        assertEquals(28,executed)
    }
    private fun deliverRemovedVariants(args:JSONObject):JSONObject {
        val app=RuntimeEnvironment.getApplication()
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
        val manager=WorkManager.getInstance(app)
        fun workCount()=manager.getWorkInfos(WorkQuery.Builder.fromStates(WorkInfo.State.values().toList()).build()).get().size
        fun files()=app.noBackupFilesDir.walkTopDown().filter {it.isFile}.associate {it.relativeTo(app.noBackupFilesDir).path to digest(it.readBytes().joinToString(","))}
        val beforeFiles=files();val beforeWork=workCount();var gets=0;var logs=0;var starts=0;var retries=0
        val oldGet=CampaignControl.beforeGetForTest;val oldLog=CommunityBackgroundWorker.recordObserverForTest;val oldEngine=CommunityBackgroundWorker.engineFactoryForTest
        CampaignControl.beforeGetForTest={gets++};CommunityBackgroundWorker.recordObserverForTest={logs++}
        CommunityBackgroundWorker.engineFactoryForTest={starts++;throw AssertionError("retired worker must not construct an engine")}
        try {
            val variants=args.getJSONArray("variants")
            for(i in 0 until variants.length()) {
                val state=variants.getString(i)
                val data=if(state=="missing_input")Data.EMPTY else Data.Builder().putString("task","community-campaign-wake").putString("requestUuid",if(state=="corrupt")"malformed" else uuid())
                    .putString("ledgerEpoch",uuid()).putString("intentId",uuid()).putLong("seq",1L).putString("state",state).build()
                val builders=listOf(
                    TestListenableWorkerBuilder.from(app,CampaignWakeWorker::class.java).setInputData(data).build(),
                    TestListenableWorkerBuilder.from(app,CampaignControlRecoveryWorker::class.java).setInputData(data).build(),
                    TestListenableWorkerBuilder.from(app,CommunityBackgroundWorker::class.java).setInputData(Data.Builder().putString("task","community-campaign-wake").build()).build())
                for(worker in builders) {
                    val result=worker.startWork().get(10,TimeUnit.SECONDS)
                    if(result is ListenableWorker.Result.Retry)retries++
                    assertTrue(result is ListenableWorker.Result.Success)
                    worker.onStopped() // stop cannot add a retired-work log or initialize control either
                }
            }
            assertEquals(beforeFiles,files())
            val scheduled=workCount()-beforeWork
            return obj("productBodyCount" to starts,"controlGetCount" to gets,"controlBootstrapCount" to gets,
                "controlRowsCreated" to if(beforeFiles==files())0 else 1,"appWorkLogRowsCreated" to logs,"retryCount" to retries,"newWorkScheduled" to scheduled)
        }finally {CampaignControl.beforeGetForTest=oldGet;CommunityBackgroundWorker.recordObserverForTest=oldLog;CommunityBackgroundWorker.engineFactoryForTest=oldEngine}
    }
}
