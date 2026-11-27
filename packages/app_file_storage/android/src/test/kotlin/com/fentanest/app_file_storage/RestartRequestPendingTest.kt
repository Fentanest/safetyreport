package com.fentanest.app_file_storage

import android.app.Application
import android.content.Context
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files

/** D274-O4: OWNER `restartRequestPending` — the one reading of the sharing-restart confirmation record native
 * asks before opening control. The record table is the shared fixture (R2 Dart reads the same file); the file
 * system cases are here. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class RestartRequestPendingTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val dir: File get() = File(app.noBackupFilesDir, "sharing-restart")
    private val file: File get() = File(dir, "request.json")
    private val fixture: JSONObject by lazy {
        val f = listOf("../test/fixtures/sharing_restart_request_v1.json", "packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json")
            .map { File(System.getProperty("user.dir"), it) }.first { it.isFile }
        JSONObject(f.readText())
    }
    private val requested = """{"formatVersion":1,"restartId":"0f8fad5b-d9cb-469f-a165-70867728950e","state":"requested","eligibility":"control_row_unreadable","sourceReason":null,"requestedAtSec":1794880000,"quarantineId":null,"outcome":null,"failedStarts":0}"""
    private val applied = requested.replace("\"state\":\"requested\"", "\"state\":\"applied\"")
        .replace("\"quarantineId\":null", "\"quarantineId\":\"0f8fad5b-d9cb-469f-a165-70867728950e\"").replace("\"outcome\":null", "\"outcome\":\"applied\"")

    @Before fun clean() { dir.setReadable(true); dir.setExecutable(true); file.setReadable(true); dir.deleteRecursively(); dir.delete() }
    @After fun reset() { dir.setReadable(true); dir.setExecutable(true); file.setReadable(true) }

    private fun pending() = TransferQuarantine.restartRequestPending(app)
    private fun snapshot() = app.noBackupFilesDir.walkTopDown().map { "${it.relativeTo(app.noBackupFilesDir)}:${if (it.isFile) it.readBytes().contentHashCode() else -1}" }.toSet()

    /** Every case of the shared fixture: R2's reading (valid/state) and the pending answer. */
    @Test fun theSharedFixtureTableIsReadExactlyAsR2ReadsIt() {
        val cases = fixture.getJSONArray("cases")
        assertTrue(cases.length() >= 100)
        var valid = 0
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val bytes = if (c.has("bytesBase64")) java.util.Base64.getDecoder().decode(c.getString("bytesBase64")) else c.getString("text").toByteArray(Charsets.UTF_8)
            val name = c.getString("name")
            val state = RestartRequest.parse(bytes)
            assertEquals(name, c.getString("record") == "valid", state != null)
            if (state != null) { valid++; assertEquals(name, c.getString("state"), state) }
            dir.mkdirs(); file.writeBytes(bytes)
            assertEquals(name, c.getBoolean("pending"), pending())
        }
        assertTrue("the table holds valid records of every state", valid >= 40)
    }

    @Test fun absentIsProvedByTheListingAndNothingIsCreated() {
        val before = snapshot()
        assertFalse("no folder", pending())
        assertFalse("no folder is created", dir.exists())
        assertEquals(before, snapshot())
        dir.mkdirs(); File(dir, "other.json").writeText("{}")
        assertFalse("folder without the record", pending())
        file.writeText(requested); assertTrue(pending())
        file.writeText(applied); assertFalse(pending())
        val after = snapshot()
        pending()
        assertEquals("read-only", after, snapshot())
    }

    @Test fun readFailuresArePendingNeverAbsent() {
        dir.parentFile!!.mkdirs(); dir.writeText("a file where the folder belongs")
        assertTrue("folder place holds a file", pending())
        dir.delete(); dir.mkdirs()
        file.mkdirs()
        assertTrue("record place holds a folder", pending())
        file.delete()
        file.writeText(applied)
        assertTrue(file.setReadable(false)); assertFalse("precondition", file.canRead())
        assertTrue("unreadable bytes (even of an applied record)", pending())
        file.setReadable(true)
        assertTrue(dir.setReadable(false) && dir.setExecutable(false)); assertNull("precondition", dir.list())
        assertTrue("the folder cannot be listed", pending())
        dir.setReadable(true); dir.setExecutable(true)
        assertFalse(pending())
    }

    @Test fun frameworkRootAliasDoesNotTurnAnAbsentRequestIntoAPendingOne() {
        val holder = Files.createTempDirectory("restart-root-alias-").toFile()
        try {
            val alias = File(holder, "os-spelling-no-backup")
            Files.createSymbolicLink(alias.toPath(), app.noBackupFilesDir.toPath())
            val context = object : android.content.ContextWrapper(app) {
                override fun getApplicationContext(): Context = this
                override fun getNoBackupFilesDir(): File = alias
            }
            assertFalse(TransferQuarantine.restartRequestPending(context))
            dir.mkdirs()
            file.writeText(requested)
            assertTrue(TransferQuarantine.restartRequestPending(context))
            file.writeText(applied)
            assertFalse(TransferQuarantine.restartRequestPending(context))
        } finally { holder.deleteRecursively() }
    }

    /** OWNER never follows a link to a record (StoragePaths rule). R2 Dart follows links when it reads; a link to a
     * valid record is the one known divergence and it falls on the safe side (control stays closed). */
    @Test fun linksArePendingNeverFollowed() {
        val outside = Files.createTempDirectory("restart-request-link-").toFile()
        try {
            val target = File(outside, "request.json").apply { writeText(applied) }
            dir.mkdirs()
            Files.createSymbolicLink(file.toPath(), target.toPath())
            assertTrue("a link to an applied record", pending())
            file.delete(); dir.delete()
            Files.createSymbolicLink(dir.toPath(), outside.toPath())
            assertTrue("the folder is a link", pending())
            dir.delete()
            assertEquals(applied, target.readText())
        } finally { outside.deleteRecursively() }
    }
}
