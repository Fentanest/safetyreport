package com.fentanest.app_file_storage

import android.app.Application
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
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
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.nio.file.StandardOpenOption.READ
import java.security.MessageDigest

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class SharedHistoryRestartOwnerTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val root: File get() = TransferQuarantine.dataRoot(app)
    private val noBackup: File get() = app.noBackupFilesDir
    private val engine = Any()
    private val owner = "owner-v2"
    private val id = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private val db: File get() = File(root, "databases/community.db")
    private val record: File get() = File(noBackup, "sharing-restart/request.json")
    private val quarantine: File get() = File(TransferQuarantine.namespace(app), id)
    private var nativeRef = "ab".repeat(32)
    private var claim = false

    @Before fun prepare() {
        File(root, "databases").mkdirs()
        app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE).edit().clear().commit()
        // Robolectric's path stat is a stub, while fstat of the held descriptor is real.
        PrivateFiles.pathIdentityForTest = { file ->
            val stat = Files.readAttributes(file.toPath(), "unix:dev,ino")
            longArrayOf((stat["dev"] as Number).toLong(), (stat["ino"] as Number).toLong())
        }
        NativeStorage.systemCallsForTest = object : StorageSystemCalls {
            override fun syncDirectory(directory: File) = FileChannel.open(directory.toPath(), READ).use { it.force(true) }
            override fun rename(from: File, to: File) { Files.move(from.toPath(), to.toPath(), ATOMIC_MOVE, REPLACE_EXISTING) }
            override fun remove(file: File) { Files.delete(file.toPath()) }
        }
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: Context) = RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "control_family_lost", null, null)
            override fun controlLineage(context: Context) = emptyList<String>()
            override fun claimColdOwner(context: Context) { claim = true }
            override fun sharedFamilyForRestart() = listOf("databases/community.db", PersonalLoginWork.LEGACY_PATH)
            override fun <T> withSharedHistoryRead(
                context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
            ): T {
                check(coldEngine == null || (claim && coldEngine === engine))
                return read(SharedHistoryControlRead(
                    eligibility(context),
                    SharedHistoryCandidate.AbsentFamily(SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN, emptyList(), nativeRef),
                    { check(claim && coldEngine === engine) },
                ))
            }
        }
        DatabaseBridge.attach(owner, engine)
    }

    @After fun clean() {
        TransferQuarantine.detachForeground(engine, fileQueueDrained = true)
        if (TransferQuarantine.processFence) TransferQuarantine.processFence = false
        DatabaseBridge.detach(owner)
        RestartControl.port = null
        OwnerTransfer.reader = null
        RestartRequest.writeStepForTest = null
        TransferQuarantine.beginStepForTest = null
        TransferQuarantine.moveStepForTest = null
        NativeStorage.systemCallsForTest = null
        PrivateFiles.pathIdentityForTest = null
        File(noBackup, "sharing-restart").deleteRecursively()
        File(noBackup, "creation-scope").deleteRecursively()
        File(noBackup, "native_origin_audit_v1.json").delete()
        for (suffix in listOf("", "-wal", "-shm", "-journal")) {
            File(noBackup, "campaign_control_v1.db$suffix").delete()
        }
        for (suffix in listOf("", ".new", ".bak")) {
            File(noBackup, "campaign_control_recovery_v1.json$suffix").delete()
        }
        TransferQuarantine.namespace(app).deleteRecursively()
        File(app.cacheDir, "sharing-restart-reads").deleteRecursively()
    }

    private fun call(method: String, vararg args: Pair<String, Any?>, binding: Any = engine): Any? =
        TransferQuarantine.call(app, method, args.toMap(), binding)

    private fun request(ref: String) = JSONObject().put("formatVersion", 2).put("restartId", id)
        .put("state", "requested").put("eligibility", "shared_control_history_blocked").put("sourceRef", ref)
        .put("requestedAtSec", 2).put("failedStarts", 0).put("quarantineId", JSONObject.NULL).put("outcome", JSONObject.NULL)

    private fun capture() = call("transferRestartInspectHistory") as Map<*, *>
    private fun confirm(capture: Map<*, *>): Any? = call(
        "transferRestartConfirmHistory", "captureId" to capture["captureId"],
        "request" to request(capture["sourceRef"] as String).toString(),
    )
    private fun begin(capture: Map<*, *>): Any? =
        call("transferRestartBeginHistory", "captureId" to capture["captureId"], "id" to id)

    private fun <T> withFences(body: () -> T): T {
        call("transferFenceCommunity")
        val personal = File(root, "databases/standalone_reports.db")
        val drain = DatabaseBridge.call(app, "dbDrain", mapOf("path" to personal.path), owner)
        val exchange = DatabaseBridge.call(app, "dbExchange", mapOf("token" to drain), owner)
        val slot = CreationScopeRecord.fileFor(CreationScopeRecord.root(app), db.path)
        slot.parentFile!!.mkdirs()
        val hold = PrivateFiles.holdExclusive(app, slot.path + ".lock", engine)
        try {
            call("transferRestartClaim")
            return body()
        } finally {
            PrivateFiles.releaseHold(hold)
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to exchange), owner)
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to drain), owner)
            call("transferReleaseCommunityFence", "allowSharedWork" to false)
        }
    }

    @Test fun exportedCopyDoesNotInventAnAndroidMetadataTable() {
        SQLiteDatabase.openDatabase(
            db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(id))
        }
        fun checkCatalog(file: File) {
            SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READONLY).use { sql ->
                sql.rawQuery("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", null).use {
                    assertTrue(it.moveToFirst())
                    assertEquals("meta", it.getString(0))
                    assertFalse("export must not add a locale table", it.moveToNext())
                }
                sql.rawQuery("SELECT value FROM meta WHERE key='db_incarnation'", null).use {
                    assertTrue(it.moveToFirst())
                    assertEquals(id, it.getString(0))
                    assertFalse(it.moveToNext())
                }
            }
        }

        val before = db.readBytes()
        checkCatalog(db)
        val first = capture()
        assertEquals("absent_family", first["status"])
        checkCatalog(File(first["snapshotPath"] as String))
        assertEquals(true, confirm(first))
        call("transferRestartReleaseHistory", "captureId" to first["captureId"])
        val next = capture()
        assertEquals("absent_family", next["status"])
        assertEquals(first["sourceRef"], next["sourceRef"])
        checkCatalog(File(next["snapshotPath"] as String))
        assertArrayEquals(before, db.readBytes())
    }

    @Test fun exportedCopyPreservesLocaleTableFromLegacyPlatformWriter() {
        // sqflite_android 2.4.2+3 opened community.db with these flags.
        SQLiteDatabase.openDatabase(db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY).use { sql ->
            sql.disableWriteAheadLogging()
            sql.rawQuery("PRAGMA journal_mode=DELETE", null).use { assertTrue(it.moveToFirst()) }
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(id))
        }
        fun readLocale(file: File): String {
            return SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READONLY).use { sql ->
                sql.rawQuery("SELECT sql FROM sqlite_master WHERE name='android_metadata'", null).use {
                    assertTrue(it.moveToFirst())
                    assertEquals("CREATE TABLE android_metadata (locale TEXT)", it.getString(0))
                }
                sql.rawQuery("SELECT locale FROM android_metadata", null).use {
                    assertTrue(it.moveToFirst())
                    val locale = it.getString(0)
                    assertFalse(it.moveToNext())
                    locale
                }
            }
        }

        val before = db.readBytes()
        val locale = readLocale(db)
        val first = capture()
        assertEquals("absent_family", first["status"])
        assertEquals(locale, readLocale(File(first["snapshotPath"] as String)))
        assertEquals(true, confirm(first))
        assertArrayEquals(before, db.readBytes())
    }

    @Test fun requestFixtureIsStrictAndMalformedIsPending() {
        val fixture = listOf("../test/fixtures/sharing_restart_request_v2.json", "packages/app_file_storage/test/fixtures/sharing_restart_request_v2.json")
            .map(::File).first(File::isFile)
        val cases = JSONObject(fixture.readText()).getJSONArray("cases")
        record.parentFile!!.mkdirs()
        for (i in 0 until cases.length()) {
            val item = cases.getJSONObject(i)
            val name = item.getString("name")
            val text = item.getString("text")
            record.writeText(text)
            assertEquals(name, item.get("state").takeUnless { it == JSONObject.NULL }, RestartRequest.parse(text.toByteArray()))
            assertEquals(name, item.getBoolean("pending"), TransferQuarantine.restartRequestPending(app))
        }
    }

    @Test fun requestCutsLeaveNoRequestOrTheSameDurableRequest() {
        for (point in listOf("request_written", "request_file_synced", "request_moved", "request_directory_synced")) {
            record.parentFile!!.deleteRecursively()
            val source = capture()
            RestartRequest.writeStepForTest = { if (it == point) error("cut") }
            assertThrows(IllegalStateException::class.java) { confirm(source) }
            val survives = point in setOf("request_moved", "request_directory_synced")
            assertEquals(point, survives, TransferQuarantine.restartRequestPending(app))
            RestartRequest.writeStepForTest = null
            assertEquals(!survives, confirm(source))
            assertEquals(id, (RestartRequest.read(app) as RestartRequest.Read.Present).record.id)
            assertFalse(quarantine.exists())
            call("transferRestartReleaseHistory", "captureId" to source["captureId"])
        }
    }

    @Test fun v2FencesOneEmptyMoveAndOneGenesis() {
        val personal = File(root, "databases/standalone_reports.db").apply { writeText("personal records") }
        val work = File(noBackup, "work_logs/state.json").apply { parentFile!!.mkdirs(); writeText("work log") }
        val originals = listOf(personal, work).associateWith { it.readBytes() }
        val source = capture()
        assertEquals("absent_family", source["status"])
        assertEquals(true, confirm(source))
        assertEquals(false, confirm(source))
        assertFalse(quarantine.exists())
        assertThrows(IllegalStateException::class.java) { begin(source) }
        assertThrows(IllegalStateException::class.java) {
            call("transferRestartBegin", "id" to id, "sharedFiles" to emptyList<String>(),
                "communityKey" to CreationScopeRecord.keyFor(db.path))
        }
        withFences {
            val ref = nativeRef
            nativeRef = "ef".repeat(32)
            assertEquals("source_changed", begin(source))
            nativeRef = ref
            assertFalse(quarantine.exists())
            for (point in listOf("hashed", "staged", "manifestWritten")) {
                TransferQuarantine.beginStepForTest = { if (it == point) error("cut") }
                assertThrows(IllegalStateException::class.java) { begin(source) }
                assertFalse(point, quarantine.exists())
            }
            TransferQuarantine.beginStepForTest = { if (it == "committed") error("cut") }
            assertThrows(IllegalStateException::class.java) { begin(source) }
            TransferQuarantine.beginStepForTest = null
            val manifest = JSONObject(File(quarantine, "manifest.json").readText())
            assertEquals("user_confirmed_shared_control_history_restart", manifest.getString("reason"))
            assertEquals(0, manifest.getJSONArray("files").length())
            assertEquals("moving", call("transferRestartResumeHistory", "id" to id))
            assertThrows(IllegalStateException::class.java) { call("transferQuarantineMove", "id" to id, binding = Any()) }
            call("transferQuarantineMove", "id" to id)
            val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
            call("transferQuarantineRecordKeys", "id" to id, "keys" to keys)
            assertEquals("keysRecorded", call("transferRestartResumeHistory", "id" to id))
            call("transferQuarantineComplete", "id" to id)
            assertEquals("complete", call("transferRestartResumeHistory", "id" to id))
            val applied = request(source["sourceRef"] as String).put("state", "applied")
                .put("outcome", "applied").put("quarantineId", id)
            call("transferRestartUpdateHistory", "request" to applied.toString())
        }
        assertEquals(id, TransferQuarantine.restartGenesisTarget(app))
        TransferQuarantine.markRestartGenesisStarted(app, id)
        TransferQuarantine.markRestartGenesisConsumed(app, id)
        assertNull(TransferQuarantine.restartGenesisTarget(app))
        assertFalse(TransferQuarantine.restartRequestPending(app))
        originals.forEach { (file, bytes) -> assertArrayEquals(bytes, file.readBytes()) }
    }

    @Test fun sameLengthPersonalXmlChangeInvalidatesHistoryRevisionAndUnchangedBytesStillMove() {
        val prefs = app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE)
        val xml = File(root, PersonalLoginWork.LEGACY_PATH)
        fun legacyRun(run: String) {
            assertTrue(prefs.edit().putString(PersonalLoginWork.LAST_KEY,
                PersonalLoginWork.Last(run, "executed", 1).json().toString()).commit())
        }
        legacyRun("aa")
        val original = xml.readBytes()
        val captured = capture()
        assertEquals(true, confirm(captured))
        withFences {
            legacyRun("bb")
            assertEquals(original.size.toLong(), xml.length())
            assertEquals("source_changed", begin(captured))
            assertFalse(quarantine.exists())

            legacyRun("aa")
            assertArrayEquals(original, xml.readBytes())
            assertEquals("started", begin(captured))
            call("transferQuarantineMove", "id" to id)
            val archived = File(quarantine, "files/${PersonalLoginWork.LEGACY_PATH}")
            assertArrayEquals(original, archived.readBytes())
        }
    }

    @Test fun restartCannotConfirmOrMoveAnUnrepresentableLegacyBackupFamily() {
        val captured = capture()
        val base = File(root, PersonalLoginWork.LEGACY_PATH).apply { parentFile!!.mkdirs() }
        val backup = File(base.path + ".bak")
        for (hasBase in listOf(false, true)) {
            if (hasBase) base.writeText("<map/>")
            backup.writeText("<map/>")
            assertThrows(RecoverySourceFailure::class.java) { capture() }
            assertThrows(RecoverySourceFailure::class.java) { confirm(captured) }
            assertFalse(record.exists())
            assertThrows(RecoverySourceFailure::class.java) {
                TransferQuarantine.begin(app, id, "userRestart", "sharedFiles",
                    listOf(PersonalLoginWork.LEGACY_PATH), CreationScopeRecord.keyFor(db.path))
            }
            assertFalse(quarantine.exists())
            assertEquals("<map/>", backup.readText())
            assertEquals(hasBase, base.exists())
        }
    }

    @Test fun publishedHistoryCannotResumeAfterAnActiveBackupAppears() {
        val base = File(root, PersonalLoginWork.LEGACY_PATH).apply {
            parentFile!!.mkdirs()
            writeText("""<map><string name="ordinary-history">original</string></map>""")
        }
        val captured = capture()
        assertEquals(true, confirm(captured))
        withFences {
            assertEquals("started", begin(captured))
            val manifest = File(quarantine, "manifest.json")
            val original = manifest.readBytes()
            val backup = File(base.path + ".bak").apply { writeText("<map/>") }
            assertThrows(RecoverySourceFailure::class.java) {
                call("transferRestartResumeHistory", "id" to id)
            }
            assertThrows(RecoverySourceFailure::class.java) {
                call("transferQuarantineMove", "id" to id)
            }
            assertArrayEquals(original, manifest.readBytes())
            assertEquals("<map/>", backup.readText())
            assertTrue(base.isFile)
            assertFalse(File(quarantine, "files/${PersonalLoginWork.LEGACY_PATH}").exists())
        }
    }

    @Test fun dbChangesInvalidateCaptureAndACommittedMoveResumesByItsManifest() {
        SQLiteDatabase.openOrCreateDatabase(db, null).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(id))
        }
        val source = capture()
        assertEquals("absent_family", source["status"])
        assertTrue(File(source["snapshotPath"] as String).isFile)
        assertEquals(true, confirm(source))
        withFences {
            SQLiteDatabase.openDatabase(db.path, null, SQLiteDatabase.OPEN_READWRITE).use { sql ->
                sql.execSQL("INSERT INTO meta VALUES ('next_revision','2')")
            }
            assertEquals("source_changed", begin(source))
            assertFalse(quarantine.exists())
            val sameIncarnation = capture()
            assertEquals(source["sourceRef"], sameIncarnation["sourceRef"])
            val bytes = db.readBytes()
            assertEquals("started", begin(sameIncarnation))
            TransferQuarantine.moveStepForTest = { error("cut") }
            assertThrows(IllegalStateException::class.java) { call("transferQuarantineMove", "id" to id) }
            TransferQuarantine.moveStepForTest = null
            assertFalse(db.exists())
            assertEquals("moving", call("transferRestartResumeHistory", "id" to id))
            call("transferQuarantineMove", "id" to id)
            assertArrayEquals(bytes, File(quarantine, "files/databases/community.db").readBytes())
        }
    }

    private fun sha256Text(value: String): String =
        MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
            .joinToString("") { "%02x".format(it) }

    private fun deleteDbFamily() {
        for (suffix in listOf("", "-wal", "-shm", "-journal")) {
            File(root, "databases/community.db$suffix").delete()
        }
    }

    @Test fun preIncarnationCommunityDbWithoutAuthorityTableOrWithEmptyAuthorityCapturesAsAbsentAndMoves() {
        val absentDbRef = sha256Text(JSONArray(listOf("shared-history-v2", nativeRef, "absent")).toString())
        val personal = File(root, "databases/standalone_reports.db").apply { writeText("personal records") }
        val personalBytes = personal.readBytes()

        for (createEmptyAuthority in listOf(false, true)) {
            deleteDbFamily()
            record.parentFile!!.deleteRecursively()
            TransferQuarantine.namespace(app).deleteRecursively()

            SQLiteDatabase.openDatabase(
                db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            ).use { sql ->
                sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                sql.execSQL("INSERT INTO meta VALUES ('schema_version', '5')")
                if (createEmptyAuthority) {
                    sql.execSQL("CREATE TABLE auth_authority (id INTEGER PRIMARY KEY, db_incarnation TEXT NOT NULL)")
                }
            }

            val baseIdentity = RecoveryReadStorage(app).sqlite(RecoveryReadStorage.Root.DATABASES, "community.db") {
                checkNotNull(it).baseIdentity
            }
            val expectedRef = sha256Text(JSONArray(listOf("shared-history-v2", nativeRef, "$baseIdentity:absent")).toString())
            assertNotEquals("present pre-incarnation DB ref must differ from absent-DB ref", absentDbRef, expectedRef)

            val dbBytes = db.readBytes()
            val captured = capture()
            assertEquals("createEmptyAuthority=$createEmptyAuthority", "absent_family", captured["status"])
            assertEquals("createEmptyAuthority=$createEmptyAuthority", expectedRef, captured["sourceRef"])
            assertTrue(File(captured["snapshotPath"] as String).isFile)
            assertEquals(true, confirm(captured))

            val storedJson = JSONObject(record.readText())
            assertEquals(2, storedJson.getInt("formatVersion"))
            assertEquals("shared_control_history_blocked", storedJson.getString("eligibility"))
            assertEquals(expectedRef, storedJson.getString("sourceRef"))
            assertEquals(9, storedJson.length())

            withFences {
                assertEquals("started", begin(captured))
                call("transferQuarantineMove", "id" to id)
                val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
                call("transferQuarantineRecordKeys", "id" to id, "keys" to keys)
                call("transferQuarantineComplete", "id" to id)
                val applied = request(expectedRef).put("state", "applied")
                    .put("outcome", "applied").put("quarantineId", id)
                call("transferRestartUpdateHistory", "request" to applied.toString())
            }
            assertFalse(db.exists())
            assertArrayEquals(dbBytes, File(quarantine, "files/databases/community.db").readBytes())
            assertArrayEquals(personalBytes, personal.readBytes())
            assertEquals(id, TransferQuarantine.restartGenesisTarget(app))
            call("transferRestartReleaseHistory", "captureId" to captured["captureId"])
        }
    }

    @Test fun missingIncarnationWithAuthAuthorityRowIsUnknown() {
        SQLiteDatabase.openDatabase(
            db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            sql.execSQL("INSERT INTO meta VALUES ('schema_version', '5')")
            sql.execSQL("CREATE TABLE auth_authority (id INTEGER PRIMARY KEY, db_incarnation TEXT NOT NULL)")
            sql.execSQL("INSERT INTO auth_authority VALUES (1, ?)", arrayOf(id))
        }
        val result = capture()
        assertEquals("unknown", result["status"])
        assertNull(result["sourceRef"])
        assertNull(result["snapshotPath"])
    }

    @Test fun malformedIncarnationMissingMetaOrCorruptDbIsUnknown() {
        // 1) Non-UUID string (including literal "absent")
        for (bad in listOf("not-a-uuid", "absent", "")) {
            deleteDbFamily()
            SQLiteDatabase.openDatabase(
                db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            ).use { sql ->
                sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(bad))
            }
            val result = capture()
            assertEquals("bad string incarnation '$bad'", "unknown", result["status"])
        }

        // 2) Integer value for db_incarnation
        deleteDbFamily()
        SQLiteDatabase.openDatabase(
            db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value)")
            sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', 12345)")
        }
        assertEquals("integer incarnation", "unknown", capture()["status"])

        // 3) Missing meta table (empty/foreign SQLite DB)
        deleteDbFamily()
        SQLiteDatabase.openDatabase(
            db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE other_table (k TEXT)")
        }
        assertEquals("missing meta table", "unknown", capture()["status"])

        // 4) Corrupt SQLite bytes
        deleteDbFamily()
        db.writeBytes("not a valid sqlite database file".toByteArray())
        assertEquals("corrupt sqlite", "unknown", capture()["status"])
    }

    @Test fun auxiliaryFileOutsideAllowlistFailsClosedAsUnknown() {
        val prevPort = RestartControl.port!!
        val spike = File(root, "files/attestation_spike.token").apply {
            parentFile!!.mkdirs()
            writeText("token-bytes")
        }
        try {
            RestartControl.port = object : RestartControlPort by prevPort {
                override fun sharedFamilyForRestart() = listOf(
                    "databases/community.db",
                    PersonalLoginWork.LEGACY_PATH,
                    "files/attestation_spike.token",
                )
            }
            val blocked = capture()
            assertEquals("unknown", blocked["status"])
            assertNull(blocked["sourceRef"])

            assertTrue(spike.delete())
            val allowed = capture()
            assertEquals("absent_family", allowed["status"])
            call("transferRestartReleaseHistory", "captureId" to allowed["captureId"])
        } finally {
            spike.delete()
            RestartControl.port = prevPort
        }
    }

    @Test fun restartRequestWriteV2RejectsEligibilityOrSourceReasonMutation() {
        val v1SourceMismatch = """{"formatVersion":1,"restartId":"$id","state":"requested","eligibility":"source_mismatch_during_recovery","sourceReason":"source_community_absent","requestedAtSec":10,"quarantineId":null,"outcome":null,"failedStarts":0}"""
        val parsedV1 = checkNotNull(RestartRequest.parseRecord(v1SourceMismatch.toByteArray()))
        assertEquals("source_mismatch_during_recovery", parsedV1.eligibility)
        assertEquals("source_community_absent", parsedV1.sourceReason)

        val ref = "cd".repeat(32)
        val initialBytes = request(ref).toString().toByteArray()
        assertEquals("installed", RestartRequest.installInitial(app, initialBytes))
        val current = (RestartRequest.read(app) as RestartRequest.Read.Present).record
        assertEquals("shared_control_history_blocked", current.eligibility)
        assertNull(current.sourceReason)

        val nextAppliedBytes = request(ref).put("state", "applied")
            .put("outcome", "applied").put("quarantineId", id).toString().toByteArray()
        val beforeDisk = record.readBytes()

        assertThrows("eligibility change must be rejected", IllegalStateException::class.java) {
            RestartRequest.writeV2(app, nextAppliedBytes, current.copy(eligibility = "unbound_legacy_store_blocked"))
        }
        assertArrayEquals(beforeDisk, record.readBytes())

        assertThrows("sourceReason change must be rejected", IllegalStateException::class.java) {
            RestartRequest.writeV2(app, nextAppliedBytes, current.copy(sourceReason = "source_community_absent"))
        }
        assertArrayEquals(beforeDisk, record.readBytes())

        // Same eligibility and sourceReason succeeds.
        RestartRequest.writeV2(app, nextAppliedBytes, current)
        val after = (RestartRequest.read(app) as RestartRequest.Read.Present).record
        assertEquals("applied", after.state)
        assertEquals("shared_control_history_blocked", after.eligibility)
        assertNull(after.sourceReason)
    }

    @Test fun historyRestartManifestRejectsControlDbAndAllowsOnlyRecoveryJournal() {
        val ref = "ab".repeat(32)
        fun historyManifest(paths: List<String>): JSONObject = JSONObject()
            .put("formatVersion", 2)
            .put("quarantineId", id)
            .put("route", "userRestart")
            .put("content", "sharedFiles")
            .put("reason", "user_confirmed_shared_control_history_restart")
            .put("state", "moving")
            .put("sourceRef", ref)
            .put("files", JSONArray().apply {
                paths.forEach { path ->
                    put(JSONObject().put("path", path).put("bytes", 1).put("sha256", "0".repeat(64)).put("moveAs", path))
                }
            })
            .put("sharedDbIncarnation", JSONObject())
            .put("keys", JSONObject.NULL)
            .put("createdAtMs", 1L)

        // campaign_control_v1.db (and its sidecars) must be rejected by BOTH parse and validateHistoryMovePaths.
        for (forbidden in listOf(
            "no_backup/campaign_control_v1.db",
            "no_backup/campaign_control_v1.db-wal",
            "no_backup/campaign_control_v1.db-shm",
            "no_backup/campaign_control_v1.db-journal",
        )) {
            val bad = historyManifest(listOf(forbidden))
            assertThrows("parse must reject $forbidden", IllegalArgumentException::class.java) {
                TransferQuarantine.parse(bad.toString(), id)
            }
            assertThrows("validateHistoryMovePaths must reject $forbidden", IllegalArgumentException::class.java) {
                TransferQuarantine.validateHistoryMovePaths(app, bad)
            }
        }

        // no_backup/campaign_control_recovery_v1.json is allowed by BOTH parse and validateHistoryMovePaths.
        val good = historyManifest(listOf("no_backup/campaign_control_recovery_v1.json", "databases/community.db"))
        TransferQuarantine.parse(good.toString(), id)
        TransferQuarantine.validateHistoryMovePaths(app, good)
    }

    private fun unboundRequest(
        ref: String,
        reason: String = "permanent_authority_instance_lost",
    ) = JSONObject().put("formatVersion", 2).put("restartId", id)
        .put("state", "requested").put("eligibility", RestartRequest.UNBOUND_LEGACY)
        .put("sourceReason", reason).put("sourceRef", ref)
        .put("requestedAtSec", 2).put("failedStarts", 0)
        .put("quarantineId", JSONObject.NULL).put("outcome", JSONObject.NULL)

    private fun createCommunityDb(withIncarnation: Boolean = true) {
        deleteDbFamily()
        SQLiteDatabase.openDatabase(
            db.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            if (withIncarnation) {
                sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(id))
            } else {
                sql.execSQL("INSERT INTO meta VALUES ('schema_version', '5')")
            }
        }
    }

    private fun installUnboundPort(
        lineageProvider: () -> List<String>,
        familyProvider: () -> List<String> = { listOf("databases/community.db", PersonalLoginWork.LEGACY_PATH) },
    ) {
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: Context) =
                RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "healthy", null, null)
            override fun controlLineage(context: Context) = lineageProvider()
            override fun claimColdOwner(context: Context) { claim = true }
            override fun sharedFamilyForRestart() = familyProvider()
            override fun <T> withSharedHistoryRead(
                context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
            ): T {
                check(coldEngine == null || (claim && coldEngine === engine))
                return read(SharedHistoryControlRead(
                    eligibility(context),
                    SharedHistoryCandidate.UnboundFreshFamily(lineageProvider(), nativeRef),
                    { check(claim && coldEngine === engine) },
                ))
            }
        }
    }

    @Test fun unboundFreshEndToEndBranchBAndBranchAMoveControlPinAndCommunityDbWithoutTouchingPersonalDb() {
        OwnerTransferEvidence.install()
        val personal = File(root, "databases/standalone_reports.db").apply { writeText("personal records stay untouched") }
        val personalBytes = personal.readBytes()

        for ((branchA, reason) in listOf(
            false to "permanent_pre_authority_trace_unadoptable",
            true to "permanent_authority_instance_lost",
        )) {
            record.parentFile!!.deleteRecursively()
            TransferQuarantine.namespace(app).deleteRecursively()
            File(noBackup, "native_origin_audit_v1.json").delete()
            for (suffix in listOf("", "-wal", "-shm", "-journal")) {
                File(noBackup, "campaign_control_v1.db$suffix").delete()
            }
            createCommunityDb(withIncarnation = branchA)
            val dbBytes = db.readBytes()

            val controlDb = File(noBackup, "campaign_control_v1.db")
            val controlWal = File(noBackup, "campaign_control_v1.db-wal")
            val pinFile = File(noBackup, "native_origin_audit_v1.json")
            val lineage = if (branchA) {
                controlDb.writeText("control-ledger-bytes")
                controlWal.writeText("control-wal-bytes")
                pinFile.writeText("""{"format":2}""")
                listOf("no_backup/campaign_control_v1.db", "no_backup/campaign_control_v1.db-wal")
            } else {
                emptyList()
            }
            val controlBytes = if (branchA) controlDb.readBytes() else null
            val walBytes = if (branchA) controlWal.readBytes() else null
            val pinBytes = if (branchA) pinFile.readBytes() else null

            installUnboundPort(lineageProvider = { lineage })

            val baseIdentity = RecoveryReadStorage(app).sqlite(RecoveryReadStorage.Root.DATABASES, "community.db") {
                checkNotNull(it).baseIdentity
            }
            val incText = if (branchA) id else "absent"
            val expectedRef = sha256Text(JSONArray(listOf("unbound-legacy-v2", nativeRef, "$baseIdentity:$incText")).toString())
            val absentDomainRef = sha256Text(JSONArray(listOf("shared-history-v2", nativeRef, "$baseIdentity:$incText")).toString())
            assertNotEquals("domain tags must separate sourceRef", absentDomainRef, expectedRef)

            val captured = capture()
            assertEquals("branchA=$branchA", setOf("original", "status", "kind", "sourceRef", "captureId", "snapshotPath", "captureRetryPath"), captured.keys)
            assertEquals("unbound_fresh", captured["status"])
            assertEquals("unbound_fresh", captured["kind"])
            assertEquals(expectedRef, captured["sourceRef"])
            assertNotNull(captured["snapshotPath"])
            assertTrue(File(captured["snapshotPath"] as String).isFile)

            val reqJson = unboundRequest(expectedRef, reason)
            assertEquals(true, call(
                "transferRestartConfirmHistory",
                "captureId" to captured["captureId"],
                "request" to reqJson.toString(),
            ))
            val stored = JSONObject(record.readText())
            assertEquals(10, stored.length())
            assertEquals(RestartRequest.UNBOUND_LEGACY, stored.getString("eligibility"))
            assertEquals(reason, stored.getString("sourceReason"))

            withFences {
                assertEquals("started", begin(captured))
                val manifest = JSONObject(File(quarantine, "manifest.json").readText())
                assertEquals(TransferQuarantine.UNBOUND_LEGACY_RESTART, manifest.getString("reason"))
                assertEquals(expectedRef, manifest.getString("sourceRef"))
                assertEquals("moving", call("transferRestartResumeHistory", "id" to id))
                call("transferQuarantineMove", "id" to id)
                val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
                call("transferQuarantineRecordKeys", "id" to id, "keys" to keys)
                assertEquals("keysRecorded", call("transferRestartResumeHistory", "id" to id))
                call("transferQuarantineComplete", "id" to id)
                assertEquals("complete", call("transferRestartResumeHistory", "id" to id))
                val applied = unboundRequest(expectedRef, reason)
                    .put("state", "applied").put("outcome", "applied").put("quarantineId", id)
                call("transferRestartUpdateHistory", "request" to applied.toString())
            }

            assertFalse(db.exists())
            assertArrayEquals(dbBytes, File(quarantine, "files/databases/community.db").readBytes())
            if (branchA) {
                assertFalse(controlDb.exists())
                assertFalse(controlWal.exists())
                assertFalse(pinFile.exists())
                assertArrayEquals(controlBytes, File(quarantine, "files/no_backup/campaign_control_v1.db").readBytes())
                assertArrayEquals(walBytes, File(quarantine, "files/no_backup/campaign_control_v1.db-wal").readBytes())
                assertArrayEquals(pinBytes, File(quarantine, "files/no_backup/native_origin_audit_v1.json").readBytes())
            }
            assertArrayEquals(personalBytes, personal.readBytes())
            assertEquals("branchA=$branchA must be a genesis target", id, TransferQuarantine.restartGenesisTarget(app))
            TransferQuarantine.markRestartGenesisStarted(app, id)
            TransferQuarantine.markRestartGenesisConsumed(app, id)
            assertNull(TransferQuarantine.restartGenesisTarget(app))
            assertFalse(TransferQuarantine.restartRequestPending(app))
            call("transferRestartReleaseHistory", "captureId" to captured["captureId"])
        }
    }

    @Test fun unboundFreshAbsentCommunityDbReturnsNotApplicableWithoutCreatingSnapshotDir() {
        OwnerTransferEvidence.install()
        deleteDbFamily()
        val snapshotRoot = File(app.cacheDir, "sharing-restart-reads").apply { deleteRecursively() }
        installUnboundPort(lineageProvider = { emptyList() })

        val result = capture()
        assertEquals("not_applicable", result["status"])
        assertNull(result["snapshotPath"])
        assertNull(result["captureId"])
        assertFalse("must not create snapshot directory when community.db is absent", snapshotRoot.exists())
    }

    @Test fun unboundFreshOwnerCreationRecordBoundariesPresentUnreadableNullAndRemnants() {
        createCommunityDb()
        installUnboundPort(lineageProvider = { emptyList() })
        val snapshotRoot = File(app.cacheDir, "sharing-restart-reads").apply { deleteRecursively() }

        // 1) OwnerTransfer.reader == null -> fail-closed unknown
        OwnerTransfer.reader = null
        assertEquals("unknown", capture()["status"])
        assertFalse(snapshotRoot.exists())

        // 2) OwnerTransfer.reader returns UNREADABLE -> unknown
        OwnerTransfer.reader = object : OwnerTransferReader {
            override fun creationRecordFamily(context: Context) = TransferRead.UNREADABLE
        }
        assertEquals("unknown", capture()["status"])

        // 3) OwnerTransfer.reader returns PRESENT -> not_applicable
        OwnerTransfer.reader = object : OwnerTransferReader {
            override fun creationRecordFamily(context: Context) = TransferRead.PRESENT
        }
        assertEquals("not_applicable", capture()["status"])

        // 4) Real OwnerTransferEvidence with .creation-record.json -> not_applicable; .tmp/.bak remnant -> unknown
        OwnerTransferEvidence.install()
        val scope = File(noBackup, "creation-scope").apply { mkdirs() }
        val key = CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(db.path))
        val recFile = File(scope, "$key.creation-record.json").apply { writeText("{}") }
        assertEquals("not_applicable", capture()["status"])
        assertTrue(recFile.delete())

        for (remnant in listOf(".creation-record.json.tmp", ".creation-record.json.bak")) {
            val f = File(scope, "$key$remnant").apply { writeText("{}") }
            assertEquals("remnant $remnant must be unknown", "unknown", capture()["status"])
            assertTrue(f.delete())
        }

        // 5) Clean ABSENT captures, then creation record appears before confirm -> false; before begin -> source_changed
        val captured = capture()
        assertEquals("unbound_fresh", captured["status"])
        val reqText = unboundRequest(captured["sourceRef"] as String).toString()
        recFile.writeText("{}")
        assertEquals(false, call("transferRestartConfirmHistory", "captureId" to captured["captureId"], "request" to reqText))
        assertFalse(record.exists())
        assertTrue(recFile.delete())

        assertEquals(true, call("transferRestartConfirmHistory", "captureId" to captured["captureId"], "request" to reqText))
        withFences {
            recFile.writeText("{}")
            assertEquals("source_changed", begin(captured))
            assertFalse(quarantine.exists())
            assertTrue(recFile.delete())

            val tmpFile = File(scope, "$key.creation-record.json.tmp").apply { writeText("{}") }
            assertThrows(IllegalStateException::class.java) { begin(captured) }
            assertFalse(quarantine.exists())
            assertTrue(tmpFile.delete())
        }
        call("transferRestartReleaseHistory", "captureId" to captured["captureId"])
    }

    @Test fun requestV2NineKeyVsTenKeyAndCrossVocabularyStrictnessAndWriteV2Immutability() {
        val ref = "cd".repeat(32)
        // Valid 10-key UNBOUND_LEGACY for both reasons and all states/outcomes
        for (reason in listOf("permanent_authority_instance_lost", "permanent_pre_authority_trace_unadoptable")) {
            val req = unboundRequest(ref, reason)
            val parsed = checkNotNull(RestartRequest.parseRecord(req.toString().toByteArray()))
            assertEquals("requested", parsed.state)
            assertEquals(RestartRequest.UNBOUND_LEGACY, parsed.eligibility)
            assertEquals(reason, parsed.sourceReason)
            assertEquals(ref, parsed.sourceRef)

            val applied = unboundRequest(ref, reason).put("state", "applied").put("outcome", "applied").put("quarantineId", id)
            assertEquals("applied", RestartRequest.parse(applied.toString().toByteArray()))

            for (outcome in listOf("now_healthy", "shared_history_source_changed", "shared_upload_outstanding")) {
                val notApplied = unboundRequest(ref, reason).put("state", "not_applied").put("outcome", outcome)
                assertEquals("not_applied", RestartRequest.parse(notApplied.toString().toByteArray()))
            }
        }

        // Cross-contamination rejections:
        // (a) SHARED_HISTORY (v2) with sourceReason key (null or string)
        assertNull(RestartRequest.parseRecord(request(ref).put("sourceReason", JSONObject.NULL).toString().toByteArray()))
        assertNull(RestartRequest.parseRecord(request(ref).put("sourceReason", "permanent_authority_instance_lost").toString().toByteArray()))

        // (b) UNBOUND_LEGACY (v2) missing sourceReason (9 keys) or null sourceReason
        val missingReason = unboundRequest(ref).apply { remove("sourceReason") }
        assertNull(RestartRequest.parseRecord(missingReason.toString().toByteArray()))
        assertNull(RestartRequest.parseRecord(unboundRequest(ref).put("sourceReason", JSONObject.NULL).toString().toByteArray()))

        // (c) UNBOUND_LEGACY (v2) using v1 sourceReasons vocabulary
        for (v1Reason in listOf("source_community_absent", "source_uuid_absent", "auth_scope_inconsistent", "bound_incarnation_mismatch")) {
            assertNull(v1Reason, RestartRequest.parseRecord(unboundRequest(ref, v1Reason).toString().toByteArray()))
        }

        // (d) v1 using v2 eligibility or v2 sourceReason vocabulary
        val v1WithV2Eligibility = """{"formatVersion":1,"restartId":"$id","state":"requested","eligibility":"unbound_legacy_store_blocked","sourceReason":"permanent_authority_instance_lost","requestedAtSec":10,"quarantineId":null,"outcome":null,"failedStarts":0}"""
        assertNull(RestartRequest.parseRecord(v1WithV2Eligibility.toByteArray()))
        for (v2Reason in listOf("permanent_authority_instance_lost", "permanent_pre_authority_trace_unadoptable")) {
            val v1WithV2Reason = """{"formatVersion":1,"restartId":"$id","state":"requested","eligibility":"source_mismatch_during_recovery","sourceReason":"$v2Reason","requestedAtSec":10,"quarantineId":null,"outcome":null,"failedStarts":0}"""
            assertNull(v2Reason, RestartRequest.parseRecord(v1WithV2Reason.toByteArray()))
        }

        // (e) writeV2 immutability on UNBOUND_LEGACY
        val initial = unboundRequest(ref, "permanent_authority_instance_lost")
        assertEquals("installed", RestartRequest.installInitial(app, initial.toString().toByteArray()))
        val current = (RestartRequest.read(app) as RestartRequest.Read.Present).record
        val beforeDisk = record.readBytes()

        val switchedReason = unboundRequest(ref, "permanent_pre_authority_trace_unadoptable")
            .put("state", "applied").put("outcome", "applied").put("quarantineId", id).toString().toByteArray()
        assertThrows(IllegalStateException::class.java) {
            RestartRequest.writeV2(app, switchedReason, current)
        }
        assertArrayEquals(beforeDisk, record.readBytes())

        val switchedEligibility = request(ref)
            .put("state", "applied").put("outcome", "applied").put("quarantineId", id).toString().toByteArray()
        assertThrows(IllegalStateException::class.java) {
            RestartRequest.writeV2(app, switchedEligibility, current)
        }
        assertArrayEquals(beforeDisk, record.readBytes())

        // Valid writeV2 progression succeeds
        val retry = unboundRequest(ref, "permanent_authority_instance_lost").put("failedStarts", 1).toString().toByteArray()
        RestartRequest.writeV2(app, retry, current)
        val afterRetry = (RestartRequest.read(app) as RestartRequest.Read.Present).record
        assertEquals(1L, afterRetry.failedStarts)
        assertEquals(RestartRequest.UNBOUND_LEGACY, afterRetry.eligibility)
        assertEquals("permanent_authority_instance_lost", afterRetry.sourceReason)
    }

    @Test fun confirmAndBeginRejectCandidateEligibilityAndKindMismatchesAndRecoveryJournalPresence() {
        OwnerTransferEvidence.install()
        createCommunityDb()

        // 1) UnboundFreshFamily candidate rejects SHARED_HISTORY request in confirmHistory & beginHistory
        var currentLineage = emptyList<String>()
        installUnboundPort(lineageProvider = { currentLineage })
        val unboundCapture = capture()
        assertEquals("unbound_fresh", unboundCapture["status"])
        val unboundRef = unboundCapture["sourceRef"] as String

        assertEquals(false, call(
            "transferRestartConfirmHistory",
            "captureId" to unboundCapture["captureId"],
            "request" to request(unboundRef).toString(),
        ))
        assertFalse(record.exists())

        // Install a SHARED_HISTORY request directly on disk with unboundRef -> beginHistory must return source_changed
        assertEquals("installed", RestartRequest.installInitial(app, request(unboundRef).toString().toByteArray()))
        withFences {
            assertEquals("source_changed", begin(unboundCapture))
            assertFalse(quarantine.exists())
        }
        record.delete()

        // 2) Install valid UNBOUND_LEGACY request, then check recovery journal & lineage mismatch guards in beginHistory
        assertEquals(true, call(
            "transferRestartConfirmHistory",
            "captureId" to unboundCapture["captureId"],
            "request" to unboundRequest(unboundRef).toString(),
        ))
        val journal = File(noBackup, "campaign_control_recovery_v1.json").apply { writeText("{}") }
        withFences {
            assertEquals("source_changed", begin(unboundCapture))
            assertFalse(quarantine.exists())
        }
        assertTrue(journal.delete())

        // Lineage mismatch between candidate.lineage and RestartControl.controlLineage
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: Context) =
                RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "healthy", null, null)
            override fun controlLineage(context: Context) = listOf("no_backup/campaign_control_v1.db")
            override fun claimColdOwner(context: Context) { claim = true }
            override fun sharedFamilyForRestart() = listOf("databases/community.db", PersonalLoginWork.LEGACY_PATH)
            override fun <T> withSharedHistoryRead(
                context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
            ): T = read(SharedHistoryControlRead(
                eligibility(context),
                SharedHistoryCandidate.UnboundFreshFamily(emptyList(), nativeRef),
                { check(claim && coldEngine === engine) },
            ))
        }
        withFences {
            assertEquals("source_changed", begin(unboundCapture))
            assertFalse(quarantine.exists())
        }
        record.delete()

        // 3) AbsentFamily candidate rejects UNBOUND_LEGACY request AND rejects unbound_fresh capture
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: Context) =
                RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "control_family_lost", null, null)
            override fun controlLineage(context: Context) = emptyList<String>()
            override fun claimColdOwner(context: Context) { claim = true }
            override fun sharedFamilyForRestart() = listOf("databases/community.db", PersonalLoginWork.LEGACY_PATH)
            override fun <T> withSharedHistoryRead(
                context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
            ): T = read(SharedHistoryControlRead(
                eligibility(context),
                SharedHistoryCandidate.AbsentFamily(SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN, emptyList(), nativeRef),
                { check(claim && coldEngine === engine) },
            ))
        }
        val absentCapture = capture()
        assertEquals("absent_family", absentCapture["status"])
        val absentRef = absentCapture["sourceRef"] as String

        // AbsentFamily rejects UNBOUND_LEGACY request
        assertEquals(false, call(
            "transferRestartConfirmHistory",
            "captureId" to absentCapture["captureId"],
            "request" to unboundRequest(absentRef).toString(),
        ))
        // AbsentFamily rejects unbound_fresh captureId even with SHARED_HISTORY request
        assertEquals(false, call(
            "transferRestartConfirmHistory",
            "captureId" to unboundCapture["captureId"],
            "request" to request(unboundRef).toString(),
        ))
        // AbsentFamily beginHistory returns source_changed for UNBOUND_LEGACY request
        assertEquals("installed", RestartRequest.installInitial(app, unboundRequest(absentRef).toString().toByteArray()))
        withFences {
            assertEquals("source_changed", begin(absentCapture))
            assertFalse(quarantine.exists())
        }
        call("transferRestartReleaseHistory", "captureId" to unboundCapture["captureId"])
        call("transferRestartReleaseHistory", "captureId" to absentCapture["captureId"])
    }

    @Test fun unboundLegacyManifestEnforcesOneToOneMutualExclusionInParseValidateAndVerify() {
        val ref = "ab".repeat(32)
        fun manifestFor(reason: String, paths: List<String>, state: String = "moving"): JSONObject = JSONObject()
            .put("formatVersion", 2)
            .put("quarantineId", id)
            .put("route", "userRestart")
            .put("content", "sharedFiles")
            .put("reason", reason)
            .put("state", state)
            .put("sourceRef", ref)
            .put("files", JSONArray().apply {
                paths.forEach { path ->
                    put(JSONObject().put("path", path).put("bytes", 1).put("sha256", "0".repeat(64)).put("moveAs", path))
                }
            })
            .put("sharedDbIncarnation", JSONObject())
            .put("keys", JSONObject.NULL)
            .put("createdAtMs", 1L)

        // 1) UNBOUND_LEGACY_RESTART accepts campaign_control_v1.db*, PIN, community.db, and empty rank-0 (branch B)
        val goodBranchA = manifestFor(
            TransferQuarantine.UNBOUND_LEGACY_RESTART,
            listOf(
                "no_backup/campaign_control_v1.db",
                "no_backup/campaign_control_v1.db-journal",
                "no_backup/campaign_control_v1.db-shm",
                "no_backup/campaign_control_v1.db-wal",
                TransferQuarantine.PIN,
                "databases/community.db",
            ),
        )
        TransferQuarantine.parse(goodBranchA.toString(), id)
        TransferQuarantine.validateHistoryMovePaths(app, goodBranchA)

        val goodBranchB = manifestFor(TransferQuarantine.UNBOUND_LEGACY_RESTART, listOf("databases/community.db"))
        TransferQuarantine.parse(goodBranchB.toString(), id)
        TransferQuarantine.validateHistoryMovePaths(app, goodBranchB)

        // 2) UNBOUND_LEGACY_RESTART rejects campaign_control_recovery_v1.json (alone OR combined with control db) and other rank-0 names
        for (badPaths in listOf(
            listOf("no_backup/campaign_control_recovery_v1.json"),
            listOf("no_backup/campaign_control_v1.db", "no_backup/campaign_control_recovery_v1.json"),
            listOf("no_backup/campaign_control_recovery_v1.json", "no_backup/campaign_control_v1.db"),
            listOf("no_backup/${TransferQuarantine.ALIAS_RECEIPT}"),
            listOf("no_backup/campaign_control_v1.db.stage-$id"),
        )) {
            val bad = manifestFor(TransferQuarantine.UNBOUND_LEGACY_RESTART, badPaths)
            assertThrows("parse must reject $badPaths", IllegalArgumentException::class.java) {
                TransferQuarantine.parse(bad.toString(), id)
            }
            assertThrows("validateHistoryMovePaths must reject $badPaths", IllegalArgumentException::class.java) {
                TransferQuarantine.validateHistoryMovePaths(app, bad)
            }
        }

        // 3) verifyHistoryManifest 1:1 check via resumeHistory: mismatched request.eligibility vs manifest.reason
        // (a) UNBOUND_LEGACY request + HISTORY_RESTART manifest -> rejected
        quarantine.mkdirs()
        File(quarantine, "manifest.json").writeText(
            manifestFor("user_confirmed_shared_control_history_restart", listOf("databases/community.db")).toString(),
        )
        assertEquals("installed", RestartRequest.installInitial(app, unboundRequest(ref).toString().toByteArray()))
        withFences {
            assertThrows(IllegalArgumentException::class.java) {
                call("transferRestartResumeHistory", "id" to id)
            }
        }

        // (b) SHARED_HISTORY request + UNBOUND_LEGACY_RESTART manifest -> rejected
        record.delete()
        File(quarantine, "manifest.json").writeText(
            manifestFor(TransferQuarantine.UNBOUND_LEGACY_RESTART, listOf("databases/community.db")).toString(),
        )
        assertEquals("installed", RestartRequest.installInitial(app, request(ref).toString().toByteArray()))
        withFences {
            assertThrows(IllegalArgumentException::class.java) {
                call("transferRestartResumeHistory", "id" to id)
            }
        }
    }

    @Test fun unboundFreshAuxiliaryFileOutsideAllowlistFailsClosedAsUnknown() {
        OwnerTransferEvidence.install()
        createCommunityDb()
        val spike = File(root, "files/attestation_spike.token").apply {
            parentFile!!.mkdirs()
            writeText("token-bytes")
        }
        try {
            installUnboundPort(
                lineageProvider = { emptyList() },
                familyProvider = {
                    listOf(
                        "databases/community.db",
                        PersonalLoginWork.LEGACY_PATH,
                        "files/attestation_spike.token",
                    )
                },
            )
            val blocked = capture()
            assertEquals("unknown", blocked["status"])
            assertNull(blocked["sourceRef"])

            assertTrue(spike.delete())
            val allowed = capture()
            assertEquals("unbound_fresh", allowed["status"])
            call("transferRestartReleaseHistory", "captureId" to allowed["captureId"])
        } finally {
            spike.delete()
        }
    }
}
