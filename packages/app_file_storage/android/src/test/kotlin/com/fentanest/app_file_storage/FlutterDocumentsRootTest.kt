package com.fentanest.app_file_storage

import android.app.Application
import android.content.Context
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/**
 * Fold 2026-11-09 (alpha 209): the capture retry records live in Flutter's documents folder
 * (`getApplicationDocumentsDirectory()` = `getDir("flutter")` = `<data>/app_flutter`). That folder was not a private
 * root, so from alpha 207 on every retry-record write was refused ("허용된 저장 위치가 아니에요"), and because a
 * report detail is saved only after its retry record, no report detail could be saved at all.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 33])
class FlutterDocumentsRootTest {
    private lateinit var app: Application
    private lateinit var events: File

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        events = File(app.getDir("flutter", Context.MODE_PRIVATE), "community_capture_retry.json.events-v1")
    }

    @Test fun flutterDocumentsIsAPrivateRoot() {
        assertEquals(app.getDir("flutter", Context.MODE_PRIVATE), StoragePaths.flutterDocuments(app))
        assertTrue(StoragePaths.privateRoots(app).contains(StoragePaths.flutterDocuments(app)))
    }

    @Test fun retryRecordsCanBeCreatedWrittenAndRemovedThere() {
        PrivateFiles.ensureDirectory(app, events.path)
        val record = File(events, "0f0e0d0c-0b0a-4908-8706-050403020100.json")
        PrivateFiles.write(app, record.path, "{\"format_version\":1}".toByteArray(), false)
        assertEquals("{\"format_version\":1}", record.readText())
        PrivateFiles.remove(app, record.path, false)
        assertFalse(record.exists())
    }

    @Test fun theFlutterDocumentsFolderItselfIsNeverRemoved() {
        val root = StoragePaths.flutterDocuments(app)
        try { PrivateFiles.remove(app, root.path, true); fail("a private root must not be removed") }
        catch (_: IllegalArgumentException) { }
        assertTrue(root.isDirectory)
    }

    @Test fun otherAppDataFoldersStayOutside() {
        val outside = File(app.dataDir, "app_other/x.json")
        try { PrivateFiles.write(app, outside.path, "{}".toByteArray(), false); fail("only app-private roots are allowed") }
        catch (_: IllegalArgumentException) { }
        assertFalse(outside.exists())
    }
}
