package com.fentanest.app_file_storage

import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.Bundle
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowContentResolver
import java.io.File
import java.io.IOException
import java.io.InterruptedIOException

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28, 29, 33])
class PickedFilesTest {
    private lateinit var app: Application
    private lateinit var provider: OutputProvider
    private lateinit var source: File
    private val uri = Uri.parse("content://picked/document/new")
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        source = File(app.cacheDir, "source.xlsx").apply { writeBytes(ByteArray(140000) { (it % 251).toByte() }) }
        provider = OutputProvider(File(app.cacheDir, "new.xlsx"))
        provider.attachInfo(app, ProviderInfo().apply { authority = "picked"; exported = true })
        ShadowContentResolver.registerProviderInternal("picked", provider)
    }
    @Test fun selectedDocumentGetsCompleteBytes() {
        PickedFiles.publish(app, source, uri, createdByUs = true)
        assertArrayEquals(source.readBytes(), provider.file.readBytes())
    }
    @Test fun midStreamCancellationNeverReportsCompletionAndSourceIsUnchanged() {
        val before = source.readBytes()
        var polls = 0
        try { PickedFiles.publish(app, source, uri, createdByUs = true) { ++polls > 1 }; fail("must cancel") }
        catch (_: InterruptedIOException) { }
        assertArrayEquals(before, source.readBytes())
        assertFalse(provider.file.exists())
    }
    @Test fun truncatedProviderOutputIsRejected() {
        provider.truncate = true
        try { PickedFiles.publish(app, source, uri, createdByUs = true); fail("truncated output cannot be complete") }
        catch (_: IllegalStateException) { }
        assertTrue(source.exists())
        assertFalse(provider.file.exists())
    }
    @Test fun failedOverwriteOfExistingOrUnconfirmedDocumentNeverDeletesIt() {
        provider.file.writeText("existing document")
        provider.truncate = true
        try { PickedFiles.publish(app, source, uri); fail("truncated write must fail") }
        catch (_: IllegalStateException) { }
        assertTrue(provider.file.exists())
        assertEquals(0, provider.deletions)
    }
    @Test fun validationFailurePreservesExistingDocumentBytes() {
        provider.file.writeText("existing document")
        source.delete()
        try { PickedFiles.publish(app, source, uri); fail("source is missing") }
        catch (_: IllegalArgumentException) { }
        assertEquals("existing document", provider.file.readText())
        assertEquals(0, provider.deletions)
    }
    class OutputProvider(val file: File): ContentProvider() {
        var truncate = false
        var deletions = 0
        override fun onCreate() = true
        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            if (mode == "w") return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_CREATE or ParcelFileDescriptor.MODE_WRITE_ONLY or ParcelFileDescriptor.MODE_TRUNCATE)
            if (truncate) java.io.RandomAccessFile(file, "rw").use { it.setLength(2) }
            return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        }
        override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
            if (method == "android:deleteDocument") { deletions++; file.delete(); return Bundle() }
            return super.call(method, arg, extras)
        }
        override fun getType(uri: Uri) = "application/octet-stream"
        override fun query(uri: Uri, projection: Array<out String>?, selection: String?, args: Array<out String>?, sort: String?): Cursor? = null
        override fun insert(uri: Uri, values: ContentValues?): Uri? = null
        override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?) = 0
        override fun delete(uri: Uri, selection: String?, args: Array<out String>?): Int { file.delete(); return 1 }
    }
}
