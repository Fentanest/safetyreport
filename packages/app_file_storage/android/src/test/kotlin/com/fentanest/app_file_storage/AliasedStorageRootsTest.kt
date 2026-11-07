package com.fentanest.app_file_storage

import android.Manifest
import android.app.Application
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ProviderInfo
import android.os.Bundle
import android.os.Environment
import android.net.Uri
import org.robolectric.shadows.ShadowContentResolver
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
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 33], shadows = [RealLstatShadow::class, RealPosixLstatShadow::class])
class AliasedStorageRootsTest {
    private lateinit var app: Application
    private lateinit var aliased: Context
    private lateinit var real: File
    private lateinit var alias: File

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        real = File(app.cacheDir, "real-private").apply { mkdirs() }
        alias = File(app.cacheDir, "private-alias")
        Files.createSymbolicLink(alias.toPath(), real.toPath())
        for (name in listOf("files", "cache", "no-backup")) File(real, name).mkdirs()
        aliased = object: ContextWrapper(app) {
            override fun getFilesDir() = File(alias, "files")
            override fun getCacheDir() = File(alias, "cache")
            override fun getNoBackupFilesDir() = File(alias, "no-backup")
        }
    }

    @Test fun privateRootsBelowAliasSupportAtomicWriteCopyRecoveryAndRemoval() {
        for (root in listOf(aliased.filesDir, aliased.cacheDir, aliased.noBackupFilesDir)) {
            val directory = PrivateFiles.ensureDirectory(aliased, File(root, "raw_details").path)
            val target = File(root, "raw_details/report.json")
            assertEquals(File(root.canonicalFile, "raw_details"), directory.canonicalFile)
            PrivateFiles.write(aliased, target.path, "{}".toByteArray(), true)
            File(target.path + ".tmp").writeText("legacy")
            PrivateFiles.write(aliased, target.path, "{\"new\":true}".toByteArray(), true)
            assertFalse(File(target.path + ".tmp").exists())
            val copied = File(root, "copied.json")
            PrivateFiles.copy(aliased, target, copied.path)
            assertEquals(target.readText(), copied.readText())
            PrivateFiles.remove(aliased, copied.path, false)
            PrivateFiles.remove(aliased, File(root, "raw_details").path, true)
            assertFalse(copied.exists())
            assertFalse(target.exists())
        }
    }

    @Test fun linksBelowTheTrustedPrivateRootStayRejectedAndRecursiveRemovalDoesNotFollowThem() {
        val root = aliased.filesDir
        val outside = File(app.cacheDir, "outside").apply { mkdirs() }
        val keep = File(outside, "keep").apply { writeText("preserve") }
        val link = File(root, "link")
        Files.createSymbolicLink(link.toPath(), outside.toPath())
        try { PrivateFiles.write(aliased, File(link, "bad").path, byteArrayOf(1), false); fail("child link must be rejected") }
        catch (_: IllegalArgumentException) { }
        assertEquals("preserve", keep.readText())
        val inside = File(root, "inside").apply { mkdirs() }
        val innerLink = File(root, "inner-link")
        Files.createSymbolicLink(innerLink.toPath(), inside.toPath())
        try { PrivateFiles.write(aliased, File(innerLink, "bad").path, byteArrayOf(1), false); fail("in-root child link must be rejected") }
        catch (_: IllegalArgumentException) { }
        assertFalse(File(inside, "bad").exists())
        val owned = File(root, "owned").apply { mkdirs() }
        Files.createSymbolicLink(File(owned, "child-link").toPath(), outside.toPath())
        PrivateFiles.remove(aliased, owned.path, true)
        assertFalse(owned.exists())
        assertEquals("preserve", keep.readText())
    }

    @Test fun publicRootBelowAliasPublishesAndCleansOnlyItsOwnStagingFiles() {
        val realExternal = File(app.cacheDir, "real-external").apply { mkdirs() }
        val externalAlias = File(app.cacheDir, "external-alias")
        Files.createSymbolicLink(externalAlias.toPath(), realExternal.toPath())
        ShadowEnvironment.setExternalStorageDirectory(externalAlias.toPath())
        ShadowEnvironment.setExternalStoragePublicDirectory(externalAlias.toPath())
        val cache = FileProvider::class.java.getDeclaredField("sCache").apply { isAccessible = true }
        (cache.get(null) as MutableMap<*, *>).clear()
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        val providerInfo = ProviderInfo().apply {
            name = FileProvider::class.java.name; authority = "${app.packageName}.exports"
            packageName = app.packageName; exported = false; grantUriPermissions = true
            metaData = Bundle().apply { putInt("android.support.FILE_PROVIDER_PATHS", R.xml.app_file_storage_paths) }
        }
        shadowOf(app.packageManager).addOrUpdateProvider(providerInfo)
        val provider = FileProvider().apply { attachInfo(app, providerInfo) }
        ShadowContentResolver.registerProviderInternal(providerInfo.authority, provider)
        val folder = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), "mysafetyreport").apply { mkdirs() }
        File(folder, ".app-file-storage").mkdirs()
        File(folder, ".app-file-storage/public-123abc.part").writeText("interrupted")
        val existing = File(folder, "fixture.db").apply { writeText("existing") }
        val source = File(aliased.cacheDir, "fixture.db").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        val result = PublicFiles.publish(aliased, PublicFiles.source(aliased, source.path), source.name, "Documents/mysafetyreport/")
        val publishedUri = Uri.parse(result["uri"] as String)
        assertArrayEquals(source.readBytes(), app.contentResolver.openInputStream(publishedUri)!!.use { it.readBytes() })
        assertEquals(source.length(), app.contentResolver.openFileDescriptor(publishedUri, "r")!!.use { it.statSize })
        assertEquals("fixture_2.db", result["filename"])
        assertArrayEquals(source.readBytes(), File(folder, "fixture_2.db").readBytes())
        assertEquals("existing", existing.readText())
        assertFalse(File(folder, ".app-file-storage/public-123abc.part").exists())
    }
}
