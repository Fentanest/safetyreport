package com.fentanest.mysafetyreport

import android.app.Application
import android.app.DownloadManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.MediaStore
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowContentResolver
import java.io.File
import java.io.FileNotFoundException

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [29])
class DbExportLocationTest {
    private lateinit var context: Application
    private lateinit var provider: ExportProvider
    private lateinit var source: File

    @Before fun setup() {
        context = RuntimeEnvironment.getApplication()
        provider = ExportProvider(File(context.cacheDir, "published").apply { mkdirs() })
        provider.attachInfo(context, ProviderInfo().apply { authority = "media"; exported = true })
        ShadowContentResolver.registerProviderInternal("media", provider)
        source = File(context.cacheDir, "backup_data_1234567890123.db").apply {
            writeBytes(byteArrayOf(0, 1, 2, 127, -1))
        }
    }

    @Test fun databaseSourceRejectsOtherExtensionsWhileGenericExportsStillWork() {
        val text = File(context.cacheDir, "fixture.txt").apply { writeText("generic export") }
        try { DbExportLocation.source(context, text.path); fail("DB extension is required") }
        catch (_: IllegalArgumentException) { }
        assertEquals(text.canonicalFile, com.fentanest.app_file_storage.PublicFiles.source(context, text.path))
        assertEquals(source.canonicalFile, DbExportLocation.source(context, source.path))
    }

    @Test fun documentsAndStagingPublishCompleteBytesAndReturnProviderMetadata() {
        for (directory in listOf("Documents/mysafetyreport/", "Documents/mysafetyreport-staging/")) {
            val result = DbExportLocation.publish(context, source, source.name, directory)
            assertEquals(MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), provider.collection)
            assertEquals(directory, provider.inserted!!.getAsString(MediaStore.MediaColumns.RELATIVE_PATH))
            assertEquals(1, provider.inserted!!.getAsInteger(MediaStore.MediaColumns.IS_PENDING))
            assertEquals(0, provider.completed!!.getAsInteger(MediaStore.MediaColumns.IS_PENDING))
            assertArrayEquals(source.readBytes(), provider.current!!.readBytes())
            assertEquals("provider-renamed.db", result["filename"])
            assertEquals(directory, result["location"])
            assertEquals(true, result["downloads"]) // Existing MediaStore channel flag.
        }
        assertTrue(provider.deleted.isEmpty())
    }

    @Test fun failedCopyOrFinalizeRemovesOnlyNewItemAndPreservesExistingBackup() {
        val old = File(provider.root, "old.db").apply { writeText("existing backup") }
        for (failCopy in listOf(true, false)) {
            provider.failCopy = failCopy
            provider.failFinalize = !failCopy
            try {
                DbExportLocation.publish(context, source, source.name, "Documents/mysafetyreport/")
                fail("A failed export must not be reported as complete")
            } catch (e: Exception) {
                if (failCopy) {
                    assertTrue(e.cause is FileNotFoundException)
                    assertNull(provider.completed)
                } else {
                    assertTrue(e.cause is IllegalStateException)
                    assertNotNull(provider.completed)
                }
            }
            assertFalse(provider.current!!.exists())
            assertEquals("existing backup", old.readText())
        }
        assertEquals(2, provider.deleted.size)
        assertTrue(source.exists())
    }

    @Test fun documentsInsertionFailureDoesNotRetryAnotherFolder() {
        for (throws in listOf(false, true)) {
            provider.rejectDocuments = true
            provider.throwOnInsert = throws
            val before = provider.insertCalls
            try {
                DbExportLocation.publish(context, source, source.name, "Documents/mysafetyreport/")
                fail("Documents failure needs user choice")
            } catch (_: com.fentanest.app_file_storage.PublicFiles.LocationRequired) { }
            assertEquals(before + 1, provider.insertCalls)
            assertTrue(source.exists())
        }
    }

    @Test fun explicitlySelectedDownloadsReturnsItsRealLocationAndCompleteBytes() {
        provider.rejectDocuments = true
        val result = DbExportLocation.publish(context, source, source.name, "Download/mysafetyreport/")
        assertEquals(1, provider.insertCalls)
        assertEquals("Download/mysafetyreport/", result["location"])
        assertArrayEquals(source.readBytes(), provider.current!!.readBytes())
        assertTrue(provider.deleted.isEmpty())
    }

    @Test fun failedPublishLogsOnlyFixedCauseWithoutPrivatePathOrExceptionMessage() {
        provider.failCopy = true
        try {
            DbExportLocation.publish(context, source, source.name, "Documents/mysafetyreport/")
            fail("A failed copy cannot complete")
        } catch (_: com.fentanest.app_file_storage.PublicFiles.LocationRequired) { }
        val logs = ShadowLog.getLogsForTag("SR_DB_EXPORT").map { it.msg }
        assertTrue(logs.contains("failed step=publish code=file_io"))
        assertFalse(logs.joinToString().contains(source.path))
        assertFalse(logs.joinToString().contains("copy failed"))
    }

    @Test fun invalidDirectoryIsRejectedBeforeInserting() {
        for (directory in listOf("Documents/../other/", "Documents/other/")) {
            try {
                DbExportLocation.publish(context, source, source.name, directory)
                fail("Unexpected export destination")
            } catch (_: Exception) { }
        }
        assertNull(provider.inserted)
    }

    @Test fun documentsLocationWithoutRealFolderOpensNothingAndLegacyDownloadsStillOpenDownloads() {
        val documents = DbExportLocation.locationIntent(context, Uri.parse("content://media/external/file/1"), true)
        assertNull(documents)
        assertFalse(DbExportLocation.open(context, Uri.parse("content://media/external/file/1"), true, "location"))
        val legacy = DbExportLocation.locationIntent(context, Uri.parse("content://media/external/downloads/1"), true)
        assertEquals(DownloadManager.ACTION_VIEW_DOWNLOADS, legacy!!.action)
        val safUri = Uri.parse("content://test.documents/document/selected")
        val saf = DbExportLocation.locationIntent(context, safUri, false)
        assertEquals(Intent.ACTION_OPEN_DOCUMENT, saf!!.action)
        assertEquals(safUri, saf.getParcelableExtra<Uri>(DocumentsContract.EXTRA_INITIAL_URI))
    }

    class ExportProvider(val root: File) : ContentProvider() {
        var collection: Uri? = null
        var inserted: ContentValues? = null
        var completed: ContentValues? = null
        var current: File? = null
        var rejectDocuments = false
        var rejectDownloads = false
        var throwOnInsert = false
        var insertCalls = 0
        var failCopy = false
        var failFinalize = false
        val deleted = mutableListOf<Uri>()
        private var nextId = 0
        override fun onCreate() = true
        override fun getType(uri: Uri) = "application/octet-stream"
        override fun insert(uri: Uri, values: ContentValues?): Uri? {
            insertCalls++
            val path = values!!.getAsString(MediaStore.MediaColumns.RELATIVE_PATH)
            if ((rejectDocuments && path.startsWith("Documents/")) ||
                (rejectDownloads && path.startsWith("Download/"))) {
                if (throwOnInsert) throw IllegalArgumentException("synthetic unsupported folder")
                return null
            }
            collection = uri
            inserted = ContentValues(values!!)
            completed = null
            current = File(root, "${++nextId}.db").apply { createNewFile() }
            return Uri.withAppendedPath(uri, nextId.toString())
        }
        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            if (failCopy && mode == "w") throw FileNotFoundException("copy failed")
            return ParcelFileDescriptor.open(current!!, ParcelFileDescriptor.parseMode(mode))
        }
        override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?): Int {
            completed = ContentValues(values!!)
            return if (failFinalize) 0 else 1
        }
        override fun delete(uri: Uri, selection: String?, args: Array<out String>?): Int {
            deleted.add(uri)
            current!!.delete()
            return 1
        }
        override fun query(uri: Uri, projection: Array<out String>?, selection: String?, args: Array<out String>?, order: String?): Cursor =
            MatrixCursor(arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH)).apply {
                addRow(arrayOf("provider-renamed.db", inserted!!.getAsString(MediaStore.MediaColumns.RELATIVE_PATH)))
            }
    }
}
