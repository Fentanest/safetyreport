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

/** optlink-4.9.1 CREATION-SCOPE §6 F6: T2 native evidence + T3 file quarantine on actual files (CS25/CS28/CS29). */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 33])
class TransferQuarantineTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val family = listOf(
        "databases/community.db", "databases/community.db-wal",
        "shared_prefs/community_native_work.xml", "files/attestation_spike.token",
        "app_flutter/community_capture_retry.json.events-v1",
    )
    private val incarnation = "0f8fad5b-d9cb-469f-a165-70867728950e"

    @Before fun clean() {
        TransferDecisive.reader = null; OwnerTransfer.reader = null
        File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE).deleteRecursively()
        family.forEach { File(TransferQuarantine.dataRoot(app), it).deleteRecursively() }
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit().clear().commit()
    }
    @After fun reset() { TransferDecisive.reader = null; OwnerTransfer.reader = null; TransferQuarantine.beginStepForTest = null; TransferQuarantine.afterIncarnationCopyForTest = null }

    private fun file(rel: String) = File(TransferQuarantine.dataRoot(app), rel).apply { parentFile!!.mkdirs() }
    /** The runner's keys record (format 2): prefs values, secure copy NAMES only. */
    private fun keysV2(id: String, prefs: Map<String, String> = emptyMap(), secure: List<String> = emptyList()) =
        JSONObject().put("formatVersion", 2)
            .put("prefs", JSONObject().apply { prefs.forEach { (k, v) -> put(k, JSONObject().put("type", "string").put("value", v)) } })
            .put("secure", JSONObject().apply { secure.forEach { put(it, JSONObject().put("keptIn", "secureStorage").put("key", "sr_transfer_quarantine_v1:$id:$it")) } })
            .toString().toByteArray()

    private fun sha(f: File) = MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") { "%02x".format(it) }

    private fun communityDb(value: String? = incarnation): File {
        val db = file("databases/community.db")
        SQLiteDatabase.openOrCreateDatabase(db, null).use { sql ->
            sql.rawQuery("PRAGMA journal_mode=DELETE",null).use { it.moveToFirst() }
            sql.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
            if (value != null) sql.execSQL("INSERT INTO meta VALUES('db_incarnation', ?)", arrayOf(value))
        }
        File(db.path + "-journal").delete()
        return db
    }

    private fun copyOldPhone() {
        communityDb()
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit()
            .putString("definition:community-status-check-v3", "fixed-entry-v1|community-status-check-v3|900000|0|false").commit()
        file("files/attestation_spike.token").writeText("t")
        file("app_flutter/community_capture_retry.json.events-v1/a.json").writeText("{\"a\":1}")
    }

    private fun decisive(all: TransferRead, ledger: TransferLedger = TransferLedger.NEVER_BOUND) {
        TransferDecisive.reader = object : TransferDecisiveReader {
            override fun read(context: Context) = NativeDecisive(all, all, all, ledger)
        }
        OwnerTransfer.reader = object : OwnerTransferReader {
            override fun creationRecordFamily(context: Context) = all
        }
    }

    @Test fun evidenceReportsCopiedSharedFamilyAndDecisiveReads() {
        copyOldPhone(); decisive(TransferRead.ABSENT)
        val e = TransferQuarantine.evidence(app, family)
        val files = e.getJSONObject("sharedFiles")
        assertEquals("present", files.getJSONObject("databases/community.db").getString("state"))
        assertEquals("absent", files.getJSONObject("databases/community.db-wal").getString("state"))
        assertEquals("present", files.getJSONObject("shared_prefs/community_native_work.xml").getString("state"))
        assertEquals("present", files.getJSONObject("app_flutter/community_capture_retry.json.events-v1").getString("state"))
        assertEquals("absent", e.getJSONObject("decisive").getString("nativeControlFamily"))
        assertEquals("neverBound", e.getString("ledger"))
        assertEquals("present", e.getJSONObject("creationReceipt").getString("state"))
        // D274-O3: the C row and the T4 rows are computed by Dart (C-2/P-2); native sends neither value.
        assertFalse(e.has("cRowMismatch") || e.has("personalAccountChange"))
        assertEquals("absent", e.getJSONObject("decisive").getString("ownerCreationRecord"))
        assertEquals("none", e.getJSONObject("quarantine").getString("state"))
        assertEquals(incarnation, e.getJSONObject("sharedDbIncarnation").getString("value"))
    }

    @Test fun missingReadersAreUnreadableNeverAbsent() {
        val e = TransferQuarantine.evidence(app, family)
        val d = e.getJSONObject("decisive")
        for (k in listOf("nativeControlFamily", "ownerCreationRecord", "attestationSequence", "nativeWorkState")) assertEquals(k, "unreadable", d.getString(k))
        assertEquals("unreadable", e.getString("ledger")); assertEquals("absent", e.getJSONObject("creationReceipt").getString("state"))
        TransferDecisive.reader = object : TransferDecisiveReader { override fun read(context: Context): NativeDecisive = error("io") }
        assertEquals("unreadable", TransferQuarantine.evidence(app, family).getString("ledger"))
    }

    @Test fun emptyPrefsMapIsNoSharedContentAndLinksAreUnsafe() {
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit().putString("x", "y").commit()
        app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit().clear().commit()
        assertEquals(TransferRead.ABSENT, TransferQuarantine.readShared(app, "shared_prefs/community_native_work.xml").first)
        val target = file("files/elsewhere").apply { writeText("x") }
        Files.createSymbolicLink(file("files/attestation_spike.token").toPath(), target.toPath())
        val failure = assertThrows(RecoverySourceFailure::class.java) {
            TransferQuarantine.evidence(app, family)
        }
        assertEquals(RecoverySourceFailure.Kind.unsafePath, failure.kind)
        target.delete()
    }

    @Test fun exactPersonalOnlyXmlDoesNotCountInOrdinaryEvidenceOrManifest() {
        decisive(TransferRead.ABSENT)
        val legacy = file(PersonalLoginWork.LEGACY_PATH)
        val definition = """<string name="${PersonalLoginWork.DEFINITION_KEY}">${PersonalLoginWork.DEFINITION}</string>"""
        val schema = """<int name="${PersonalLoginWork.SCHEMA_KEY}" value="1"/>"""
        val last = """<string name="${PersonalLoginWork.LAST_KEY}">{"task":"${PersonalLoginWork.TASK}","run_id":"registration","outcome":"schedule_registration_failed","at_ms":0}</string>"""
        fun assertFamily(body: String, expected: String) {
            legacy.writeText("<map>$body</map>")
            val hash = sha(legacy)
            val evidence = TransferQuarantine.evidence(app, family)
            assertEquals(expected, evidence.getJSONObject("sharedFiles").getJSONObject(PersonalLoginWork.LEGACY_PATH).getString("state"))
            assertEquals(hash, sha(legacy))
        }
        listOf("", definition, last, definition + last, definition + schema, definition + schema + last)
            .forEach { assertFamily(it, "absent") }
        listOf(schema, schema + last, definition + schema.replace("<int", "<float"),
            last.replace(""""at_ms":0""", """"at_ms":0.0"""),
            last.replace(""""at_ms":0""", """"at_ms":"0""""),
            last.replace("schedule_registration_failed", "executed"),
            definition + """<long name="diagnostics_last_engine" value="0"/>""")
            .forEach { assertFamily(it, "present") }
        assertFamily(definition + definition, "unreadable")
        assertFamily(last.replace(""""at_ms":0""", """"at_ms":0,"at_ms":0"""), "unreadable")
        assertFamily(definition + schema + last, "absent")
        File(app.noBackupFilesDir, "personal-login-work-v1.json").writeText(
            JSONObject().put("last", PersonalLoginWork.Last("before-reservation", "executed", 1).json().toString()).toString(),
        )
        val keysOnly = UUID.randomUUID().toString()
        val keysManifest = TransferQuarantine.begin(app, keysOnly, "decisiveAbsent", "sharedPrefsKeysOnly", family)
        assertEquals(0, keysManifest.getJSONArray("files").length())
        TransferQuarantine.move(app, keysOnly)
        TransferQuarantine.recordKeys(app, keysOnly, keysV2(keysOnly, prefs = mapOf("fixture" to "value")))
        TransferQuarantine.complete(app, keysOnly)
        communityDb()
        val id = UUID.randomUUID().toString()
        val manifest = TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        assertEquals(1, manifest.getJSONArray("files").length())
        assertEquals("databases/community.db", manifest.getJSONArray("files").getJSONObject(0).getString("path"))
        assertTrue(legacy.exists())
    }

    private fun personalXml(run: String = "old", withSchema: Boolean = true): String {
        val definition = """<string name="${PersonalLoginWork.DEFINITION_KEY}">${PersonalLoginWork.DEFINITION}</string>"""
        val schema = if (withSchema) """<int name="${PersonalLoginWork.SCHEMA_KEY}" value="1"/>""" else ""
        val last = """<string name="${PersonalLoginWork.LAST_KEY}">{"task":"${PersonalLoginWork.TASK}","run_id":"$run","outcome":"executed","at_ms":10}</string>"""
        return "<map>$definition$schema$last</map>"
    }

    private fun noLegacyPrefsLoader(): Context = object : android.content.ContextWrapper(app) {
        override fun getSharedPreferences(name: String, mode: Int): android.content.SharedPreferences {
            check(name != "community_native_work") { "legacy prefs loader called" }
            return super.getSharedPreferences(name, mode)
        }
    }

    @Test fun committedPersonalBackupIsExcludedFromNewQuarantinesAcrossStarts() {
        decisive(TransferRead.ABSENT)
        val context = noLegacyPrefsLoader()
        val active = file(PersonalLoginWork.LEGACY_PATH)
        val backup = file("${PersonalLoginWork.LEGACY_PATH}.bak")
        val candidates = family
        for (hasBase in listOf(false, true)) {
            val backupXml = if (hasBase) personalXml(withSchema = false) else personalXml()
            backup.writeText(backupXml)
            if (hasBase) active.writeText(personalXml("new").replace("at_ms\":10", "at_ms\":20"))
            else active.delete()
            val expected = mapOf(active to active.takeIf(File::isFile)?.let(::sha), backup to sha(backup))
            fun unchanged() = expected.forEach { (path, hash) -> assertEquals(hash, path.takeIf(File::isFile)?.let(::sha)) }
            repeat(2) {
                val files = TransferQuarantine.evidence(context, candidates).getJSONObject("sharedFiles")
                assertEquals("absent", files.getJSONObject(PersonalLoginWork.LEGACY_PATH).getString("state"))
                assertEquals("absent", files.getJSONObject("databases/community.db").getString("state"))
                unchanged()
            }
            for (db in listOf(false, true)) {
                if (db) communityDb()
                val id = UUID.randomUUID().toString()
                val content = if (db) "sharedFiles" else "sharedPrefsKeysOnly"
                val manifest = TransferQuarantine.begin(context, id, "decisiveAbsent", content, candidates)
                assertEquals(if (db) 1 else 0, manifest.getJSONArray("files").length())
                if (db) assertEquals("databases/community.db", manifest.getJSONArray("files").getJSONObject(0).getString("path"))
                TransferQuarantine.move(context, id)
                // Reenter through evidence in a new startup with only the old QID.
                assertEquals(id, TransferQuarantine.evidence(context, candidates).getJSONObject("quarantine").getString("id"))
                TransferQuarantine.move(context, id)
                TransferQuarantine.recordKeys(context, id, keysV2(id))
                TransferQuarantine.complete(context, id)
                val onDisk = File(TransferQuarantine.namespace(context), "$id/manifest.json")
                assertEquals("complete", JSONObject(onDisk.readText()).getString("state"))
                unchanged()
            }
        }
    }

    @Test fun legacyBackupFamilyRequiresBothGenerationsToBeExactAndStable() {
        val context = noLegacyPrefsLoader()
        val active = file(PersonalLoginWork.LEGACY_PATH).apply { delete() }
        val backup = file("${PersonalLoginWork.LEGACY_PATH}.bak").apply { writeText("<map/>") }
        fun observed() = TransferQuarantine.evidence(context, family).getJSONObject("sharedFiles")
            .getJSONObject(PersonalLoginWork.LEGACY_PATH).getString("state")
        assertEquals("absent", observed())
        val shared = """<map><string name="unknown">shared</string></map>"""
        val malformed = listOf(
            shared, "", "<map>", personalXml().replace("<int", "<long"),
            personalXml().replace("</map>", """<int name="${PersonalLoginWork.SCHEMA_KEY}" value="1"/></map>"""),
        )
        for (bad in malformed) for (badBackup in listOf(false, true)) {
            backup.writeText(if (badBackup) bad else personalXml())
            active.writeText(if (badBackup) personalXml() else bad)
            val before = listOf(sha(backup), sha(active))
            assertEquals(RecoverySourceFailure.Kind.changedFamily,
                assertThrows(RecoverySourceFailure::class.java) { observed() }.kind)
            assertEquals(before, listOf(sha(backup), sha(active)))
        }
        for (suffix in listOf(".tmp", ".new")) for (hasBackup in listOf(false, true)) {
            active.delete()
            if (hasBackup) backup.writeText(personalXml()) else backup.delete()
            val stage = file("${PersonalLoginWork.LEGACY_PATH}$suffix").apply { writeText(personalXml()) }
            assertEquals(RecoverySourceFailure.Kind.changedFamily,
                assertThrows(RecoverySourceFailure::class.java) { observed() }.kind)
            assertTrue(stage.isFile)
            stage.delete()
        }
        active.writeText(personalXml())
        assertTrue(backup.delete())
        Files.createSymbolicLink(backup.toPath(), active.toPath())
        assertEquals(RecoverySourceFailure.Kind.unsafePath,
            assertThrows(RecoverySourceFailure::class.java) { observed() }.kind)
    }

    @Test fun changedPersonalBackupBytesOrExistenceInvalidateAnOrdinaryDecision() {
        val context = noLegacyPrefsLoader()
        decisive(TransferRead.ABSENT)
        val active = file(PersonalLoginWork.LEGACY_PATH).apply { writeText(personalXml()) }
        val backup = file("${PersonalLoginWork.LEGACY_PATH}.bak").apply { writeText(personalXml()) }
        val engine = Any()
        fun call(method: String, args: Map<String, Any?>? = null) =
            TransferQuarantine.call(context, method, args, engine)
        fun observe() = call("transferEvidence", mapOf("sharedFiles" to family))
        call("transferFenceCommunity")
        try {
            observe()
            val originalSize = backup.length()
            backup.writeText(personalXml("ALT"))
            assertEquals(originalSize, backup.length())
            assertEquals(RecoverySourceFailure.Kind.changedFamily, assertThrows(RecoverySourceFailure::class.java) {
                call("transferReleaseCommunityFence", mapOf("allowSharedWork" to true))
            }.kind)
            backup.writeBytes(active.readBytes())
            observe()
            assertTrue(active.delete()) // The committed generation and its bytes are unchanged.
            val id = UUID.randomUUID().toString()
            val args = mapOf("id" to id, "route" to "decisiveAbsent", "content" to "sharedPrefsKeysOnly", "sharedFiles" to family)
            assertEquals(RecoverySourceFailure.Kind.changedFamily, assertThrows(RecoverySourceFailure::class.java) {
                call("transferQuarantineBegin", args)
            }.kind)
            assertFalse(File(TransferQuarantine.namespace(context), id).exists())
            observe()
            val manifest = call("transferQuarantineBegin", args) as Map<*, *>
            assertEquals(emptyList<Any>(), manifest["files"])
        } finally {
            if (!TransferQuarantine.processFence) call("transferFenceCommunity")
            call("transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
        }
    }

    @Test fun oldXmlOwningQuarantineStopsAllProgressBeforeAnEarlierDbMove() {
        decisive(TransferRead.ABSENT)
        val context = noLegacyPrefsLoader()
        val active = file(PersonalLoginWork.LEGACY_PATH).apply { writeText("""<map><string name="shared">original</string></map>""") }
        val activeDb = communityDb()
        val backup = file("${PersonalLoginWork.LEGACY_PATH}.bak")
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(context, id, "decisiveAbsent", "sharedFiles", family)
        val dir = File(TransferQuarantine.namespace(context), id)
        val archived = File(dir, "files/${PersonalLoginWork.LEGACY_PATH}").apply { parentFile!!.mkdirs() }
        assertTrue(active.renameTo(archived))
        backup.writeText(personalXml())
        val manifest = File(dir, "manifest.json")
        val recordedKeys = File(dir, "keys.json")
        for (hasBase in listOf(false, true)) {
            if (hasBase) {
                active.writeText(personalXml("new"))
                // The keys rename can precede its phase update in an old PID.
                recordedKeys.writeBytes(keysV2(id, mapOf("old-key" to "old-value")))
            }
            val before = listOf(manifest, archived, activeDb, backup).associateWith(::sha)
            val activeSha = active.takeIf(File::isFile)?.let(::sha)
            val keysSha = recordedKeys.takeIf(File::isFile)?.let(::sha)
            val actions = listOf(
                { TransferQuarantine.evidence(context, family); Unit },
                { TransferQuarantine.move(context, id) },
                { TransferQuarantine.recordKeys(context, id, keysV2(id)) },
                { TransferQuarantine.complete(context, id) },
            )
            actions.forEach { action ->
                assertEquals(RecoverySourceFailure.Kind.changedFamily,
                    assertThrows(RecoverySourceFailure::class.java) { action() }.kind)
                before.forEach { (path, hash) -> assertEquals(hash, sha(path)) }
                assertEquals(activeSha, active.takeIf(File::isFile)?.let(::sha))
                assertEquals("moving", JSONObject(manifest.readText()).getString("state"))
                assertEquals(keysSha, recordedKeys.takeIf(File::isFile)?.let(::sha))
                assertFalse(File(dir, "files/databases/community.db").exists())
            }
        }
    }

    @Test fun previouslyJournaledPersonalXmlStillConflictsWithAnIdenticalActiveCopy() {
        decisive(TransferRead.ABSENT)
        val active = file(PersonalLoginWork.LEGACY_PATH)
        assertTrue(app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit()
            .putString(PersonalLoginWork.DEFINITION_KEY, PersonalLoginWork.DEFINITION)
            .putInt(PersonalLoginWork.SCHEMA_KEY, 1).commit())
        val hash = sha(active)
        val id = UUID.randomUUID().toString()
        val dir = File(TransferQuarantine.namespace(app), id).apply { mkdirs() }
        val archived = File(dir, "files/${PersonalLoginWork.LEGACY_PATH}").apply {
            parentFile!!.mkdirs()
            active.copyTo(this)
        }
        val manifest = File(dir, "manifest.json").apply {
            writeText(JSONObject()
                .put("formatVersion", 1).put("quarantineId", id)
                .put("route", "decisiveAbsent").put("content", "sharedFiles")
                .put("reason", "transferred_in_T2").put("state", "moving")
                .put("files", org.json.JSONArray().put(JSONObject()
                    .put("path", PersonalLoginWork.LEGACY_PATH).put("moveAs", PersonalLoginWork.LEGACY_PATH)
                    .put("bytes", active.length()).put("sha256", hash)))
                .put("sharedDbIncarnation", TransferQuarantine.incarnation(app))
                .put("keys", JSONObject.NULL).put("createdAtMs", 1L).toString())
        }
        val manifestHash = sha(manifest)
        assertEquals(id, TransferQuarantine.evidence(app, family).getJSONObject("quarantine").getString("id"))
        assertEquals("quarantine_conflict",
            assertThrows(IllegalStateException::class.java) { TransferQuarantine.move(app, id) }.message)
        assertEquals(manifestHash, sha(manifest))
        assertEquals(hash, sha(active))
        assertEquals(hash, sha(archived))
    }

    @Test fun incarnationIsReadFromACopyAndNeverFoldedToEmpty() {
        val db = communityDb(); val before = sha(db)
        assertEquals("present", TransferQuarantine.incarnation(app).getString("state"))
        assertEquals(before, sha(db))
        assertFalse(File(db.path + "-wal").exists() || File(db.path + "-shm").exists() || File(db.path + "-journal").exists())
        db.delete(); communityDb(value = null)
        assertEquals("absent", TransferQuarantine.incarnation(app).getString("state"))
        file("databases/community.db").writeText("not sqlite")
        val bad = TransferQuarantine.incarnation(app)
        assertEquals("unreadable", bad.getString("state")); assertTrue(bad.isNull("value"))
        db.delete(); communityDb(value = "not-a-uuid")
        assertEquals("unreadable", TransferQuarantine.incarnation(app).getString("state"))
        file("databases/community.db").delete()
        assertEquals("noSharedDb", TransferQuarantine.incarnation(app).getString("reason"))
    }

    @Test fun aWalRewriteAtTheSameSizeRejectsTheWholeEvidence() {
        val db = communityDb()
        val wal = File(db.path + "-wal").apply { writeText("before") }
        val original = sha(db)
        TransferQuarantine.afterIncarnationCopyForTest = { wal.writeText("editor") }
        try {
            val failure = assertThrows(RecoverySourceFailure::class.java) { TransferQuarantine.evidence(app, family) }
            assertEquals(RecoverySourceFailure.Kind.changedFamily, failure.kind)
            assertEquals(original, sha(db))
            assertEquals("editor", wal.readText())
            assertTrue(app.cacheDir.listFiles().orEmpty().none { it.name.startsWith("recovery-read-") })
        } finally {
            TransferQuarantine.afterIncarnationCopyForTest = null
        }
    }

    @Test fun originalDatabaseDirectoryMayNotBeALinkToAnotherPrivateRoot() {
        val root = TransferQuarantine.dataRoot(app)
        val data = File(root, "alias-test-data").apply { mkdir() }
        val databases = File(data, "databases")
        Files.createSymbolicLink(databases.toPath(), app.filesDir.toPath())
        val context = object : android.content.ContextWrapper(app) {
            override fun getApplicationInfo() =
                android.content.pm.ApplicationInfo(app.applicationInfo).apply { dataDir = data.path }
            override fun getDatabasePath(name: String) = File(databases, name)
        }
        try {
            val failure = assertThrows(RecoverySourceFailure::class.java) {
                TransferQuarantine.evidence(context, family)
            }
            assertEquals(RecoverySourceFailure.Kind.unsafePath, failure.kind)
        } finally {
            Files.delete(databases.toPath())
            data.delete()
        }
    }

    @Test fun aliasesOfOsRootsAreAcceptedButEveryFamilyLinkFails() {
        val alias = File(app.cacheDir, "root-alias")
        Files.createSymbolicLink(alias.toPath(), app.noBackupFilesDir.toPath())
        val context = object : android.content.ContextWrapper(app) {
            override fun getNoBackupFilesDir() = alias
        }
        val copy = RecoveryReadStorage.Root.NO_BACKUP
        val src = File(app.noBackupFilesDir, "case.db").apply { writeText("original") }
        val target = File(app.filesDir, src.name).apply { writeText("foreign") }
        try {
            RecoveryReadStorage(context).sqlite(copy, src.name) {
                assertEquals("original", it!!.file.readText())
            }
            for (suffix in listOf("", "-wal", "-shm", "-journal")) {
                val entry = File(src.path + suffix)
                if (suffix.isEmpty()) src.delete()
                for (destination in listOf(target, File(app.filesDir, "absent.db"))) {
                    Files.createSymbolicLink(entry.toPath(), destination.toPath())
                    try {
                        val failure = assertThrows(RecoverySourceFailure::class.java) {
                            RecoveryReadStorage(context).sqlite(copy, src.name) { fail("linked family read") }
                        }
                        assertEquals(RecoverySourceFailure.Kind.unsafePath, failure.kind)
                    } finally {
                        Files.delete(entry.toPath())
                    }
                }
                if (suffix.isEmpty()) src.writeText("original")
            }
        } finally {
            src.delete()
            target.delete()
            Files.delete(alias.toPath())
        }
    }

    @Test fun additionalRemovedOrReplacedFamilyNamesInvalidateTheCopy() {
        val db = communityDb()
        val sidecar = File(db.path + "-shm")
        for (mutate in listOf<() -> Unit>(
            { sidecar.writeText("in-flight addition") },
            { db.delete() },
            {
                val replacement = File(db.parentFile, "new-family")
                db.copyTo(replacement)
                Files.move(replacement.toPath(), db.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            },
        )) {
            TransferQuarantine.afterIncarnationCopyForTest = mutate
            try {
                val failure = assertThrows(RecoverySourceFailure::class.java) {
                    TransferQuarantine.evidence(app, family)
                }
                assertEquals(RecoverySourceFailure.Kind.changedFamily, failure.kind)
                assertTrue(app.cacheDir.listFiles().orEmpty().none { it.name.startsWith("recovery-read-") })
            } finally {
                TransferQuarantine.afterIncarnationCopyForTest = null
                db.delete()
                sidecar.delete()
                communityDb()
            }
        }
    }

    @Test fun quarantineMovesBytesWithManifestFirstThenCompletes() {
        copyOldPhone()
        val token = sha(file("files/attestation_spike.token")); val dbSha = sha(file("databases/community.db"))
        val id = UUID.randomUUID().toString()
        val manifest = TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        assertEquals("moving", manifest.getString("state"))
        assertEquals(incarnation, manifest.getJSONObject("sharedDbIncarnation").getString("value"))
        assertEquals("inProgress", TransferQuarantine.evidence(app, family).getJSONObject("quarantine").getString("state"))
        TransferQuarantine.move(app, id)
        val dir = File(File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE), id)
        assertFalse(file("databases/community.db").exists() || file("files/attestation_spike.token").exists())
        assertFalse(File(TransferQuarantine.dataRoot(app), "app_flutter/community_capture_retry.json.events-v1").exists())
        assertEquals(dbSha, sha(File(dir, "files/databases/community.db")))
        assertEquals(token, sha(File(dir, "files/files/attestation_spike.token")))
        assertTrue(app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).all.isEmpty())
        TransferQuarantine.recordKeys(app, id, keysV2(id))
        TransferQuarantine.complete(app, id)
        val after = TransferQuarantine.evidence(app, family)
        assertEquals("complete", after.getJSONObject("quarantine").getString("state"))
        for (rel in family) assertEquals(rel, "absent", after.getJSONObject("sharedFiles").getJSONObject(rel).getString("state"))
        assertEquals(incarnation, TransferQuarantine.manifestIncarnations(app).single().getString("value"))
    }

    @Test fun manifestIncarnationsChannelReadsEveryCompleteManifestWithoutWriting() {
        copyOldPhone()
        // No quarantine: an empty list, through the real channel entry (null and map both mean "no arguments").
        assertTrue((TransferQuarantine.call(app, "transferManifestIncarnations", null) as List<*>).isEmpty())
        assertTrue((TransferQuarantine.call(app, "transferManifestIncarnations", emptyMap<String, Any>()) as List<*>).isEmpty())
        assertEquals(emptySet<String>(), TransferQuarantine.argumentKeys["transferManifestIncarnations"])
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        TransferQuarantine.move(app, id)
        TransferQuarantine.recordKeys(app, id, keysV2(id))
        TransferQuarantine.complete(app, id)
        val wires = TransferQuarantine.call(app, "transferManifestIncarnations", null) as List<*>
        assertEquals(1, wires.size)
        val entry = wires.single() as Map<*, *>
        assertEquals(setOf("state", "value", "reason"), entry.keys)
        assertEquals("present", entry["state"]); assertEquals(incarnation, entry["value"]); assertEquals("read", entry["reason"])
        // Read-only: the manifest still parses and is still complete (no state touched by the read).
        val dir = File(File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE), id)
        assertEquals("complete", TransferQuarantine.parse(File(dir, "manifest.json").readText(), id).getString("state"))
    }

    @Test fun crashAfterManifestOrMidMoveResumesTheSameQuarantine() {
        copyOldPhone()
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        // A second begin while one is open is refused: the open one is resumed, never a second genesis.
        assertThrows(Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), "decisiveAbsent", "sharedFiles", family) }
        val dir = File(File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE), id)
        // Mid-move crash: one unit already renamed.
        File(dir, "files/files").mkdirs()
        assertTrue(file("files/attestation_spike.token").renameTo(File(dir, "files/files/attestation_spike.token")))
        TransferQuarantine.move(app, id)
        TransferQuarantine.move(app, id) // idempotent
        assertEquals("t", File(dir, "files/files/attestation_spike.token").readText())
    }

    @Test fun conflictingBytesAreNeverOverwrittenOrDeleted() {
        copyOldPhone()
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        val dir = File(File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE), id)
        File(dir, "files/files").mkdirs(); File(dir, "files/files/attestation_spike.token").writeText("other")
        assertThrows(Exception::class.java) { TransferQuarantine.move(app, id) }
        assertEquals("t", file("files/attestation_spike.token").readText())
        assertEquals("other", File(dir, "files/files/attestation_spike.token").readText())
    }

    @Test fun keysRecordIsWriteOnceAndPathsCannotEscape() {
        copyOldPhone()
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        TransferQuarantine.move(app, id)
        TransferQuarantine.recordKeys(app, id, keysV2(id, mapOf("a" to "1")))
        TransferQuarantine.recordKeys(app, id, keysV2(id, mapOf("a" to "1")))
        assertThrows(Exception::class.java) { TransferQuarantine.recordKeys(app, id, keysV2(id, mapOf("a" to "2"))) }
        for (bad in listOf("databases/../x", "/etc/passwd", "cache/x", "databases/a/../../b")) {
            assertThrows(bad, Exception::class.java) { TransferQuarantine.shared(app, bad) }
        }
    }

    @Test fun channelEntryReturnsCodecValuesAndPropagatesFailures() {
        copyOldPhone(); decisive(TransferRead.ABSENT)
        val reply = TransferQuarantine.call(app, "transferEvidence", mapOf("sharedFiles" to family)) as Map<*, *>
        assertEquals(3, reply["version"])
        assertEquals("present", ((reply["sharedFiles"] as Map<*, *>)["databases/community.db"] as Map<*, *>)["state"])
        assertNull(((reply["quarantine"] as Map<*, *>)["id"]))
        val id = UUID.randomUUID().toString()
        val manifest = TransferQuarantine.call(app, "transferQuarantineBegin", mapOf("id" to id, "route" to "decisiveAbsent", "content" to "sharedFiles", "sharedFiles" to family)) as Map<*, *>
        assertEquals("moving", manifest["state"])
        TransferQuarantine.call(app, "transferQuarantineMove", mapOf("id" to id))
        assertThrows(Exception::class.java) { TransferQuarantine.call(app, "transferQuarantineComplete", mapOf("id" to id)) } // keys first
        TransferQuarantine.call(app, "transferQuarantineRecordKeys", mapOf("id" to id, "keys" to keysV2(id)))
        TransferQuarantine.call(app, "transferQuarantineComplete", mapOf("id" to id))
        assertThrows(Exception::class.java) { TransferQuarantine.call(app, "transferOther", emptyMap<String, Any>()) }
    }

    @Test fun changedFamilyAfterNativePublicationOrMoveIsNotAReadOnlyRefusal() {
        copyOldPhone()
        decisive(TransferRead.ABSENT)
        val engine = Any()
        fun call(method: String, args: Map<String, Any?>? = null) = TransferQuarantine.call(app, method, args, engine)
        val id = UUID.randomUUID().toString()
        val manifest = File(TransferQuarantine.namespace(app), "$id/manifest.json")
        val changed = RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        call("transferFenceCommunity")
        try {
            call("transferEvidence", mapOf("sharedFiles" to family))
            TransferQuarantine.beginStepForTest = { step -> if (step == "committed") throw changed }
            val beginError = assertThrows(TransferQuarantine.TransferMutationObservationChanged::class.java) {
                call("transferQuarantineBegin", mapOf(
                    "id" to id, "route" to "decisiveAbsent", "content" to "sharedFiles", "sharedFiles" to family,
                ))
            }
            assertSame(changed, beginError.cause)
            assertTrue(manifest.isFile)

            call("transferEvidence", mapOf("sharedFiles" to family))
            TransferQuarantine.moveStepForTest = { throw changed }
            val moveError = assertThrows(TransferQuarantine.TransferMutationObservationChanged::class.java) {
                call("transferQuarantineMove", mapOf("id" to id))
            }
            assertSame(changed, moveError.cause)
            assertEquals("moving", JSONObject(manifest.readText()).getString("state"))
        } finally {
            TransferQuarantine.beginStepForTest = null
            TransferQuarantine.moveStepForTest = null
            call("transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
        }
    }

    @Test fun communityOpenIsRefusedUntilTheQuarantineCompletesOrWhileTheProcessIsFenced() {
        try {
            assertTrue(TransferQuarantine.communityOpenAllowed(app))
            TransferQuarantine.processFence = true
            assertFalse("startup step not finished in this process", TransferQuarantine.communityOpenAllowed(app))
            TransferQuarantine.processFence = false
            copyOldPhone()
            val id = UUID.randomUUID().toString()
            TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
            assertFalse("unfinished manifest on disk", TransferQuarantine.communityOpenAllowed(app))
            TransferQuarantine.move(app, id)
            TransferQuarantine.recordKeys(app, id, keysV2(id))
            assertFalse(TransferQuarantine.communityOpenAllowed(app))
            TransferQuarantine.complete(app, id)
            assertTrue(TransferQuarantine.communityOpenAllowed(app))
            File(File(app.noBackupFilesDir, TransferQuarantine.NAMESPACE), "not-a-quarantine").writeText("x")
            assertFalse("an unreadable inventory is not 'none'", TransferQuarantine.communityOpenAllowed(app))
        } finally {
            TransferQuarantine.processFence = false
        }
    }

    /** Review F6 P1: a begin interrupted or failing at ANY step before its manifest is committed leaves no
     * dead-end: the next start reads the inventory, the community opens, and a new begin succeeds. */
    @Test fun beginInterruptedBeforeItsCommitLeavesNoDeadEnd() {
        for (step in listOf("hashed", "staged", "manifestWritten")) {
            clean(); copyOldPhone()
            TransferQuarantine.beginStepForTest = { if (it == step) throw IllegalStateException("killed at $it") }
            assertThrows(step, Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), "decisiveAbsent", "sharedFiles", family) }
            TransferQuarantine.beginStepForTest = null
            // Next start: the inventory is readable, nothing is open, every source byte is still in place.
            assertEquals(step, "none", TransferQuarantine.evidence(app, family).getJSONObject("quarantine").getString("state"))
            assertTrue(step, TransferQuarantine.communityOpenAllowed(app))
            assertTrue(step, file("databases/community.db").exists() && file("files/attestation_spike.token").exists())
            val id = UUID.randomUUID().toString()
            assertEquals(step, "moving", TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family).getString("state"))
            TransferQuarantine.move(app, id)
        }
    }

    /** Review F6 P3-C: only the format-2 record (secure copy names, never values) is accepted. */
    @Test fun theKeysRecordIsFormatTwoOnlyAndNeverHoldsASecureValue() {
        copyOldPhone()
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        TransferQuarantine.move(app, id)
        val formatOne = JSONObject().put("formatVersion", 1).put("prefs", JSONObject())
            .put("secure", JSONObject().put("community_session_v1", "secret-value")).toString().toByteArray()
        val valueInV2 = JSONObject().put("formatVersion", 2).put("prefs", JSONObject())
            .put("secure", JSONObject().put("community_session_v1", JSONObject().put("keptIn", "secureStorage")
                .put("key", "sr_transfer_quarantine_v1:$id:community_session_v1").put("value", "secret-value"))).toString().toByteArray()
        val otherCopy = keysV2(UUID.randomUUID().toString(), secure = listOf("community_session_v1"))
        val extraKey = JSONObject(String(keysV2(id))).put("note", "x").toString().toByteArray()
        for ((name, bad) in listOf("format 1" to formatOne, "value in v2" to valueInV2, "another quarantine's copy" to otherCopy, "extra key" to extraKey)) {
            assertThrows(name, Exception::class.java) { TransferQuarantine.recordKeys(app, id, bad) }
        }
        assertFalse(File(File(TransferQuarantine.namespace(app), id), "keys.json").exists())
        TransferQuarantine.recordKeys(app, id, keysV2(id, mapOf("community_gate_cache_v1" to "{}"), listOf("community_session_v1")))
        assertEquals("keysRecorded", TransferQuarantine.evidence(app, family).getJSONObject("quarantine").getString("phase"))
    }

    /** Review F6 P3-A: a stage left by an earlier interrupted begin is cleared by the next begin (no residue). */
    @Test fun aStaleStageIsClearedByTheNextBegin() {
        copyOldPhone()
        val root = TransferQuarantine.namespace(app).apply { mkdirs() }
        val stale = File(root, ".${UUID.randomUUID()}.staging").apply { mkdirs() }
        File(stale, "manifest.json").writeText("{\"partial\":true}")
        val id = UUID.randomUUID().toString()
        TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family)
        assertFalse("the stale stage is gone", stale.exists())
        assertEquals("only the committed quarantine remains", listOf(id), root.list()!!.sorted())
    }

    /** Review F6 P3-A: the commit is ONE rename of the staged directory — the published manifest is the very file
     * that was staged and synced (same inode), never a copy — and an interruption right after it (before the
     * directory sync) already leaves a complete quarantine that the next start resumes. */
    @Test fun theCommitIsOneRenameAndCompleteWhenInterruptedRightAfterIt() {
        copyOldPhone()
        val id = UUID.randomUUID().toString()
        val stage = File(TransferQuarantine.namespace(app), ".$id.staging")
        var stagedKey: Any? = null
        TransferQuarantine.beginStepForTest = {
            when (it) {
                "manifestWritten" -> stagedKey = Files.readAttributes(
                    File(stage, "manifest.json").toPath(), java.nio.file.attribute.BasicFileAttributes::class.java,
                ).fileKey()
                "committed" -> throw IllegalStateException("killed after the commit")
            }
        }
        assertThrows(Exception::class.java) { TransferQuarantine.begin(app, id, "decisiveAbsent", "sharedFiles", family) }
        TransferQuarantine.beginStepForTest = null
        val published = File(TransferQuarantine.namespace(app), "$id/manifest.json")
        assertNotNull(stagedKey)
        assertEquals(
            "renamed, not copied",
            stagedKey,
            Files.readAttributes(published.toPath(), java.nio.file.attribute.BasicFileAttributes::class.java).fileKey(),
        )
        assertFalse("no stage remains", stage.exists())
        val q = TransferQuarantine.evidence(app, family).getJSONObject("quarantine")
        assertEquals(listOf("inProgress", id, "moving"), listOf(q.getString("state"), q.getString("id"), q.getString("phase")))
        assertFalse(TransferQuarantine.communityOpenAllowed(app))
        TransferQuarantine.move(app, id) // the next start resumes the same quarantine
    }

    @Test fun aBeginThatFailsOnAnUnreadableSourceLeavesNothing() {
        copyOldPhone()
        val target = file("files/elsewhere").apply { writeText("x") }
        file("files/attestation_spike.token").delete()
        Files.createSymbolicLink(file("files/attestation_spike.token").toPath(), target.toPath())
        assertThrows(Exception::class.java) { TransferQuarantine.begin(app, UUID.randomUUID().toString(), "decisiveAbsent", "sharedFiles", family) }
        assertThrows(RecoverySourceFailure::class.java) { TransferQuarantine.evidence(app, family) }
        assertTrue(TransferQuarantine.communityOpenAllowed(app))
        file("files/attestation_spike.token").delete(); target.delete()
        assertEquals("none", TransferQuarantine.evidence(app, family).getJSONObject("quarantine").getString("state"))
    }

    /** D274 review: a same-size change of the original while it is copied is unreadable (sha256, not size). */
    @Test fun aChangedOriginalRefusesTheReadAndDiscardsTheCopy() {
        val db = communityDb()
        TransferQuarantine.afterIncarnationCopyForTest = {
            java.io.RandomAccessFile(db, "rw").use { raf -> raf.seek(raf.length() - 1); val b = raf.read(); raf.seek(raf.length() - 1); raf.write(b xor 0xff) }
        }
        val size = db.length()
        val failure = assertThrows(RecoverySourceFailure::class.java) {
            TransferQuarantine.incarnation(app)
        }
        assertEquals("same size", size, db.length())
        assertEquals(RecoverySourceFailure.Kind.changedFamily, failure.kind)
        assertTrue("the temporary copy is removed", app.cacheDir.list()!!.none { it.startsWith("transfer-incarnation-") })
        TransferQuarantine.afterIncarnationCopyForTest = null
        db.delete(); communityDb()
        assertEquals("present", TransferQuarantine.incarnation(app).getString("state"))
    }

    /** D274 review: copies left by a process that died inside the read are removed by the next read. */
    @Test fun incarnationCopiesLeftByADeadProcessAreSweptByTheNextRead() {
        communityDb()
        val stale = File(app.cacheDir, "transfer-incarnation-${UUID.randomUUID()}").apply { mkdirs() }
        File(stale, "community.db").writeText("copy of a dead process")
        File(stale, "community.db-wal").writeText("x")
        val unrelated = File(app.cacheDir, "transfer-other").apply { writeText("keep") }
        assertEquals("present", TransferQuarantine.incarnation(app).getString("state"))
        assertFalse(stale.exists())
        assertTrue(app.cacheDir.list()!!.none { it.startsWith("transfer-incarnation-") })
        assertEquals("keep", unrelated.readText()); unrelated.delete()
        // Without a shared DB the sweep still runs (every cold start reads the evidence).
        file("databases/community.db").delete()
        File(app.cacheDir, "transfer-incarnation-${UUID.randomUUID()}").mkdirs()
        assertEquals("absent", TransferQuarantine.incarnation(app).getString("state"))
        assertTrue(app.cacheDir.list()!!.none { it.startsWith("transfer-incarnation-") })
    }
}
