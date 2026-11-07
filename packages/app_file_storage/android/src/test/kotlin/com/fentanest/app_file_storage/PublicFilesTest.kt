package com.fentanest.app_file_storage

import android.app.Application
import android.Manifest
import android.content.pm.ProviderInfo
import android.os.Bundle
import android.os.Environment
import androidx.core.content.FileProvider
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowEnvironment
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 30, 33])
class PublicFilesTest {
    private lateinit var app: Application
    private lateinit var source: File
    private lateinit var folder: File
    @Before fun setup() {
        // Robolectric resets external storage between tests; AndroidX retains
        // its authority cache. Reset that test-only cache to the current root.
        val cache = FileProvider::class.java.getDeclaredField("sCache").apply { isAccessible = true }
        (cache.get(null) as MutableMap<*, *>).clear()
        app = RuntimeEnvironment.getApplication()
        val external = File(app.cacheDir, "external-root").apply { mkdirs() }.toPath()
        ShadowEnvironment.setExternalStorageDirectory(external)
        ShadowEnvironment.setExternalStoragePublicDirectory(external)
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        val info = ProviderInfo().apply {
            name = FileProvider::class.java.name
            authority = "${app.packageName}.exports"
            packageName = app.packageName
            exported = false
            grantUriPermissions = true
            metaData = Bundle().apply { putInt("android.support.FILE_PROVIDER_PATHS", R.xml.app_file_storage_paths) }
        }
        shadowOf(app.packageManager).addOrUpdateProvider(info)
        source = File(app.cacheDir, "fixture.db").apply { writeBytes(byteArrayOf(1, 2, 3, 0, -1)) }
        folder = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), "mysafetyreport")
        folder.deleteRecursively()
    }

    @Test fun directPublicationKeepsExistingNamesAndLeavesNoTmpOrEmptyFiles() {
        folder.mkdirs()
        val existing = File(folder, "fixture.db").apply { writeText("previous") }
        val result = PublicFiles.publish(app, source, source.name, "Documents/mysafetyreport/")
        assertEquals("fixture_2.db", result["filename"])
        assertEquals("Documents/mysafetyreport/", result["location"])
        assertEquals(false, result["downloads"])
        assertArrayEquals(source.readBytes(), File(folder, "fixture_2.db").readBytes())
        assertEquals("previous", existing.readText())
        assertFalse(folder.listFiles()!!.any { it.extension == "tmp" || it.length() == 0L })
        assertTrue((result["uri"] as String).startsWith("content://"))
    }

    @Test fun failedInputCopyRemovesItsTmpWithoutTouchingExistingFiles() {
        folder.mkdirs()
        File(folder, "keep.db").writeText("keep")
        source.delete()
        try {
            PublicFiles.publish(app, source, "new.db", "Documents/mysafetyreport/")
            fail("source is missing")
        } catch (_: PublicFiles.LocationRequired) { }
        assertEquals(listOf("keep.db"), folder.listFiles()!!.filter { it.isFile }.map { it.name })
        assertEquals("keep", File(folder, "keep.db").readText())
    }

    @Test fun legacyRawCleanupRequiresACompleteSameNameObjectAndNeverTouchesJson() {
        val raw = File(folder, "raw_details").apply { mkdirs() }
        val originals = mapOf("good" to "{\"result\":{}}", "broken" to "{", "array" to "[]")
        originals.forEach { (id, value) -> File(raw, "$id.json").writeText(value) }
        for (id in listOf("good", "broken", "array", "missing")) File(raw, "$id.json.tmp").writeText("recovery")
        PublicFiles.cleanupLegacyRaw(app, "mysafetyreport")
        assertFalse(File(raw, "good.json.tmp").exists())
        for (id in listOf("broken", "array", "missing")) assertEquals("recovery", File(raw, "$id.json.tmp").readText())
        originals.forEach { (id, value) -> assertEquals(value, File(raw, "$id.json").readText()) }
    }

    @Test @Config(sdk = [24, 28]) fun legacyPermissionDeniedCreatesNothingAndNeverFallsBack() {
        shadowOf(app).denyPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        try {
            PublicFiles.publish(app, source, source.name, "Documents/mysafetyreport/")
            fail("permission is missing")
        } catch (error: PublicFiles.LocationRequired) { assertTrue(error.cause is SecurityException) }
        assertFalse(folder.exists())
    }

    @Test @Config(sdk = [30, 33]) fun newerAndroidDoesNotRequireLegacyPermission() {
        shadowOf(app).denyPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        PublicFiles.publish(app, source, source.name, "Documents/mysafetyreport/")
        assertArrayEquals(source.readBytes(), File(folder, source.name).readBytes())
    }
}
