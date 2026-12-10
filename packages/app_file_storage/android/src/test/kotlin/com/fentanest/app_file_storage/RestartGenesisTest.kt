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
import java.util.UUID

/** D274-O5 (D274-R1-BLANKS-DECISION §C): one user restart permits one genesis. The OWNER genesis record in the
 * quarantine folder (`started` → `consumed`) ends the permission ([TransferQuarantine.completeUserRestart]); the
 * T2 fact that the phone was restarted (evidence `userRestart`) does not change. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class RestartGenesisTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val nb: File get() = app.noBackupFilesDir
    private val root: File get() = TransferQuarantine.dataRoot(app)
    private val communityKey get() = CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(File(root, "databases/community.db").path))
    private val shared = listOf("databases/community.db")
    private val port = object : RestartControlPort {
        override fun eligibility(context: Context) = RestartEligibility(RestartVerdict.CONTROL_ROW_UNREADABLE, null, null, null)
        override fun controlLineage(context: Context): List<String> =
            (nb.list() ?: error("native root")).filter { it.startsWith("campaign_control") }.sorted().map { "no_backup/$it" }
        override fun claimColdOwner(context: Context) = Unit
    }

    @Before fun clean() {
        NativeStorage.systemCallsForTest = object : StorageSystemCalls {
            override fun syncDirectory(directory: File) {
                java.nio.channels.FileChannel.open(directory.toPath(), java.nio.file.StandardOpenOption.READ).use { it.force(true) }
            }
            override fun rename(from: File, to: File) {
                Files.move(from.toPath(), to.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE,
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            override fun remove(file: File) { Files.delete(file.toPath()) }
        }
        RestartControl.port = port; TransferDecisive.reader = null; OwnerTransfer.reader = null
        nb.listFiles()?.forEach { it.setReadable(true); it.deleteRecursively() }
        File(root, "databases").apply { deleteRecursively(); mkdirs() }
    }
    @After fun reset() {
        RestartControl.port = null
        NativeStorage.systemCallsForTest = null
    }

    private fun q(id: String) = File(TransferQuarantine.namespace(app), id)
    private fun genesisFile(id: String) = File(q(id), "genesis.json")
    private fun keys(id: String) = JSONObject().put("formatVersion", 2).put("prefs", JSONObject()).put("secure", JSONObject()).toString().toByteArray()

    /** A finished user restart; [withControl] = the native control family existed and moved. */
    private fun restart(withControl: Boolean = true, finish: Boolean = true): String {
        if (withControl) File(nb, "campaign_control_v1.db").writeText("control bytes")
        File(nb, "native_origin_audit_v1.json").writeText("{\"format\":1}")
        File(root, "databases/community.db").writeText("not opened here")
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
        if (finish) {
            TransferQuarantine.move(app, id); TransferQuarantine.recordKeys(app, id, keys(id)); TransferQuarantine.complete(app, id)
        }
        return id
    }

    private fun t2UserRestart() = TransferQuarantine.evidence(app, shared).getJSONObject("userRestart").let { it.getString("state") to it.optString("id") }

    @Test fun noRecordStartedAndConsumed() {
        val id = restart()
        assertEquals(RestartGenesis.NONE, TransferQuarantine.restartGenesisState(app, id))
        assertTrue("no record: genesis permitted", TransferQuarantine.completeUserRestart(app))
        assertEquals(id, TransferQuarantine.restartGenesisTarget(app))
        TransferQuarantine.markRestartGenesisStarted(app, id)
        assertEquals(RestartGenesis.STARTED, TransferQuarantine.restartGenesisState(app, id))
        assertTrue("started: the interrupted genesis may continue", TransferQuarantine.completeUserRestart(app))
        TransferQuarantine.markRestartGenesisConsumed(app, id)
        assertEquals(RestartGenesis.CONSUMED, TransferQuarantine.restartGenesisState(app, id))
        assertFalse("consumed: no second genesis", TransferQuarantine.completeUserRestart(app))
        assertNull(TransferQuarantine.restartGenesisTarget(app))
        assertEquals(setOf("formatVersion", "quarantineId", "state"), JSONObject(genesisFile(id).readText()).keys().asSequence().toSet())
        assertFalse("atomic write leaves no tmp", File(q(id), "genesis.json.tmp").exists())
    }

    /** The T2 fact stays: a restarted phone is never a transferred-in one, before or after its genesis. */
    @Test fun theT2RestartFactDoesNotChangeWhenTheGenesisIsConsumed() {
        val id = restart()
        assertEquals("complete" to id, t2UserRestart())
        TransferQuarantine.markRestartGenesisStarted(app, id)
        assertEquals("complete" to id, t2UserRestart())
        TransferQuarantine.markRestartGenesisConsumed(app, id)
        assertEquals("complete" to id, t2UserRestart())
        // Family and pin both lost later, the manifest stays: still a phone with history, not a new install.
        File(root, "databases/community.db").delete()
        assertFalse(File(nb, "campaign_control_v1.db").exists() || File(nb, "native_origin_audit_v1.json").exists())
        assertFalse(TransferQuarantine.completeUserRestart(app))
        assertEquals("complete" to id, t2UserRestart())
    }

    @Test fun theRecordNeverGoesBack() {
        val id = restart()
        assertThrows("consumed before started", IllegalStateException::class.java) { TransferQuarantine.markRestartGenesisConsumed(app, id) }
        assertFalse(genesisFile(id).exists())
        TransferQuarantine.markRestartGenesisStarted(app, id)
        TransferQuarantine.markRestartGenesisStarted(app, id) // resumed genesis: no-op
        TransferQuarantine.markRestartGenesisConsumed(app, id)
        val consumed = genesisFile(id).readBytes()
        TransferQuarantine.markRestartGenesisConsumed(app, id) // no-op
        assertThrows("consumed → started", IllegalStateException::class.java) { TransferQuarantine.markRestartGenesisStarted(app, id) }
        assertArrayEquals(consumed, genesisFile(id).readBytes())
        assertEquals(RestartGenesis.CONSUMED, TransferQuarantine.restartGenesisState(app, id))
    }

    @Test fun readFailuresThrowNeverNone() {
        val id = restart()
        val bad = listOf(
            "not json" to "{",
            "trailing content" to "{\"formatVersion\":1,\"quarantineId\":\"$id\",\"state\":\"started\"} x",
            "extra key" to "{\"formatVersion\":1,\"quarantineId\":\"$id\",\"state\":\"started\",\"x\":1}",
            "missing key" to "{\"formatVersion\":1,\"state\":\"started\"}",
            "other id" to "{\"formatVersion\":1,\"quarantineId\":\"${UUID.randomUUID()}\",\"state\":\"started\"}",
            "unknown state" to "{\"formatVersion\":1,\"quarantineId\":\"$id\",\"state\":\"none\"}",
            "format 2" to "{\"formatVersion\":2,\"quarantineId\":\"$id\",\"state\":\"started\"}",
            "format as text" to "{\"formatVersion\":\"1\",\"quarantineId\":\"$id\",\"state\":\"started\"}",
            "empty" to "",
        )
        for ((name, text) in bad) {
            genesisFile(id).writeText(text)
            assertThrows(name, Exception::class.java) { TransferQuarantine.restartGenesisState(app, id) }
            assertThrows(name, Exception::class.java) { TransferQuarantine.completeUserRestart(app) }
            assertThrows(name, Exception::class.java) { TransferQuarantine.markRestartGenesisStarted(app, id) }
            assertEquals(name, text, genesisFile(id).readText())
        }
        genesisFile(id).delete(); genesisFile(id).mkdirs()
        assertThrows("record is a folder", Exception::class.java) { TransferQuarantine.completeUserRestart(app) }
        genesisFile(id).delete()
        val outside = Files.createTempDirectory("genesis-link-").toFile()
        try {
            Files.createSymbolicLink(genesisFile(id).toPath(), File(outside, "g.json").apply { writeText("{\"formatVersion\":1,\"quarantineId\":\"$id\",\"state\":\"consumed\"}") }.toPath())
            assertThrows("a link", Exception::class.java) { TransferQuarantine.completeUserRestart(app) }
            genesisFile(id).delete()
        } finally { outside.deleteRecursively() }
        assertTrue(q(id).setReadable(false)); assertNull("precondition", q(id).list())
        try { assertThrows("folder cannot be listed", Exception::class.java) { TransferQuarantine.completeUserRestart(app) } }
        finally { q(id).setReadable(true) }
        // A torn write leaves only the tmp: that is no record (the rename is the commit).
        File(q(id), "genesis.json.tmp").writeText("{\"formatVersion\":1")
        assertEquals(RestartGenesis.NONE, TransferQuarantine.restartGenesisState(app, id))
        TransferQuarantine.markRestartGenesisStarted(app, id)
        assertEquals(RestartGenesis.STARTED, TransferQuarantine.restartGenesisState(app, id))
    }

    @Test fun twoUnconsumedRestartsThrowAndAConsumedOneDoesNotCount() {
        val first = restart()
        TransferQuarantine.markRestartGenesisStarted(app, first)
        val second = restart()
        assertThrows("two open genesis permissions", IllegalArgumentException::class.java) { TransferQuarantine.completeUserRestart(app) }
        assertThrows(IllegalArgumentException::class.java) { TransferQuarantine.restartGenesisTarget(app) }
        TransferQuarantine.markRestartGenesisConsumed(app, first)
        assertTrue(TransferQuarantine.completeUserRestart(app))
        assertEquals(second, TransferQuarantine.restartGenesisTarget(app))
    }

    @Test fun onlyAFinishedRestartThatMovedTheControlFamilyIsATarget() {
        val noControl = restart(withControl = false)
        assertFalse(TransferQuarantine.completeUserRestart(app))
        assertThrows("no control family moved", IllegalArgumentException::class.java) { TransferQuarantine.markRestartGenesisStarted(app, noControl) }
        clean()
        val unfinished = restart(finish = false)
        assertThrows("unfinished", IllegalArgumentException::class.java) { TransferQuarantine.markRestartGenesisStarted(app, unfinished) }
        clean()
        val t2 = UUID.randomUUID().toString()
        val t2Dir = q(t2).apply { mkdirs() }
        val archived = File(t2Dir, "files/databases/community.db").apply { parentFile!!.mkdirs(); writeText("x") }
        val keysFile = File(t2Dir, "keys.json").apply { writeBytes(keys(t2)) }
        fun shaHex(f: File) = java.security.MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") { "%02x".format(it) }
        File(t2Dir, "manifest.json").writeText(
            JSONObject().put("formatVersion", 1).put("quarantineId", t2).put("route", "decisiveAbsent")
                .put("content", "sharedFiles").put("reason", "transferred_in_T2").put("state", "complete")
                .put("files", org.json.JSONArray().put(JSONObject().put("path", "databases/community.db")
                    .put("bytes", archived.length()).put("sha256", shaHex(archived)).put("moveAs", "databases/community.db")))
                .put("sharedDbIncarnation", JSONObject().put("state", "absent").put("value", JSONObject.NULL).put("reason", "read"))
                .put("keys", JSONObject().put("file", "keys.json").put("sha256", shaHex(keysFile)))
                .put("createdAtMs", 1L).toString(),
        )
        assertThrows("T2 quarantine", IllegalArgumentException::class.java) { TransferQuarantine.markRestartGenesisStarted(app, t2) }
        assertThrows("unknown id", Exception::class.java) { TransferQuarantine.restartGenesisState(app, UUID.randomUUID().toString()) }
        assertThrows("not an id", IllegalArgumentException::class.java) { TransferQuarantine.restartGenesisState(app, "../x") }
        assertFalse(genesisFile(t2).exists())
    }

    @Test fun theNewClosedReasonsCarryNoPlanFields() {
        for (r in listOf("recovery_pending", "archive_orphan", "control_family_lost")) {
            RestartEligibility(RestartVerdict.NOT_ELIGIBLE, r, null, null)
            assertThrows(r, IllegalArgumentException::class.java) { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, r, "planned", null) }
            assertThrows(r, IllegalArgumentException::class.java) { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, r, null, "8c2f1a3e-1b2c-4d5e-8f90-a1b2c3d4e5f6") }
            assertThrows("$r is not an unreadable reason", IllegalArgumentException::class.java) { RestartEligibility(RestartVerdict.UNREADABLE, r, null, null) }
        }
        RestartEligibility(RestartVerdict.UNREADABLE, "quarantine_manifest_invalid", null, null)
        assertThrows(IllegalArgumentException::class.java) { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "quarantine_manifest_invalid", null, null) }
    }
}
