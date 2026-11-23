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
    /**
     * Native golden cases that 2.7.6 does not implement yet, by user decision D324 (2026-11-17): the D221 automatic
     * recovery (its later part) moved to the next version. Coordinator decision D326: they stay in the run and must
     * report exactly NOT_IMPLEMENTED; every other native case must pass. This is the ONLY place that lists them.
     *
     * Must be EMPTY when the next-version line that implements D221 (`feat/case48-recovery-cuts`, golden 28/28) is
     * merged: a listed case that passes fails this test with "remove it from the list".
     */
    private val deferredByD324:Map<Long,String> = mapOf(
        // Measured at 59f2cb5a with every case run to its end: 25/28 pass; exactly these three are not implemented.
        // Cases 51 and 60 (also D221 draft) pass and are therefore NOT listed.
        48L to "D324, next version: D221 recovery durable cut points (native executor K2 after K1a/K1b)",
        55L to "D324, next version: D221 recovery session challenge and approval reply loss",
        57L to "D324, next version: D221 recovery unknown continuity / file inventory preserves Fault",
    )

    private sealed class CaseResult {
        object Pass:CaseResult() {override fun toString()="Pass"}
        data class NotImplemented(val at:String):CaseResult()
        data class Fail(val message:String):CaseResult()
    }

    private class NotImplemented(val at:String):RuntimeException(at)

    @Test fun allTwentyEightNativeAssignmentsExecuteActualRuntime() {
        val v=vectors();val scenarios=v.getJSONArray("scenarios")
        val native=(0 until scenarios.length()).map {scenarios.getJSONObject(it)}.filter {it.text("executor")=="native_only"}
        assertEquals(28,native.size)
        // The deferred list may only name native D221 golden cases.
        for((caseId,why) in deferredByD324) {
            val scenario=native.firstOrNull {it.number("caseId")==caseId}
            assertNotNull("deferred case $caseId is not a native_only golden case",scenario)
            assertTrue("deferred case $caseId is not a D221 case: ${scenario!!.optString("evidenceBoundary")}",
                scenario.optString("evidenceBoundary").startsWith("D221 draft"))
            assertTrue("deferred case $caseId must say why: $why",why.contains("D324"))
        }
        // Every native case runs to its end, even after an earlier case is not implemented or fails.
        val results=linkedMapOf<Long,CaseResult>()
        for(scenario in native) {
            val caseId=scenario.number("caseId")
            results[caseId]=try {runCase(v,scenario);CaseResult.Pass}
                catch(e:NotImplemented) {CaseResult.NotImplemented(e.at)}
                catch(e:Throwable) {CaseResult.Fail("${e::class.java.simpleName}: ${e.message}")}
            println("native case $caseId: ${results[caseId]}")
        }
        val problems=results.mapNotNull {(caseId,result) ->
            val deferred=deferredByD324[caseId]
            when {
                deferred==null && result is CaseResult.Pass -> null
                deferred==null && result is CaseResult.NotImplemented -> "case $caseId NOT_IMPLEMENTED at ${result.at} but not in deferredByD324"
                deferred==null -> "case $caseId failed: ${(result as CaseResult.Fail).message}"
                result is CaseResult.NotImplemented -> null
                result is CaseResult.Pass -> "case $caseId is listed in deferredByD324 ($deferred) but now passes: remove it from the list"
                else -> "case $caseId is listed in deferredByD324 ($deferred) but failed instead of NOT_IMPLEMENTED: ${(result as CaseResult.Fail).message}"
            }
        }
        val passed=results.values.count {it is CaseResult.Pass}
        val notImplemented=results.filterValues {it is CaseResult.NotImplemented}.keys
        println("native golden: PASS $passed/28, NOT_IMPLEMENTED (D324) ${notImplemented.toList()}")
        assertTrue(problems.joinToString("\n"),problems.isEmpty())
        assertEquals(28-deferredByD324.size,passed)
    }

    private fun runCase(v:JSONObject,scenario:JSONObject) {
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
                    throw NotImplemented("${step.text("action")}")
                }
                expected.keys().forEach {key ->assertEquals("case ${scenario.number("caseId")}/${step.text("action")}/$key",expected.get(key).toString(),actual.get(key).toString())}
            }
        }finally {driver?.close();barrierDriver?.close();processDriver?.close();corruptDriver?.close();coldOwnerDriver?.close()}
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
