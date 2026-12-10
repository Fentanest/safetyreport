package com.fentanest.app_file_storage

import android.app.Application
import android.content.Context
import android.database.sqlite.SQLiteDatabase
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
import java.security.MessageDigest
import java.util.UUID

/** D274 O2 (design v4.2 §2.2, §5.3 O2, I0-2/I0-4/I0-5): the user-confirmed sharing restart moves the native
 * control lineage, the pin, the community creation records and the shared family with ONE manifest and ONE id,
 * on actual files. The native port (R1) is a fake that lists the root the way native lineage does. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class UserRestartQuarantineTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val nb: File get() = app.noBackupFilesDir
    private val root: File get() = TransferQuarantine.dataRoot(app)
    private val shared = listOf(
        "databases/community.db", "databases/community.db-wal",
        "shared_prefs/community_native_work.xml", "files/attestation_spike.token",
        "app_flutter/community_capture_retry.json.events-v1",
    )
    private val oldD = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private val op = "7c9e6679-7425-40de-944b-e07fc1f90ae7"

    /** Fake R1 port: the lineage is every `campaign_control*` name in the native root (the native rule). */
    private var lineageOverride: List<String>? = null
    private var claimRefused = false
    private val port = object : RestartControlPort {
        override fun eligibility(context: Context) = RestartEligibility(RestartVerdict.CONTROL_ROW_UNREADABLE, null, null, null)
        override fun controlLineage(context: Context): List<String> = lineageOverride
            ?: (nb.list() ?: error("native root")).filter { it.startsWith("campaign_control") }.sorted().map { "no_backup/$it" }
        override fun claimColdOwner(context: Context) { if (claimRefused) throw RestartClaimRefused("control_already_open") }
    }

    @Before fun clean() {
        TransferDecisive.reader = null; OwnerTransfer.reader = null
        RestartControl.port = port; lineageOverride = null; claimRefused = false
        nb.listFiles()?.forEach { it.setReadable(true); it.deleteRecursively() }
        listOf("databases", "shared_prefs", "files", "app_flutter").forEach { File(root, it).listFiles()?.forEach { f -> f.deleteRecursively() } }
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit().clear().commit()
        File(root, "databases").mkdirs()
    }
    @After fun reset() {
        RestartControl.port = null; TransferQuarantine.beginStepForTest = null; TransferQuarantine.moveStepForTest = null
        nb.listFiles()?.forEach { it.setReadable(true) }
        File(nb, "campaign_control_recovery_v1.json").setReadable(true)
    }

    private fun sha(f: File) = MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") { "%02x".format(it) }
    private fun at(rel: String) = File(root, rel).apply { parentFile!!.mkdirs() }
    private fun nbFile(name: String) = File(nb, name).apply { parentFile!!.mkdirs() }
    private fun q(id: String) = File(TransferQuarantine.namespace(app), id)
    private fun moved(id: String, rel: String) = File(q(id), "files/$rel")
    private val scope: File get() = File(nb, "creation-scope")
    private val communityCanonical get() = CreationScopeRecord.canonicalize(File(root, "databases/community.db").path)
    private val communityKey get() = CreationScopeRecord.keyFor(communityCanonical)
    private val personalCanonical get() = CreationScopeRecord.canonicalize(File(root, "databases/safetyreport.db").path)
    private fun keysV2(id: String) = JSONObject().put("formatVersion", 2).put("prefs", JSONObject()).put("secure", JSONObject()).toString().toByteArray()

    /** A SQLite control file whose single control row body is not JSON (D305 "행 JSON 위반"). */
    private fun unreadableControlRow(): File {
        val db = nbFile("campaign_control_v1.db")
        SQLiteDatabase.openOrCreateDatabase(db, null).use { sql ->
            sql.rawQuery("PRAGMA journal_mode=DELETE", null).use { it.moveToFirst() }
            sql.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY, body TEXT)")
            sql.execSQL("INSERT INTO control VALUES('control', '{not json')")
        }
        File(db.path + "-journal").delete()
        return db
    }

    private fun communityDb() {
        SQLiteDatabase.openOrCreateDatabase(at("databases/community.db"), null).use { sql ->
            sql.rawQuery("PRAGMA journal_mode=DELETE", null).use { it.moveToFirst() }
            sql.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
            sql.execSQL("INSERT INTO meta VALUES('db_incarnation', ?)", arrayOf(oldD))
        }
        File(root, "databases/community.db-journal").delete()
    }

    /** A phone whose shared store needs a restart: damaged control, its history, the pin, the creation records
     * (community: D228-adopted; personal: separate key), the D1 program record and the shared family. */
    private fun damagedPhone() {
        unreadableControlRow()
        nbFile("campaign_control_recovery_v1.json").writeText("{\"format\":2}")
        nbFile("campaign_control_v1.db.corrupt.$op").writeText("old archive")
        nbFile("campaign_control_v1.db.quarantine-$op.manifest.json.complete").writeText("{}")
        nbFile("campaign_control_v1.db.publish-journal").writeText("journal")
        nbFile("campaign_control_probe-${UUID.randomUUID()}.db").writeBytes(File(nb, "campaign_control_v1.db").readBytes())
        nbFile("native_origin_audit_v1.json").writeText("{\"format\":1}")
        nbFile("creation-scope/$communityKey.creation-record.json").writeText(CreationScopeRecord.encode(
            UUID.randomUUID().toString(), communityCanonical, "x", oldD, "c", "o", origin = "legacy_empty_exception", phase = "PRESENT"))
        nbFile("creation-scope/$communityKey.control-recovery-program.json").writeText("{\"program\":1}")
        nbFile("creation-scope/${CreationScopeRecord.keyFor(personalCanonical)}.creation-record.json").writeText(CreationScopeRecord.encode(
            UUID.randomUUID().toString(), personalCanonical, "x", UUID.randomUUID().toString(), "c", "o", phase = "PRESENT"))
        // Never moved: the owner lock, the attestation counter, work logs, the restart request itself.
        nbFile("campaign_owner.lock").writeText("")
        nbFile("community_attestation/sequence-1").writeText("41")
        nbFile("work_logs/state.json").writeText("{}")
        nbFile("sharing-restart/request.json").writeText("{\"state\":\"requested\"}")
        communityDb()
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit().putString("k", "v").commit()
        at("files/attestation_spike.token").writeText("t")
        at("app_flutter/community_capture_retry.json.events-v1/a.json").writeText("{\"a\":1}")
    }

    /** Every regular file below the data root except the quarantine namespace: path → sha256. */
    private fun snapshot(): Map<String, String> = root.walkTopDown()
        .filter { it.isFile && it.canRead() && !it.path.contains("/${TransferQuarantine.NAMESPACE}/") }
        .associate { it.relativeTo(root).invariantSeparatorsPath to sha(it) }

    private fun restart(id: String = UUID.randomUUID().toString()): String {
        TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
        TransferQuarantine.move(app, id)
        TransferQuarantine.recordKeys(app, id, keysV2(id))
        TransferQuarantine.complete(app, id)
        return id
    }

    private fun rank(path: String) = when {
        path == TransferQuarantine.PIN -> 1
        path.startsWith("no_backup/creation-scope/") -> 2
        path.startsWith("no_backup/") -> 0
        else -> 3
    }

    @Test fun noBackupIsTheDataRootRelativeNoBackupDirectory() {
        assertEquals(File(root, "no_backup").canonicalFile, nb.canonicalFile)
    }

    @Test fun userRestartMovesOneManifestInOrderAndLeavesEverythingElseByteForByte() {
        damagedPhone()
        val before = snapshot()
        val personal = "no_backup/creation-scope/${CreationScopeRecord.keyFor(personalCanonical)}.creation-record.json"
        val id = UUID.randomUUID().toString()
        val manifest = TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
        assertEquals(listOf("userRestart", "user_confirmed_restart", "sharedFiles", "moving"),
            listOf("route", "reason", "content", "state").map { manifest.getString(it) })
        val files = manifest.getJSONArray("files")
        val paths = (0 until files.length()).map { files.getJSONObject(it).getString("path") }
        // Order: control lineage → pin → creation records → shared family.
        assertEquals(paths.sortedBy(::rank), paths)
        assertEquals(paths.map(::rank).distinct(), listOf(0, 1, 2, 3))
        assertTrue(paths.containsAll(listOf("no_backup/campaign_control_v1.db", "no_backup/campaign_control_recovery_v1.json",
            "no_backup/campaign_control_v1.db.corrupt.$op", TransferQuarantine.PIN,
            "no_backup/creation-scope/$communityKey.creation-record.json",
            "no_backup/creation-scope/$communityKey.control-recovery-program.json", "databases/community.db")))
        assertFalse(paths.contains(personal))
        assertTrue(paths.none { it.contains("campaign_owner.lock") || it.contains("sequence-") || it.contains("work_logs") || it.contains("sharing-restart") })
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            assertEquals(f.getString("path"), before[f.getString("path")], f.getString("sha256"))
        }
        assertFalse("control open waits for the unfinished restart", TransferQuarantine.controlOpenAllowed(app))
        TransferQuarantine.move(app, id)
        TransferQuarantine.recordKeys(app, id, keysV2(id))
        TransferQuarantine.complete(app, id)
        val after = snapshot()
        for (i in 0 until files.length()) {
            val f = files.getJSONObject(i)
            val target = moved(id, f.getString("path"))
            // A moved prefs file comes back EMPTY (T3 resets the process cache, existing behaviour); anything else is gone.
            if (f.getString("path").startsWith("shared_prefs/"))
                assertTrue(f.getString("path"), app.getSharedPreferences(f.getString("path").removePrefix("shared_prefs/").removeSuffix(".xml"), Context.MODE_PRIVATE).all.isEmpty())
            else assertFalse(f.getString("path"), after.containsKey(f.getString("path")))
            assertEquals(f.getString("path"), f.getLong("bytes"), target.length())
            assertEquals(f.getString("path"), before[f.getString("path")], sha(target))
        }
        val recorded = paths.toSet()
        for ((path, hash) in before) if (path !in recorded && !path.startsWith("shared_prefs/") && !path.startsWith("app_flutter/"))
            assertEquals("untouched: $path", hash, after[path])
        assertEquals(before[personal], after[personal])
        assertTrue(TransferQuarantine.completeUserRestart(app))
        assertTrue(TransferQuarantine.controlOpenAllowed(app))
        assertTrue(TransferQuarantine.communityOpenAllowed(app))
    }

    /** D305: a control family SQLite cannot read (row JSON violation; main absent with only `-wal`) keeps its bytes. */
    @Test fun unreadableControlFamiliesKeepTheirBytesInTheQuarantine() {
        val db = unreadableControlRow(); val rowInvalid = sha(db)
        val first = restart()
        assertEquals(rowInvalid, sha(moved(first, "no_backup/campaign_control_v1.db")))
        clean()
        val wal = nbFile("campaign_control_v1.db-wal").apply { writeBytes(ByteArray(4096) { (it * 7).toByte() }) }
        val walOnly = sha(wal)
        val second = restart()
        assertEquals(walOnly, sha(moved(second, "no_backup/campaign_control_v1.db-wal")))
        assertFalse(File(nb, "campaign_control_v1.db").exists() || File(nb, "campaign_control_v1.db-wal").exists())
        assertTrue("the -wal is the control family", TransferQuarantine.completeUserRestart(app))
    }

    /** O2 (가): the community creation record (with its D228 origin) moves, so the next genesis cannot reuse the
     * old D; the personal DB record stays byte-for-byte. Removing the records from the list fails here. */
    @Test fun afterRestartTheCommunityRecordNoLongerHoldsTheOldDbUuid() {
        damagedPhone()
        val personal = File(scope, "${CreationScopeRecord.keyFor(personalCanonical)}.creation-record.json")
        val personalBytes = personal.readBytes()
        val id = restart()
        val slot = CreationScopeRecord.fileFor(scope, communityCanonical)
        val reused = if (slot.isFile) CreationScopeRecord.decode(slot.readText())?.dbUuid else null
        assertNotEquals("new D must not be the old D", oldD, reused)
        assertFalse(File(scope, "$communityKey.control-recovery-program.json").exists())
        val kept = CreationScopeRecord.decode(moved(id, "no_backup/creation-scope/$communityKey.creation-record.json").readText())!!
        assertEquals(listOf(oldD, "legacy_empty_exception"), listOf(kept.dbUuid, kept.origin))
        assertArrayEquals(personalBytes, personal.readBytes())
    }

    /** O2 (나): cut right after the first shared unit moved. The control lineage moves first, so the next start
     * sees no old control family AND the shared open still refused (unfinished manifest). */
    @Test fun aCutAfterTheFirstSharedUnitLeavesNoOldControlAndTheSharedOpenRefused() {
        damagedPhone()
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
        TransferQuarantine.moveStepForTest = { if (!it.startsWith("no_backup/")) throw IllegalStateException("killed after $it") }
        assertThrows(Exception::class.java) { TransferQuarantine.move(app, id) }
        TransferQuarantine.moveStepForTest = null
        val family = listOf("", "-wal", "-shm", "-journal").map { File(nb, "campaign_control_v1.db$it") }
        assertTrue("no old control family", family.none { it.exists() })
        assertFalse("shared open refused", TransferQuarantine.communityOpenAllowed(app))
        assertFalse("control open refused", TransferQuarantine.controlOpenAllowed(app))
        assertEquals("inProgress", TransferQuarantine.evidence(app, shared).getJSONObject("userRestart").getString("state"))
        TransferQuarantine.move(app, id) // the next start resumes the same id
    }

    @Test fun everyBeginCutResumesWithTheSameIdAndEveryMoveCutResumes() {
        for (step in listOf("hashed", "staged", "manifestWritten")) {
            clean(); damagedPhone(); val before = snapshot()
            val id = UUID.randomUUID().toString()
            TransferQuarantine.beginStepForTest = { if (it == step) throw IllegalStateException("killed at $it") }
            assertThrows(step, Exception::class.java) { TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey) }
            TransferQuarantine.beginStepForTest = null
            assertEquals(step, before, snapshot())
            assertEquals(step, "none", TransferQuarantine.evidence(app, shared).getJSONObject("userRestart").getString("state"))
            assertTrue(step, TransferQuarantine.controlOpenAllowed(app))
            restart(id)
            assertEquals(step, id, TransferQuarantine.evidence(app, shared).getJSONObject("userRestart").getString("id"))
        }
        clean(); damagedPhone()
        val units = run {
            val id = UUID.randomUUID().toString()
            val m = TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
            val f = m.getJSONArray("files"); (0 until f.length()).map { f.getJSONObject(it).getString("moveAs") }.distinct().also { q(id).deleteRecursively() }
        }
        for (cut in units.indices) {
            clean(); damagedPhone(); val before = snapshot()
            val id = UUID.randomUUID().toString()
            val m = TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
            var n = 0
            TransferQuarantine.moveStepForTest = { if (n++ == cut) throw IllegalStateException("killed after $it") }
            assertThrows("cut $cut", Exception::class.java) { TransferQuarantine.move(app, id) }
            TransferQuarantine.moveStepForTest = null
            TransferQuarantine.move(app, id)
            val files = m.getJSONArray("files")
            for (i in 0 until files.length()) {
                val f = files.getJSONObject(i); val target = moved(id, f.getString("path"))
                assertEquals("cut $cut ${f.getString("path")}", f.getLong("bytes"), target.length())
                assertEquals("cut $cut ${f.getString("path")}", before[f.getString("path")], sha(target))
            }
        }
    }

    @Test fun pathsOutsideTheRestartNamesAreRefusedAndNothingIsWritten() {
        damagedPhone(); val before = snapshot()
        val personalKey = CreationScopeRecord.keyFor(personalCanonical)
        val refusals = listOf<Pair<String, () -> Unit>>(
            "owner lock from the port" to { lineageOverride = listOf("no_backup/campaign_owner.lock") },
            "another no_backup name" to { lineageOverride = listOf("no_backup/campaign_control_v2.db") },
            "a nested name" to { lineageOverride = listOf("no_backup/creation-scope/campaign_control_v1.db") },
            "the pin from the port" to { lineageOverride = listOf(TransferQuarantine.PIN) },
            "an escape" to { lineageOverride = listOf("no_backup/../campaign_control_v1.db") },
        )
        for ((name, setup) in refusals) {
            setup()
            assertThrows(name, Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey) }
            lineageOverride = null
        }
        for ((name, key) in listOf("the personal DB key" to personalKey, "not hex" to "x".repeat(64), "upper case" to communityKey.uppercase())) {
            assertThrows(name, Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, key) }
        }
        assertThrows("no_backup from Dart", Exception::class.java) {
            TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared + "no_backup/campaign_owner.lock", communityKey)
        }
        assertThrows("key without userRestart", IllegalArgumentException::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), "decisiveAbsent", "sharedFiles", shared, communityKey) }
            .also { assertEquals("transfer_quarantine_removed", it.message) }
        assertThrows("userRestart without key", Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared) }
        assertThrows("prefs-only content", Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedPrefsKeysOnly", shared, communityKey) }
        RestartControl.port = null
        assertThrows("no port", Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey) }
        assertEquals(before, snapshot())
        assertFalse(TransferQuarantine.namespace(app).exists() && TransferQuarantine.namespace(app).list()!!.isNotEmpty())
        // A link in the place of a control file is unreadable, never followed.
        RestartControl.port = port
        val outside = Files.createTempDirectory("restart-link-").toFile()
        try {
            File(nb, "campaign_control_v1.db").delete()
            Files.createSymbolicLink(File(nb, "campaign_control_v1.db").toPath(), File(outside, "x").apply { writeText("x") }.toPath())
            assertThrows("link", Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey) }
            assertEquals("x", File(outside, "x").readText())
        } finally { File(nb, "campaign_control_v1.db").delete(); outside.deleteRecursively() }
    }

    @Test fun aManifestOutsideTheRulesIsRefusedByTheParser() {
        fun manifest(paths: List<String>) = JSONObject().put("formatVersion", 1).put("quarantineId", op).put("route", "userRestart")
            .put("content", "sharedFiles").put("reason", "user_confirmed_restart").put("state", "moving")
            .put("files", org.json.JSONArray().apply { paths.forEach { put(JSONObject().put("path", it).put("bytes", 1).put("sha256", "0".repeat(64)).put("moveAs", it)) } })
            .put("sharedDbIncarnation", JSONObject()).put("keys", JSONObject.NULL).put("createdAtMs", 1).toString()
        val a = "a".repeat(64); val b = "b".repeat(64)
        TransferQuarantine.parse(manifest(listOf("no_backup/campaign_control_v1.db", TransferQuarantine.PIN, "no_backup/creation-scope/$a.creation-record.json", "databases/community.db")), op)
        for ((name, paths) in listOf(
            "shared before control" to listOf("databases/community.db", "no_backup/campaign_control_v1.db"),
            "pin before control" to listOf(TransferQuarantine.PIN, "no_backup/campaign_control_v1.db"),
            "two keys" to listOf("no_backup/creation-scope/$a.creation-record.json", "no_backup/creation-scope/$b.creation-record.json"),
            "unknown no_backup" to listOf("no_backup/sharing-restart/request.json"),
        )) assertThrows(name, Exception::class.java) { TransferQuarantine.parse(manifest(paths), op) }
        val t2 = JSONObject(manifest(listOf("databases/community.db"))).put("route", "decisiveAbsent").toString()
        assertThrows("T2 route with the restart reason", Exception::class.java) { TransferQuarantine.parse(t2, op) }
    }

    /** EIO stand-in: a source the process cannot read (read permission removed) fails begin; nothing is written. */
    @Test fun anUnreadableSourceFailsBeginWithNoManifestNoStageAndNothingMoved() {
        damagedPhone()
        val journal = File(nb, "campaign_control_recovery_v1.json")
        assertTrue(journal.setReadable(false))
        assertFalse("precondition: the test process honours the permission", journal.canRead())
        val before = snapshot().filterKeys { it != "no_backup/campaign_control_recovery_v1.json" }
        assertThrows(Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey) }
        journal.setReadable(true)
        val ns = TransferQuarantine.namespace(app)
        assertTrue("no manifest and no stage", !ns.exists() || ns.list()!!.isEmpty())
        assertEquals(before, snapshot().filterKeys { it != "no_backup/campaign_control_recovery_v1.json" })
        assertTrue(journal.exists())
    }

    @Test fun evidenceVersionThreeKeepsTheIntakeFieldsAndReportsTheUserRestartState() {
        damagedPhone()
        val none = TransferQuarantine.evidence(app, shared)
        assertEquals(3, none.getInt("version"))
        assertEquals("v3 intake keys plus userRestart and communityRows",
            setOf("version", "sharedFiles", "decisive", "ledger", "quarantine", "sharedDbIncarnation", "creationReceipt", "userRestart", "communityRows"),
            none.keys().asSequence().toSet())
        assertEquals("none", none.getJSONObject("userRestart").getString("state"))
        assertTrue(none.getJSONObject("userRestart").isNull("id"))
        assertEquals(setOf("state", "id"), none.getJSONObject("userRestart").keys().asSequence().toSet())
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, TransferQuarantine.ROUTE_USER_RESTART, "sharedFiles", shared, communityKey)
        val open = TransferQuarantine.evidence(app, shared)
        assertEquals(listOf("inProgress", id), listOf(open.getJSONObject("userRestart").getString("state"), open.getJSONObject("userRestart").getString("id")))
        assertEquals("the quarantine field still counts every manifest", "inProgress", open.getJSONObject("quarantine").getString("state"))
        assertFalse(TransferQuarantine.completeUserRestart(app))
        TransferQuarantine.move(app, id); TransferQuarantine.recordKeys(app, id, keysV2(id)); TransferQuarantine.complete(app, id)
        val done = TransferQuarantine.evidence(app, shared)
        assertEquals(listOf("complete", id), listOf(done.getJSONObject("userRestart").getString("state"), done.getJSONObject("userRestart").getString("id")))
        // A completed legacy T2 quarantine on disk is excluded from active quarantine/userRestart reporting.
        clean(); damagedPhone()
        val t2 = UUID.randomUUID().toString()
        writeLegacyTransferFixture(t2, state = "complete")
        val transfer = TransferQuarantine.evidence(app, shared)
        assertEquals(listOf("none", "none"), listOf(transfer.getJSONObject("quarantine").getString("state"), transfer.getJSONObject("userRestart").getString("state")))
        assertFalse(TransferQuarantine.completeUserRestart(app))
        assertFalse(TransferQuarantine.hasUserRestartHistory(app))
        assertTrue(TransferQuarantine.noRestartOrTransferHistory(app))
        assertTrue(File(nb, "campaign_control_v1.db").exists())
    }

    private fun writeLegacyTransferFixture(id: String, route: String = "decisiveAbsent", state: String = "moving") {
        val dir = q(id).apply { mkdirs() }
        val db = at("databases/community.db")
        val entry = JSONObject().put("path", "databases/community.db").put("bytes", db.length())
            .put("sha256", sha(db)).put("moveAs", "databases/community.db")
        if (state != "moving") {
            val archived = File(dir, "files/databases/community.db").apply { parentFile!!.mkdirs() }
            db.copyTo(archived, overwrite = true)
        }
        val keysField: Any = if (state == "moving") JSONObject.NULL else {
            val keysFile = File(dir, "keys.json").apply { writeBytes(keysV2(id)) }
            JSONObject().put("file", "keys.json").put("sha256", sha(keysFile))
        }
        File(dir, "manifest.json").writeText(
            JSONObject().put("formatVersion", 1).put("quarantineId", id).put("route", route)
                .put("content", "sharedFiles").put("reason", "transferred_in_T2").put("state", state)
                .put("files", org.json.JSONArray().put(entry))
                .put("sharedDbIncarnation", JSONObject().put("state", "present").put("value", oldD).put("reason", "read"))
                .put("keys", keysField).put("createdAtMs", 1L).toString(),
        )
    }

    @Test fun completeUserRestartNeedsTheControlFamilyAndReadFailuresAreNotFolded() {
        // A complete restart that moved no control family is not a new installation unit for native.
        communityDb()
        restart()
        assertFalse(TransferQuarantine.completeUserRestart(app))
        assertTrue(TransferQuarantine.controlOpenAllowed(app))
        File(TransferQuarantine.namespace(app), "not-a-quarantine").writeText("x")
        assertFalse("unreadable inventory refuses the control open", TransferQuarantine.controlOpenAllowed(app))
        assertThrows("unreadable inventory is not 'no restart'", Exception::class.java) { TransferQuarantine.completeUserRestart(app) }
        assertThrows(Exception::class.java) { TransferQuarantine.evidence(app, shared) }
    }

    @Test fun anUnfinishedTransferQuarantineDoesNotBlockTheControlOpen() {
        damagedPhone()
        writeLegacyTransferFixture(UUID.randomUUID().toString(), state = "moving")
        assertTrue(TransferQuarantine.controlOpenAllowed(app))
        assertFalse(TransferQuarantine.communityOpenAllowed(app))
    }

    @Test fun restartEligibilityValuesStayInsideTheClosedLists() {
        RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", "planned", "8c2f1a3e-1b2c-4d5e-8f90-a1b2c3d4e5f6")
        for (phase in listOf("planned", "archived", "candidate", "awaiting_source", "awaiting_pending", "approving"))
            RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", phase, null)
        RestartEligibility(RestartVerdict.RESET_WITHOUT_WORKFLOW, null, null, null)
        RestartEligibility(RestartVerdict.UNREADABLE, "probe_io_failed", null, null)
        for ((name, make) in listOf<Pair<String, () -> Unit>>(
            "target with reason" to { RestartEligibility(RestartVerdict.UNBOUND_DAMAGE, "healthy", null, null) },
            "not_eligible without reason" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, null, null, null) },
            "unknown reason" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "other", null, null) },
            "unreadable reason under not_eligible" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "probe_io_failed", null, null) },
            "in progress without phase" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", null, null) },
            "approved is not in progress" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", "approved", null) },
            "phase outside recovery_in_progress" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "healthy", "planned", null) },
            "bound outside recovery_in_progress" to { RestartEligibility(RestartVerdict.DAMAGED_AFTER_RECOVERY, null, null, "8c2f1a3e-1b2c-4d5e-8f90-a1b2c3d4e5f6") },
            "bound not a UUID" to { RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", "candidate", "unsupported_source") },
        )) assertThrows(name, IllegalArgumentException::class.java) { make() }
        assertEquals(listOf("verdict", "reason", "planPhase", "planBound"),
            RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "healthy", null, null).wire().keys.toList())
    }

    @Test fun eligibilityNeverFoldsAMissingOrFailingPort() {
        RestartControl.port = null
        assertEquals(RestartEligibility.unreadable("port_missing"), RestartControl.eligibility(app))
        assertThrows(Exception::class.java) { RestartControl.controlLineage(app) }
        assertThrows(Exception::class.java) { RestartControl.claimColdOwner(app) }
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: Context): RestartEligibility = RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "made_up", null, null)
            override fun controlLineage(context: Context) = emptyList<String>()
            override fun claimColdOwner(context: Context) = Unit
        }
        assertEquals(RestartEligibility.unreadable("port_threw"), RestartControl.eligibility(app))
        RestartControl.port = port
        assertEquals(RestartVerdict.CONTROL_ROW_UNREADABLE, RestartControl.eligibility(app).verdict)
    }
}
