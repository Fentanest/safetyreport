package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.security.MessageDigest
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Common codec/schema integrity. Runtime transitions are separate native tests. */
@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk=[28],manifest=org.robolectric.annotation.Config.NONE)
class CampaignControlV2ContractTest {
    private fun folder():File = generateSequence(File(System.getProperty("user.dir")!!)) { it.parentFile }
        .map { File(it,"contracts/campaign-control-v2") }.first { it.isDirectory }
    private fun asset(name:String)=JSONObject(File(folder(),name).readText())
    @Test fun commonCodecBindsLaneAndExactUtf8Integer() {
        val v=asset("golden-transitions.json")
        val key=v.getString("syntheticHmacKeyHex").chunked(2).map {it.toInt(16).toByte()}.toByteArray()
        val cases=v.getJSONArray("codec");val tickets=mutableSetOf<String>()
        for(i in 0 until cases.length()) {
            val c=cases.getJSONObject(i)
            // Uses the native canonical encoder; a platform drift fails here.
            val encoded=canonical(c.opt("core") ?: c.get("value"))
            assertEquals(c.getString("name"),c.getString("canonical"),encoded)
            val bytes=encoded.toByteArray(Charsets.UTF_8)
            if(c.has("hmacSha256")) {
                val mac=Mac.getInstance("HmacSHA256").apply {init(SecretKeySpec(key,"HmacSHA256"))}
                    .doFinal(bytes).joinToString("") {"%02x".format(it)}
                assertEquals(c.getString("hmacSha256"),mac)
                val token="ct2."+base64Url(bytes)+"."+mac
                assertEquals(c.getString("ticket"),token);tickets.add(token)
            }
            if(c.has("sha256"))assertEquals(c.getString("sha256"),MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") {"%02x".format(it)})
        }
        assertEquals(2,tickets.size)
    }
    /** The native copy of x-sourceEvidenceRules (incl. coverage.catalogSha256, which the pinned native audit
     * stores and NativeRecoveryAudit.intake() requires) must equal the contract, and the contract hash must be the
     * actual catalog file hash. A stale copy makes every audit pinned under the contract hash unusable. */
    @Test fun nativeSourceEvidenceRulesEqualContractAndActualCatalog() {
        val rules=asset("schema.json").getJSONObject("x-sourceEvidenceRules")
        assertEquals(canonical(rules),canonical(controlV2SourceEvidenceRules))
        val catalog=File(folder(),rules.getJSONObject("coverage").getString("catalogFile")).readBytes()
        assertEquals(MessageDigest.getInstance("SHA-256").digest(catalog).joinToString("") {"%02x".format(it)},
            controlV2SourceEvidenceRules.getJSONObject("coverage").getString("catalogSha256"))
    }
    @Test fun exactMethodsAndSlots() {
        val s=asset("schema.json")
        assertEquals(24,s.getJSONObject("x-businessMethods").length())
        assertFalse(s.getJSONObject("x-businessMethods").has("endUnitWithOutcome"))
        assertEquals(4,s.getJSONObject("x-rules").getInt("producerSlotsPerRoot"))
        assertEquals(2,s.getJSONObject("x-rules").getInt("laneHeadsPerRoot"))
    }
    @Test fun nativeInputProjectionEqualsFrozenSchema() {
        val defs=asset("schema.json").getJSONObject("\$defs")
        controlV2Schemas.keys().forEach {name -> assertEquals(name,canonical(defs.getJSONObject(name)),canonical(controlV2Schemas.getJSONObject(name)))}
        assertEquals(asset("schema.json").getJSONObject("x-businessMethods").keys().asSequence().toSet(),controlV2BusinessLanes.keys)
    }
    interface Driver {
        fun reset(seed:JSONObject)
        fun act(action:String,args:JSONObject):JSONObject
    }
    /** Called by the v2 native integration test; never provide expected state to Driver. */
    fun runRuntimeVectors(driver:Driver,platform:String="android") {
        val v=asset("golden-transitions.json");val cases=v.getJSONArray("scenarios")
        for(i in 0 until cases.length()) {
            val c=cases.getJSONObject(i);val seed=JSONObject(v.getJSONObject("defaultSeed").toString())
            c.optJSONObject("seed")?.let {extra -> extra.keys().forEach {seed.put(it,extra.get(it))}}
            val policy=c.getJSONObject("platforms").getJSONObject(platform)
            policy.optJSONObject("seed")?.let {extra -> extra.keys().forEach {seed.put(it,extra.get(it))}}
            driver.reset(seed);val steps=policy.optJSONArray("steps") ?: c.getJSONArray("steps")
            assertTrue("unsupported is a tested policy, never a skip",steps.length()>0)
            for(j in 0 until steps.length()) {
                val st=steps.getJSONObject(j);val actual=driver.act(st.getString("action"),st.getJSONObject("args"))
                val expected=st.getJSONObject("expect")
                expected.keys().forEach { k -> assertEquals(c.getString("name")+"/"+k,expected.get(k).toString(),actual.get(k).toString()) }
            }
        }
    }
}
