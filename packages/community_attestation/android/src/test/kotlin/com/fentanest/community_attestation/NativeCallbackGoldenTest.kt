package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.annotation.SQLiteMode
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativeCallbackGoldenTest {
    @Test fun sharedCase60UsesActualChannelEffectsAndNeverSyntheticDartJoin() {
        val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2/golden-transitions.json").isFile}
        val vectors=JSONObject(File(root,"contracts/campaign-control-v2/golden-transitions.json").readText());val scenarios=vectors.getJSONArray("scenarios")
        val scenario=(0 until scenarios.length()).map {scenarios.getJSONObject(it)}.single {it.number("caseId")==60L}
        assertEquals("native_only",scenario.text("executor"));val driver=ActualCallbackNativeGoldenDriver();val steps=scenario.getJSONArray("steps")
        for(index in 0 until steps.length()) {
            val step=steps.getJSONObject(index);val actual=driver.act(step.text("action"),step.getJSONObject("args"));val expected=step.getJSONObject("expect")
            for(key in expected.keys())assertEquals("case60/${step.text("action")}/$key",expected.get(key).toString(),actual.get(key).toString())
        }
        assertEquals(4,steps.length())
    }
}
