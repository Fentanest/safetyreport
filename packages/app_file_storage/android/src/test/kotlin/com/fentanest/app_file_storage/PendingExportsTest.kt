package com.fentanest.app_file_storage

import android.app.Application
import android.content.ContentProvider
import android.content.ContentUris
import android.content.ContentValues
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowContentResolver
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [29])
class PendingExportsTest {
    private lateinit var app: Application
    private lateinit var provider: PendingProvider
    private lateinit var source: File
    private var now = 0L
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        provider = PendingProvider(File(app.cacheDir, "pending-provider").apply { mkdirs() }, app.packageName)
        provider.attachInfo(app, ProviderInfo().apply { authority = "media"; exported = true })
        ShadowContentResolver.registerProviderInternal("media", provider)
        source = File(app.cacheDir, "backup_data_1794000000000.db").apply { writeBytes(byteArrayOf(0, 1, 2, -1)) }
        now = System.currentTimeMillis() / 1000
    }

    @Test fun nextSaveDeletesOnlyOldOwnPendingRowsWithApprovedFolderAndName() {
        val age = now - PendingExports.minimumAgeSeconds - 3600
        val eligible = provider.seed("backup_data_1794000000001.db", added = age)
        val marker = provider.seed(PendingExports.name("zip"), added = age, path = "Download/mysafetyreport/downloads/")
        val retained = listOf(
            provider.seed("sharing_records_1794000000002.db", added = now - 60),
            provider.seed("sharing_records_1794000000003.db", pending = 0, added = age),
            provider.seed("backup_data_1794000000004.db", owner = "another.app", added = age),
            provider.seed("backup_data_1794000000005.db", owner = null, added = age),
            provider.seed("backup_data_1794000000006.db", path = "Documents/mysafetyreport-staging/", added = age),
            provider.seed("backup_data_1794000000007.db", path = "Documents/elsewhere/", added = age),
            provider.seed("unknown-user-file.db", added = age),
            provider.seed("backup_data_1794000000008.db", added = 0),
            provider.seed("backup_data_1794000000009.db", added = now + 3600),
            provider.seed("backup_data_1794000000010.db", added = null)
        )
        val bytes = retained.associateWith { provider.file(it).readBytes() }
        val saved = PublicFiles.publish(app, source, source.name, "Documents/mysafetyreport/")
        assertEquals(setOf(eligible, marker), provider.deleted.toSet())
        assertEquals("query-pending", provider.events.first())
        assertEquals(source.name, saved["filename"])
        val uri = Uri.parse(saved["uri"] as String)
        assertEquals(0, provider.rows[ContentUris.parseId(uri)]!!.getAsInteger(MediaStore.MediaColumns.IS_PENDING))
        assertArrayEquals(source.readBytes(), provider.file(ContentUris.parseId(uri)).readBytes())
        for (id in retained) { assertTrue(provider.rows.containsKey(id)); assertArrayEquals(bytes[id], provider.file(id).readBytes()) }
        assertTrue(provider.insertedName!!.startsWith("app_file_storage_pending_"))
    }

    @Test fun cutoffIsStrictAndPublicationRaceDoesNotDeleteACompletedRow() {
        val boundary = provider.seed("backup_data_1794000000001.db", added = now - PendingExports.minimumAgeSeconds)
        val racing = provider.seed("backup_data_1794000000002.db", added = now - PendingExports.minimumAgeSeconds - 10)
        provider.publishBeforeDelete = racing
        PendingExports.cleanup(app, "Documents/mysafetyreport/", now)
        assertTrue(provider.deleted.isEmpty())
        assertTrue(provider.rows.containsKey(boundary))
        assertEquals(0, provider.rows[racing]!!.getAsInteger(MediaStore.MediaColumns.IS_PENDING))
    }

    @Test fun unavailableOwnershipMetadataNeverDeletesAndDoesNotBlockTheNewSave() {
        val old = provider.seed("backup_data_1794000000001.db", added = now - PendingExports.minimumAgeSeconds - 10)
        provider.denyCleanupQuery = true
        PublicFiles.publish(app, source, source.name, "Documents/mysafetyreport/")
        assertTrue(provider.rows.containsKey(old))
        assertTrue(provider.deleted.isEmpty())
    }

    @Test fun automaticMediaStoreKeepsOldLatestAndDoesNotCreateDuplicates() {
        val name = "sunwi_category_all_latest.csv"
        val directory = "Documents/mysafetyreport/sunwi/"
        val existing = provider.seed(name, path = directory, pending = 0, added = now)
        val before = provider.file(existing).readBytes()
        repeat(3) {
            try { PublicFiles.publish(app, source, name, directory, true); fail() }
            catch (_: PublicFiles.LocationRequired) { }
        }
        assertArrayEquals(before, provider.file(existing).readBytes())
        assertEquals(1, provider.rows.size)
        assertFalse(provider.events.contains("insert"))
    }

    @Test fun firstAutomaticMediaStoreSaveUsesExactName() {
        val name = "sunwi_category_all_latest.csv"
        val result = PublicFiles.publish(app, source, name, "Documents/mysafetyreport/sunwi/", true)
        assertEquals(name, result["filename"])
        assertEquals(1, provider.rows.size)
    }

    class PendingProvider(val root: File, private val ownPackage: String): ContentProvider() {
        val rows = linkedMapOf<Long, ContentValues>()
        val deleted = mutableListOf<Long>()
        val events = mutableListOf<String>()
        var denyCleanupQuery = false
        var publishBeforeDelete: Long? = null
        var insertedName: String? = null
        private var nextId = 0L
        fun file(id: Long) = File(root, "$id.bin")
        fun seed(name: String, owner: String? = ownPackage, path: String = "Documents/mysafetyreport/", pending: Int = 1, added: Long?): Long {
            val id = ++nextId
            rows[id] = ContentValues().apply {
                put(MediaStore.MediaColumns._ID, id); put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.RELATIVE_PATH, path); put(MediaStore.MediaColumns.IS_PENDING, pending)
                put(MediaStore.MediaColumns.OWNER_PACKAGE_NAME, owner); if (added != null) put(MediaStore.MediaColumns.DATE_ADDED, added)
            }
            file(id).writeText("retained $id")
            return id
        }
        override fun onCreate() = true
        override fun getType(uri: Uri) = "application/octet-stream"
        override fun insert(uri: Uri, values: ContentValues?): Uri {
            events.add("insert")
            val value = values!!
            insertedName = value.getAsString(MediaStore.MediaColumns.DISPLAY_NAME)
            val id = seed(insertedName!!, path = value.getAsString(MediaStore.MediaColumns.RELATIVE_PATH), added = System.currentTimeMillis() / 1000)
            return ContentUris.withAppendedId(uri, id)
        }
        override fun query(uri: Uri, projection: Array<out String>?, selection: String?, args: Array<out String>?, order: String?): Cursor {
            if (selection != null) {
                events.add("query-pending")
                if (denyCleanupQuery) throw SecurityException("metadata unavailable")
            }
            val selected = if (selection != null) rows.values else listOfNotNull(rows[ContentUris.parseId(uri)])
            return MatrixCursor(projection!!).apply { for (row in selected) addRow(projection.map { row.get(it) }.toTypedArray()) }
        }
        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor =
            ParcelFileDescriptor.open(file(ContentUris.parseId(uri)), ParcelFileDescriptor.parseMode(mode) or (if (mode.contains("w")) ParcelFileDescriptor.MODE_TRUNCATE else 0))
        override fun update(uri: Uri, values: ContentValues?, selection: String?, args: Array<out String>?): Int {
            rows[ContentUris.parseId(uri)]!!.putAll(values); return 1
        }
        override fun delete(uri: Uri, selection: String?, args: Array<out String>?): Int {
            val id = ContentUris.parseId(uri)
            if (publishBeforeDelete == id) rows[id]!!.put(MediaStore.MediaColumns.IS_PENDING, 0)
            val row = rows[id] ?: return 0
            if (selection != null) {
                require(selection.contains(MediaStore.MediaColumns.IS_PENDING))
                val allowed = args!!.drop(2).dropLast(1)
                val date = row.getAsLong(MediaStore.MediaColumns.DATE_ADDED) ?: return 0
                if (row.getAsInteger(MediaStore.MediaColumns.IS_PENDING) != 1 || row.getAsString(MediaStore.MediaColumns.OWNER_PACKAGE_NAME) != args[0] ||
                    date <= 0 || date >= args[1].toLong() || row.getAsString(MediaStore.MediaColumns.RELATIVE_PATH) !in allowed ||
                    row.getAsString(MediaStore.MediaColumns.DISPLAY_NAME) != args.last()) return 0
            }
            deleted.add(id); rows.remove(id); file(id).delete(); return 1
        }
    }
}
