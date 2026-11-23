package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class CampaignHostArtifactTest {
    private fun root()=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"test/native/android_campaign_host/host-inputs.json").isFile}
    @Test fun currentArtifactMatchesAllCompiledInputsAndFrozenAssets() {assertTrue(CampaignHostArtifact.requireCurrent(root()).isFile)}
    @Test fun staleSourceAndTamperedJarFailBeforeAnyChildIsLaunched() {
        val root=root();val original=CampaignHostArtifact.requireCurrent(root()).parentFile!!
        val fixture=Files.createTempDirectory("stale-host-proof-").toFile();val out=File(fixture,"artifact").also {it.mkdirs()}
        try {
            for(name in listOf("control-v2-host.jar","build-manifest.json"))File(original,name).copyTo(File(out,name))
            val manifest=JSONObject(File(out,"build-manifest.json").readText()).getJSONObject("sources")
            manifest.keys().forEach {name ->File(fixture,name).also {it.parentFile.mkdirs();File(root,name).copyTo(it)}}
            assertTrue(CampaignHostArtifact.requireCurrent(fixture,out).isFile)
            val source=File(fixture,"packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignLedger.kt")
            val originalBytes=source.readBytes();source.appendText("\n// synthetic stale source\n")
            val stale=assertThrows(IllegalStateException::class.java){CampaignHostArtifact.requireCurrent(fixture,out)}
            assertTrue(stale.message!!.contains("stale native host source"));source.writeBytes(originalBytes)
            File(out,"control-v2-host.jar").appendBytes(byteArrayOf(1))
            val corrupt=assertThrows(IllegalStateException::class.java){CampaignHostArtifact.requireCurrent(fixture,out)}
            assertTrue(corrupt.message!!.contains("jar bytes differ"))
        }finally {fixture.deleteRecursively()}
    }
    @Test fun missingManifestCannotSilentlyUseALegacyJar() {
        val fixture=Files.createTempDirectory("missing-host-proof-").toFile()
        try {
            File(fixture,"control-v2-host.jar").writeBytes(byteArrayOf(1))
            val missing=assertThrows(IllegalStateException::class.java){CampaignHostArtifact.requireCurrent(root(),fixture)}
            assertTrue(missing.message!!.contains("missing native host artifact/source manifest"))
        }finally {fixture.deleteRecursively()}
    }
}
