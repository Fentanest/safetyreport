package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File

@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk=[28],manifest=org.robolectric.annotation.Config.NONE)
class RecoveryColdOwnerGoldenTest {
    @Test fun nativeCase51ExecutesActualColdOwnerEngineTtlAndProcessExitSteps() {
        val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2/golden-transitions.json").isFile}
        val v=JSONObject(File(root,"contracts/campaign-control-v2/golden-transitions.json").readText());val all=v.getJSONArray("scenarios")
        val scenario=(0 until all.length()).map {all.getJSONObject(it)}.single {it.number("caseId")==51L}
        assertEquals("native_only",scenario.text("executor"));val steps=scenario.getJSONArray("steps")
        RecoveryColdOwnerGoldenDriver().use {driver ->for(i in 0 until steps.length()) {
            val step=steps.getJSONObject(i);val result=driver.act(step.text("action"),step.getJSONObject("args"));val expected=step.getJSONObject("expect")
            expected.keys().forEach {key ->assertEquals("case51/${step.text("action")}/$key",expected.get(key).toString(),result.get(key).toString())}
        }}
        assertEquals(4,steps.length())
    }
}
