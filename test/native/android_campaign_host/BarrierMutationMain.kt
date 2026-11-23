package com.fentanest.community_attestation

import org.json.JSONObject
import java.io.File

/** Assertion runner outside the adapter. Contract expectations never enter the driver. */
object BarrierMutationMain {
    @JvmStatic fun main(args:Array<String>) {
        val vectors=JSONObject(File(args[0]).readText());val scenarios=vectors.getJSONArray("scenarios")
        var total=0;var failed=0
        for(i in 0 until scenarios.length()) {
            val scenario=scenarios.getJSONObject(i)
            if(scenario.number("caseId") !in 30L..35L)continue
            total++
            try {
                BarrierNativeGoldenDriver().use {driver ->
                    val steps=scenario.getJSONArray("steps")
                    for(j in 0 until steps.length()) {
                        val step=steps.getJSONObject(j);val actual=driver.act(step.text("action"),step.getJSONObject("args"));val expected=step.getJSONObject("expect")
                        expected.keys().forEach {key ->check(actual.get(key).toString()==expected.get(key).toString()) {"${step.text("action")}/$key actual=${actual.get(key)} expected=${expected.get(key)}"}}
                    }
                }
                println("case=${scenario.number("caseId")} PASS")
            }catch(e:Exception){failed++;println("case=${scenario.number("caseId")} FAIL ${e.javaClass.simpleName}: ${e.message}")}
        }
        check(total==6);check(failed==0) {"$failed/$total barrier cases failed"}
    }
}
