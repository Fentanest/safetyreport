package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

/** Transport golden paths against the actual v2 implementation/SQLite, with real native-issued credentials.
 * Seed identities are translated to the native attachment; expected projections never enter the driver. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignV2TransportGoldenTest {
    private fun asset():JSONObject {
        val root=generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}.first {File(it,"contracts/campaign-control-v2/golden-transitions.json").isFile}
        return JSONObject(File(root,"contracts/campaign-control-v2/golden-transitions.json").readText())
    }
    @Test fun tenTransportGoldenScenariosRunRealNativeStateTransitions() {
        val vectors=asset();val scenarios=vectors.getJSONArray("scenarios")
        val implemented=setOf("normal_stage_execute_consume_ack","lost_reply_replay_no_grant","lost_ack_retry","rollback_no_cursor_advance",
            "gap_and_other_nonce","old_v1_rpc_rejected","gc_replay_retired_never_reexecutes","lane_bound_ticket_cannot_cross_consume",
            "native_producer_advances_before_first_dart_intent","other_producer_wins_between_snapshot_and_stage")
        var executed=0
        for(i in 0 until scenarios.length()) {
            val scenario=scenarios.getJSONObject(i)
            if(scenario.text("name") !in implemented)continue // explicitly scoped transport suite; full runtime gate remains separate
            val seed=JSONObject(vectors.getJSONObject("defaultSeed").toString())
            scenario.optJSONObject("seed")?.let {extra ->extra.keys().forEach {seed.put(it,extra.get(it))}}
            val policy=scenario.getJSONObject("platforms").getJSONObject("android")
            val steps=policy.optJSONArray("steps") ?: scenario.getJSONArray("steps")
            CampaignV2GoldenDriver(vectors).use {driver ->
                driver.reset(seed)
                for(j in 0 until steps.length()) {
                    val step=steps.getJSONObject(j)
                    val actual=driver.act(step.text("action"),step.getJSONObject("args"))
                    val expected=step.getJSONObject("expect")
                    expected.keys().forEach {key ->assertEquals(scenario.text("name")+"/"+j+"/"+key,expected.get(key).toString(),actual.get(key).toString())}
                }
            }
            executed++
        }
        assertEquals(10,executed)
    }

}
