package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/** Issue #170: a catalog pinned by any shipped release must stay readable by intake().
 * `shipped-catalogs.json` records every catalog hash a release shipped; the native allow-list
 * must accept all of them, and the release gate (tool/check_shipped_control_catalogs.py
 * --require-current) forces the list to include the current catalog before it ships. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class ShippedControlCatalogTest {
    private fun contract(name:String):File = generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}
        .map {File(it,"contracts/campaign-control-v2")}.first {it.isDirectory}.let {File(it,name)}
    private fun shipped():JSONObject = JSONObject(contract("shipped-catalogs.json").readText())
    private fun allReadKeys():Set<String> {
        val groups=controlV2SourceEvidenceRules.getJSONObject("coverage")
            .getJSONObject("nativeReplyAggregation").getJSONObject("byReadKey")
        return groups.keys().asSequence().flatMap {key ->groups.getJSONArray(key).let {a ->(0 until a.length()).map(a::getString)}}.toSet()
    }
    private fun audit(hash:String)=NativeRecoveryAudit(canonical(
        NativeRecoveryAudit.fromStatuses(allReadKeys().associateWith {NativeHistoryRead.ABSENT}).json()
            .put("catalogSha256",hash)))
    @Test fun everyShippedCatalogIsAcceptedByIntake() {
        val shipped=shipped();assertTrue(shipped.length()>0)
        shipped.keys().forEach {release ->
            val hash=shipped.getString(release)
            assertEquals("$release catalog",64,hash.length)
            audit(hash).intake() // throws when the release catalog is neither current nor allow-listed
        }
    }
    @Test fun currentCatalogIsRecordedInShippedCatalogs() {
        val current=controlV2SourceEvidenceRules.getJSONObject("coverage").getString("catalogSha256")
        assertTrue("current catalog $current is missing from shipped-catalogs.json",
            shipped().keys().asSequence().any {shipped().getString(it)==current})
    }
    @Test fun unregisteredCatalogStillRejectsIntake() {
        assertThrows(Exception::class.java){audit("a".repeat(64)).intake()}
    }
}
