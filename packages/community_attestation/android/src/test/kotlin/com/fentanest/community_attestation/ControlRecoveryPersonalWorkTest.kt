package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.work.Data
import androidx.work.impl.WorkDatabase
import androidx.work.impl.model.WorkName
import androidx.work.impl.model.WorkSpec
import androidx.work.impl.model.WorkTag
import com.fentanest.app_file_storage.PersonalLoginWork
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryPersonalWorkTest {
    private data class WorkRow(
        val name: String,
        val worker: String,
        val tags: Set<String>,
        val input: Data = Data.EMPTY,
    )

    private val notification = "com.fentanest.mysafetyreport.NotificationWork"
    private val community = "com.fentanest.community_attestation.CommunityBackgroundWorker"
    private val loginTask = "standaloneDailyLoginCheck"
    private val loginName = "standalone-daily-login-check"
    private val loginDefinition = "fixed-entry-v1|standaloneDailyLoginCheck|86400000|21600000|true"
    private val login = WorkRow(loginName, community, setOf("community-task:$loginTask", community),
        Data.Builder().putString("task", loginTask).build())
    private val personal = listOf(
        WorkRow("notification-processing", notification, setOf(notification)),
        WorkRow("notification-processing-recovery", notification, setOf(notification)),
        login,
    )
    // Fixed catalogs of installations that can already have a stored pin and plan.
    private val oldCatalogs = listOf(
        "07d074639b4284068b1daf44bbc3841b25c406449ec7c910168c9bf1129dffcb",
        "a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1",
        "44c60612cb10f04ffe2ab5ef6a627013447b6c90efe75c28a1488594372b9d03",
        "b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee",
        "755eb70da3901c2feef6d1dc4b066901bbcbf4f4fdd535be3ad6cbd3efb66539",
        "1d15cdbb45429cec5a69fdd267947c8df52ccfc9f1d1ed64ede7883516cb45ed",
        "366646808e8055b0e8dd0cba572aea905d752633be853edb9bee9021136b6abd",
        "6a4af4b4e7f1befafbce4f4bef7b7a4342e130f8bb709e57e6042d7e3ab1e37e",
    )
    private val workDbName = "androidx.work.workdb"
    private val journalName = "campaign_control_recovery_v1.json"

    private fun world() = K1aWorld(withOwner = false).also {
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
    }

    private fun io(w: K1aWorld) = ControlRecoveryIo(w.app, w.root) {}
    private fun prefs(w: K1aWorld) = w.app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE)
    private fun capture(w: K1aWorld): Pair<NativeRecoveryAudit, NativeHistoryRead> {
        val storage = io(w)
        return ControlRecoveryInventory(w.app, storage, ControlRecoveryProbe(storage).inspect()).captureWithProducerReads()
    }

    private fun workDb(w: K1aWorld) = File(w.root, workDbName)

    private fun seedWork(w: K1aWorld, rows: List<WorkRow> = personal) {
        val regular = w.app.getDatabasePath(workDbName)
        regular.parentFile!!.mkdirs()
        val db = Room.databaseBuilder(w.app, WorkDatabase::class.java, workDbName)
            .allowMainThreadQueries().setJournalMode(RoomDatabase.JournalMode.TRUNCATE).build()
        try {
            db.openHelper.writableDatabase
            rows.forEach { row ->
                val id = uuid()
                db.workSpecDao().insertWorkSpec(WorkSpec(id, row.worker).apply { input = row.input })
                db.workNameDao().insert(WorkName(row.name, id))
                row.tags.forEach { db.workTagDao().insert(WorkTag(it, id)) }
            }
        } finally {
            db.close()
        }
        regular.copyTo(workDb(w))
        regular.delete()
    }

    private fun last(w: K1aWorld, row: JSONObject) {
        assertTrue(prefs(w).edit().putString("last:$loginTask", row.toString()).commit())
    }

    private fun loginResult(outcome: String = "executed", runId: String = uuid()) =
        obj("task" to loginTask, "run_id" to runId, "outcome" to outcome, "at_ms" to 0L)

    private fun seedPrefs(w: K1aWorld) {
        assertTrue(prefs(w).edit()
            .putString("definition:$loginName", loginDefinition)
            .putInt("schema:$loginName", 1)
            .commit())
        CommunityBackgroundWorker.record(w.app, loginTask, uuid(), "executed")
    }

    private fun observe(w: K1aWorld): JSONObject {
        val session = NativeCompletionSession.engine()
        try {
            return CampaignControl.recover(w.app, session, obj("protocol" to 2, "action" to "observe"))
        } finally {
            session.serial.shutdownNow()
        }
    }

    private fun assertFresh(audit: NativeRecoveryAudit, producer: NativeHistoryRead?) {
        val statuses = audit.json().getJSONObject("sources")
        assertEquals(12, statuses.length())
        statuses.keys().forEach { assertEquals(it, "absent", statuses.text(it)) }
        assertEquals(NativeHistoryRead.ABSENT, producer)
    }

    @Test fun notificationJobsAlonePermitGenesisBeforeTheFirstLoginCheck() = world().use { w ->
        seedWork(w, personal.filter { it.worker == notification })
        assertTrue(prefs(w).all.isEmpty())
        val (audit, producer) = capture(w)
        assertFresh(audit, producer)
        assertEquals("idle", observe(w).text("state"))
        assertNotNull(CampaignControl.get(w.app))
        assertNull(w.journal())
    }

    @Test fun actualPersonalJobsPermitGenesisAndHealthyReopen() {
        for (outcome in listOf("executed", "started", "schedule_registration_failed")) world().use { w ->
            seedWork(w)
            seedPrefs(w)
            if (outcome != "executed") {
                val run = if (outcome == "schedule_registration_failed") "registration" else uuid()
                CommunityBackgroundWorker.record(w.app, loginTask, run, outcome)
            }
            val (audit, producer) = capture(w)
            assertFresh(audit, producer)
            if (outcome == "started") {
                // Observe wins the race with get; its pin must be the same virgin inventory.
                assertEquals("idle", observe(w).text("state"))
            }
            assertNotNull(CampaignControl.get(w.app))
            val pin = ControlRecoveryOriginAudit(io(w)).load()!!
            assertFresh(pin.audit, pin.producerWorkLogs)
            assertNull(w.journal())
            val before = w.bytes(ORIGIN_PIN)
            resetCampaignControlForTest()
            assertEquals(RecoveryProbeKind.HEALTHY, ControlRecoveryProbe(io(w)).inspect().kind)
            assertNotNull(CampaignControl.get(w.app))
            assertEquals(before, w.bytes(ORIGIN_PIN))
        }
    }

    private fun assertWorkTrace(w: K1aWorld, label: String) {
        val read = capture(w).first.json().getJSONObject("sources").text("native.shared_work")
        assertTrue("$label: $read", read in setOf("present", "malformed"))
    }

    @Test fun localRegistrationEvidenceDoesNotMaskAnOldSharedOrUnclassifiedValue() = world().use { w ->
        seedWork(w)
        PersonalLoginWork.confirmRegistration(w.app)
        PersonalLoginWork.record(w.app, "first-run", "executed")
        fun read(): ControlRecoveryInventory.SharedHistoryRead {
            val storage = io(w)
            return ControlRecoveryInventory(w.app, storage, ControlRecoveryProbe(storage).inspect()).captureSharedHistory()
        }
        assertFresh(capture(w).first, capture(w).second)
        assertTrue(read().typedWork)
        assertFalse(read().rejectedWork)
        assertTrue(prefs(w).edit().putBoolean("old-unclassified", true).commit())
        assertWorkTrace(w, "unclassified legacy entry")
        assertTrue(read().rejectedWork)
    }

    @Test fun legacyBackupIsTheOnlyGenerationThatCanProveRegistration() = world().use { w ->
        seedWork(w)
        val storage = io(w)
        fun read() = ControlRecoveryInventory(w.app, storage, ControlRecoveryProbe(storage).inspect()).captureSharedHistory()
        val base = File(w.app.applicationInfo.dataDir, PersonalLoginWork.LEGACY_PATH).apply { parentFile!!.mkdirs() }
        val backup = File(base.path + ".bak")
        val definition = """<string name="${PersonalLoginWork.DEFINITION_KEY}">${PersonalLoginWork.DEFINITION}</string>"""
        val schema = """<int name="${PersonalLoginWork.SCHEMA_KEY}" value="1"/>"""
        fun committed(hasSchema: Boolean) = "<map>$definition${if (hasSchema) schema else ""}</map>"
        val uncommitted = committed(true)
        base.writeText(uncommitted)
        backup.writeText(committed(false))
        assertFalse(read().typedWork)
        assertEquals(uncommitted, base.readText())
        assertEquals(committed(false), backup.readText())
        backup.writeText(committed(true))
        assertTrue(base.delete())
        repeat(2) { assertTrue(read().typedWork) }
        assertFalse(base.exists())
        assertEquals(committed(true), backup.readText())
    }

    @Test fun workNameClassTagsAndPayloadMustAgreeOnTheSameRow() {
        val cases = mapOf(
            "shared upload" to WorkRow("community-upload-wake-v3", community, login.tags, login.input),
            "crossed notification class" to personal.first().copy(worker = community, tags = login.tags),
            "crossed login class" to login.copy(worker = notification, tags = setOf(notification)),
            "missing login tag" to login.copy(tags = setOf(community)),
            "extra login tag" to login.copy(tags = login.tags + notification),
            "missing notification tag" to personal.first().copy(tags = emptySet()),
            "extra notification tag" to personal.first().copy(tags = setOf(notification, community)),
            "wrong login name" to login.copy(name = "$loginName-other"),
            "wrong task" to login.copy(input = Data.Builder().putString("task", "community-upload-periodic").build()),
            "empty login payload" to login.copy(input = Data.EMPTY),
            "extra login input" to login.copy(input = Data.Builder().putString("task", loginTask).putBoolean("extra", true).build()),
            "notification with input" to personal.first().copy(input = login.input),
        )
        for ((label, row) in cases) world().use { w ->
            seedWork(w, listOf(row))
            assertWorkTrace(w, label)
        }
    }

    @Test fun orphanRowsMultipleNamesAndDamagedInputsAreNeverNeutral() {
        val empty = Data.EMPTY.toByteArray()
        val mutations = mapOf<String, (SQLiteDatabase) -> Unit>(
            "two names" to { it.execSQL("INSERT INTO WorkName SELECT 'notification-processing-recovery',id FROM WorkSpec") },
            "orphan WorkSpec" to { it.execSQL("DELETE FROM WorkName") },
            "orphan WorkName" to { it.execSQL("INSERT INTO WorkName VALUES ('notification-processing',?)", arrayOf(uuid())) },
            "orphan WorkTag" to { it.execSQL("INSERT INTO WorkTag VALUES (?,?)", arrayOf(notification, uuid())) },
            "corrupt input" to { it.execSQL("UPDATE WorkSpec SET input=?", arrayOf(empty.copyOf(6))) },
            "trailing payload" to { it.execSQL("UPDATE WorkSpec SET input=?", arrayOf(empty + byteArrayOf(1))) },
        )
        for ((label, mutate) in mutations) world().use { w ->
            seedWork(w, listOf(personal.first()))
            SQLiteDatabase.openDatabase(workDb(w).path, null, SQLiteDatabase.OPEN_READWRITE).use(mutate)
            assertWorkTrace(w, label)
        }
    }

    @Test fun missingOrNullInputIsNotNeutralEvenWithTheExactNameAndTags() {
        for (inputColumn in listOf("", ",input BLOB")) world().use { w ->
            val row = personal.first()
            val id = uuid()
            SQLiteDatabase.openOrCreateDatabase(workDb(w), null).use { db ->
                db.execSQL("PRAGMA user_version=24")
                for (table in listOf("Dependency", "WorkProgress", "Preference", "SystemIdInfo")) {
                    db.execSQL("CREATE TABLE $table (unused TEXT)")
                }
                db.execSQL("CREATE TABLE WorkSpec (id TEXT PRIMARY KEY,worker_class_name TEXT$inputColumn)")
                db.execSQL("CREATE TABLE WorkName (name TEXT,work_spec_id TEXT)")
                db.execSQL("CREATE TABLE WorkTag (tag TEXT,work_spec_id TEXT)")
                db.execSQL("CREATE TABLE room_master_table (id INTEGER PRIMARY KEY,identity_hash TEXT)")
                db.execSQL("INSERT INTO room_master_table VALUES (42,'08b926448d86528e697981ddd30459f7')")
                db.execSQL("INSERT INTO WorkSpec (id,worker_class_name) VALUES (?,?)", arrayOf(id, row.worker))
                db.execSQL("INSERT INTO WorkName VALUES (?,?)", arrayOf(row.name, id))
                db.execSQL("INSERT INTO WorkTag VALUES (?,?)", arrayOf(row.tags.single(), id))
            }
            assertWorkTrace(w, "input column: $inputColumn")
        }
    }

    @Test fun personalPrefsStayExactAndSharedExecutedRemainsATrace() {
        val cases = mapOf<String, (K1aWorld) -> Unit>(
            "extra field" to { w -> last(w, loginResult().put("extra", true)) },
            "missing field" to { w -> last(w, loginResult().apply { remove("run_id") }) },
            "empty run" to { w -> last(w, loginResult(runId = "")) },
            "negative time" to { w -> last(w, loginResult().put("at_ms", -1)) },
            "fractional time" to { w -> last(w, loginResult().put("at_ms", 1.5)) },
            "wrong task" to { w -> last(w, loginResult().put("task", CommunityBackgroundWorker.STATUS_TASK)) },
            "wrong outcome" to { w -> last(w, loginResult(outcome = "unknown")) },
            "wrong registration run" to { w -> last(w, loginResult(outcome = "schedule_registration_failed")) },
            "string schema" to { w -> prefs(w).edit().putString("schema:$loginName", "1").commit() },
            "wrong schema" to { w -> prefs(w).edit().putInt("schema:$loginName", 2).commit() },
            "almost exact definition" to { w -> prefs(w).edit().putString("definition:$loginName", loginDefinition.replace("86400000", "86400001")).commit() },
            "unknown key" to { w -> prefs(w).edit().putBoolean("unknown", true).commit() },
            "shared status executed" to { w -> CommunityBackgroundWorker.record(w.app, CommunityBackgroundWorker.STATUS_TASK, uuid(), "executed") },
            "shared diagnostics executed" to { w -> CommunityBackgroundWorker.record(w.app, CommunityBackgroundWorker.DIAGNOSTICS_TASK, uuid(), "executed") },
        )
        for ((label, fault) in cases) world().use { w ->
            seedPrefs(w)
            fault(w)
            assertWorkTrace(w, label)
        }
        world().use { w ->
            seedPrefs(w)
            assertTrue(prefs(w).edit().putLong("schema:$loginName", 1L).commit())
            val (audit, producer) = capture(w)
            assertFresh(audit, producer)
        }
    }

    @Test fun unboundScheduleTerminalsAndRetentionGapStillBlockGenesis() {
        for (outcome in listOf("completed", "request_failed")) world().use { w ->
            seedPrefs(w)
            val codes = JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
            val log = NativeWorkLogStore(File(w.root, "work_logs"), codes, installId = uuid(), context = w.app)
            val run = log.begin("unbound", "unbound", null, "schedule", "schedule", "2.7.9", "test")
            log.finish(run["execution_id"] as String, outcome, obj("attempted" to 1))
            assertLogBlocks(w, "present")
            assertEquals("BootstrapRequired", assertThrows(ControlError::class.java) { CampaignControl.get(w.app) }.code)
        }
        world().use { w ->
            val root = File(w.root, "work_logs").apply { mkdir() }
            val state = obj(
                "format_version" to 2, "install_id" to uuid(), "store_generation" to uuid(),
                "execution_high_water" to 0, "active" to obj(), "current" to obj(),
                "streams" to obj(uuid() to obj(
                    "owner" to "unbound", "ack_seq" to 0, "last_seq" to 1,
                    "gaps" to JSONArray(listOf(obj("from_seq" to 1, "to_seq" to 1, "reason" to "retention"))),
                )),
            )
            File(root, "state.json").writeText(state.toString())
            assertLogBlocks(w, "malformed")
            val reply = observe(w)
            assertEquals("recovering", reply.text("state"))
            assertEquals("awaiting_source", reply.text("phase"))
            assertFalse(w.control.exists())
        }
    }

    private fun assertLogBlocks(w: K1aWorld, status: String) {
        val (audit, producer) = capture(w)
        assertEquals(status, audit.json().getJSONObject("sources").text("native.shared_worklogs"))
        assertEquals(NativeHistoryRead.PRESENT, producer)
        assertFalse(ControlFamilyVerdict.freshGenesis(w.app, io(w), audit, pinStored = false))
    }

    @Test fun oldCatalogPinsAndPlansRemainByteIdenticalAcrossGetAndObserve() {
        for (catalog in oldCatalogs) world().use { w ->
            seedWork(w)
            seedPrefs(w)
            val previous = capture(w).first.withSourceRead("native.shared_work", NativeHistoryRead.PRESENT)
            val oldAudit = NativeRecoveryAudit(canonical(previous.json().put("catalogSha256", catalog)))
            assertEquals(previous.intake().toString(), oldAudit.intake().toString())
            val storage = io(w)
            val pin = ControlRecoveryOriginAudit(storage).store(OriginAuditPin(oldAudit, null))
            val plan = RecoveryPlan.planned(storage.inventory(), null, RecoveryOrigin.NONE).copy(nativeAudit = pin.audit.encoded)
            ControlRecoveryJournal(storage).commit(plan)
            val pinBytes = w.bytes(ORIGIN_PIN)!!
            val journalBytes = w.bytes(journalName)!!
            assertEquals("BootstrapRequired", assertThrows(ControlError::class.java) { CampaignControl.get(w.app) }.code)
            assertEquals(pinBytes, w.bytes(ORIGIN_PIN))
            assertEquals(journalBytes, w.bytes(journalName))
            assertEquals("recovering", observe(w).text("state"))
            assertFalse(w.control.exists())
            assertEquals(pinBytes, w.bytes(ORIGIN_PIN))
            assertEquals(journalBytes, w.bytes(journalName))
        }
    }

    @Test fun archivedB18PlanRetainsItsOriginalEncodedAudit() = world().use { w ->
        val relative = "test/fixtures/control_recovery_b18_pre_d519_journal.json"
        val fixture = generateSequence(File(requireNotNull(System.getProperty("user.dir")))) { it.parentFile }
            .map { File(it, relative) }.first(File::isFile)
        val bytes = fixture.readText()
        assertEquals("22f12be313f58d8a45f92f7a6ac1ce8c87be56f335c4d03a8a2597d87ad4f5ec", digest(bytes))
        val stored = File(w.root, journalName).apply { writeBytes(fixture.readBytes()) }
        val plan = checkNotNull(ControlRecoveryJournal(io(w)).read())
        val audit = NativeRecoveryAudit(checkNotNull(plan.nativeAudit))
        assertEquals("07d074639b4284068b1daf44bbc3841b25c406449ec7c910168c9bf1129dffcb",
            audit.json().text("catalogSha256"))
        assertEquals("malformed", audit.intake().getJSONObject("reads").text("activationTrace"))
        assertArrayEquals(fixture.readBytes(), stored.readBytes())
    }

    @Test fun cleanupReceiptDoesNotChangePinnedFirstShareOrItsStoredBytes() = world().use { w ->
        seedPrefs(w)
        val root = File(w.root, "work_logs")
        val codes = JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
        var time = 1795410000000L
        val log = NativeWorkLogStore(root, codes, { time }, context = w.app)
        val run = log.begin(null, "unbound", null, "rating", "upload", "2.7.12")
        log.finish(run["execution_id"] as String, "completed", obj("succeeded" to 1))
        time += java.util.concurrent.TimeUnit.DAYS.toMillis(14)
        log.metadata(uuid())
        val state = File(root, "state.json")
        val withReceipt = state.readText()
        assertTrue(JSONObject(withReceipt).has("cleanup_provenance"))
        val old = JSONObject(withReceipt).apply { remove("cleanup_provenance") }
        state.writeText(old.toString())
        assertLogBlocks(w, "malformed")
        assertEquals("recovering", observe(w).text("state"))
        val pin = checkNotNull(w.bytes(ORIGIN_PIN))
        val plan = checkNotNull(w.bytes(journalName))
        state.writeText(withReceipt)
        assertLogBlocks(w, "malformed")
        assertEquals("BootstrapRequired", assertThrows(ControlError::class.java) { CampaignControl.get(w.app) }.code)
        assertEquals("recovering", observe(w).text("state"))
        assertFalse(w.control.exists())
        assertEquals(pin, w.bytes(ORIGIN_PIN))
        assertEquals(plan, w.bytes(journalName))
    }

    @Test fun unregisteredCatalogOrMalformedSourceVectorRejectsIntake() = world().use { w ->
        val base = capture(w).first
        fun refuse(audit: JSONObject) {
            assertThrows(Exception::class.java) { NativeRecoveryAudit(canonical(audit)).intake() }
        }
        refuse(base.json().put("catalogSha256", "a".repeat(64)))
        // Unreleased B23 1st-candidate catalog must never be accepted.
        refuse(
            base.json().put(
                "catalogSha256",
                "1d9a6bec2d32754d37759b2a2a8e2175a540af50eac445c69dad9026e6005859",
            ),
        )
        val old = base.json().put("catalogSha256", oldCatalogs.last())
        old.getJSONObject("sources").put("native.shared_work", "unsupported")
        refuse(old)
        old.getJSONObject("sources").remove("native.shared_work")
        refuse(old)
    }

    @Test fun issue151InvariantsEmptyWorkDbAbsentAndSharedWriterBlockedBeforeOpen() = world().use { w ->
        // Before foreground T2 opens shared work (releaseCommunityFence), shared
        // schedule mutations are fenced off, so a transferred install cannot seed
        // a shared WorkSpec before T2 runs.
        val engine = Any()
        com.fentanest.app_file_storage.TransferQuarantine.call(
            w.app, "transferFenceCommunity", emptyMap<String, Any?>(), engine = engine,
        )
        try {
            assertNull(com.fentanest.app_file_storage.TransferQuarantine.tryAdmitSharedWriter(w.app))
        } finally {
            com.fentanest.app_file_storage.TransferQuarantine.call(
                w.app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to false), engine = engine,
            )
        }
        assertNull(com.fentanest.app_file_storage.TransferQuarantine.tryAdmitSharedWriter(w.app))
        // An empty WorkDB (e.g. created by WorkManager initialization on package
        // replace before any WorkSpec is enqueued) reports ABSENT, not PRESENT.
        seedWork(w, emptyList())
        assertTrue(workDb(w).exists())
        val (audit, producer) = capture(w)
        assertEquals("absent", audit.json().getJSONObject("sources").getString("native.shared_work"))
        assertEquals(NativeHistoryRead.ABSENT, producer)
        assertFalse(
            readWorkSnapshots(
                com.fentanest.app_file_storage.RecoveryReadStorage(w.app),
                listOf(com.fentanest.app_file_storage.RecoveryReadStorage.Root.NO_BACKUP),
            ),
        )
    }
}
