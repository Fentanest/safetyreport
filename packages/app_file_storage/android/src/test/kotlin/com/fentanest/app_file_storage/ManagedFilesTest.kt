package com.fentanest.app_file_storage

import android.Manifest
import android.app.Application
import android.os.Environment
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
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 33], shadows = [RealLstatShadow::class, RealPosixLstatShadow::class])
class ManagedFilesTest {
    private lateinit var app: Application
    private lateinit var documents: File
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        val external = File(app.cacheDir, "managed-external").apply { mkdirs() }
        ShadowEnvironment.setExternalStorageDirectory(external.toPath())
        ShadowEnvironment.setExternalStoragePublicDirectory(external.toPath())
        documents = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), "mysafetyreport").apply { mkdirs() }
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
    }
    @Test fun deletesOnlyRawCopiesAndCurrentFlavorExportFiles() {
        val raw = File(app.filesDir, "raw_details/report.json").apply { parentFile!!.mkdirs(); writeText("{}") }
        val backup = File(documents, "backup.db").apply { writeText("export copy") }
        ManagedFiles.remove(app, raw.path, "mysafetyreport")
        ManagedFiles.remove(app, backup.path, "mysafetyreport")
        assertFalse(raw.exists()); assertFalse(backup.exists())
        val live = File(app.noBackupFilesDir, "live.db").apply { writeText("keep") }
        try { ManagedFiles.remove(app, live.path, "mysafetyreport"); fail("live app DB is not managed export data") }
        catch (_: IllegalArgumentException) { }
        assertEquals("keep", live.readText())
    }
    @Test fun linkDeletionDoesNotFollowTheTargetAndDirectoriesAreProtected() {
        val outside = File(app.cacheDir, "keep").apply { writeText("preserve") }
        val link = File(documents, "link")
        Files.createSymbolicLink(link.toPath(), outside.toPath())
        ManagedFiles.remove(app, link.path, "mysafetyreport")
        assertFalse(Files.exists(link.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))
        assertEquals("preserve", outside.readText())
        try { ManagedFiles.remove(app, documents.path, "mysafetyreport"); fail("root must survive") }
        catch (_: IllegalArgumentException) { }
        assertTrue(documents.isDirectory)
    }
    @Test @Config(sdk = [24, 28]) fun deniedLegacyPermissionKeepsThePublicFile() {
        val file = File(documents, "backup.db").apply { writeText("keep") }
        shadowOf(app).denyPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        try { ManagedFiles.remove(app, file.path, "mysafetyreport"); fail("permission required") }
        catch (_: SecurityException) { }
        assertEquals("keep", file.readText())
    }
}
