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
import java.security.MessageDigest
import java.util.UUID

/** D274 I0-5 v4.5 (B′): `communityRows` and `sharedDbIncarnation` come from ONE copy of the community family; the
 * original is never opened, a change while copying is unreadable for both, and dead copies are swept. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class CommunityRowsTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val root: File get() = TransferQuarantine.dataRoot(app)
    private val db: File get() = File(root, "databases/community.db")
    private val incarnation = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private val fixture: JSONObject by lazy {
        // Gradle runs unit tests in the module directory (packages/app_file_storage/android).
        val file = listOf("../test/fixtures/community_rows_envelope_v1.json", "packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json")
            .map { File(System.getProperty("user.dir"), it) }.first { it.isFile }
        JSONObject(file.readText())
    }

    @Before fun clean() {
        File(root, "databases").apply { mkdirs() }.listFiles()?.forEach { it.deleteRecursively() }
        app.cacheDir.listFiles()?.filter { it.name.startsWith("transfer-incarnation-") }?.forEach { it.deleteRecursively() }
    }
    @After fun reset() { TransferQuarantine.afterIncarnationCopyForTest = null }

    private fun sha(f: File) = MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") { "%02x".format(it) }
    private fun family() = listOf("", "-wal", "-journal", "-shm").map { File(db.path + it) }
    private fun state(f: File) = if (f.exists()) Triple(f.length(), f.lastModified(), sha(f)) else null

    private fun build(sql: List<String>) {
        SQLiteDatabase.openOrCreateDatabase(db, null).use { c ->
            c.rawQuery("PRAGMA journal_mode=DELETE", null).use { it.moveToFirst() }
            sql.forEach { c.execSQL(it) }
        }
        File(db.path + "-journal").delete()
    }

    /** JSON → comparable values: integral numbers as Long, other numbers as Double, deletionPending sorted. */
    private fun norm(v: Any?): Any? = when (v) {
        null, JSONObject.NULL -> null
        is JSONObject -> v.keys().asSequence().associateWith { norm(v.get(it)) }
        is JSONArray -> (0 until v.length()).map { norm(v.get(it)) }
        is Int, is Long -> (v as Number).toLong()
        is Double, is Float -> (v as Number).toDouble()
        else -> v
    }
    @Suppress("UNCHECKED_CAST")
    private fun rowsNorm(o: JSONObject): Map<String, Any?> = norm(o).let { m ->
        val map = (m as Map<String, Any?>).toMutableMap()
        (map["deletionPending"] as? List<Map<String, Any?>>)?.let { list -> map["deletionPending"] = list.sortedBy { it["key"] as String } }
        map
    }

    /** (마) The shared contract fixture: Kotlin's envelopes for each storage class. */
    @Test fun fixtureCasesProduceTheExpectedEnvelopes() {
        val cases = fixture.getJSONArray("cases")
        assertTrue(cases.length() >= 3)
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i); clean()
            val sql = case.getJSONArray("sql").let { a -> (0 until a.length()).map { a.getString(it) } }
            build(sql)
            val read = TransferQuarantine.communityRead(app)
            assertEquals(case.getString("name"), rowsNorm(case.getJSONObject("expected")), rowsNorm(read.rows))
            assertEquals(case.getString("name"), "present", read.incarnation.getString("state"))
        }
        // Through the channel codec: an int stays a 64-bit integer, a real a double, a blob base64 text.
        val evidence = TransferQuarantine.call(app, "transferEvidence", mapOf("sharedFiles" to listOf("databases/community.db"))) as Map<*, *>
        val rows = evidence["communityRows"] as Map<*, *>
        assertEquals(setOf("state", "authorityTable", "authority", "deletionPending", "creationReceipt"), rows.keys)
        assertEquals(false, rows["authorityTable"])
    }

    @Test fun anAbsentCommunityDbIsAbsentForBothAndRowsAreReadEvenWithoutAnIncarnation() {
        val read = TransferQuarantine.communityRead(app)
        assertEquals(listOf("absent", "absent"), listOf(read.incarnation.getString("state"), read.rows.getString("state")))
        assertTrue(read.rows.isNull("authority") && read.rows.isNull("deletionPending") && read.rows.isNull("authorityTable") && read.rows.isNull("creationReceipt"))
        // The DB exists but has no db_incarnation row: incarnation is absent(read) — the rows are still read, never
        // folded into "no community.db".
        build(listOf("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)", "INSERT INTO meta VALUES('deletion_pending:x','1')"))
        val noUuid = TransferQuarantine.communityRead(app)
        assertEquals(listOf("absent", "read"), listOf(noUuid.incarnation.getString("state"), noUuid.incarnation.getString("reason")))
        assertEquals("present", noUuid.rows.getString("state"))
        assertEquals(1, noUuid.rows.getJSONArray("deletionPending").length())
        assertEquals("no receipt row is an empty list, never null", 0, noUuid.rows.getJSONArray("creationReceipt").length())
        // No meta table: both are unreadable (the deletion query cannot run).
        clean(); build(listOf("CREATE TABLE other(x)"))
        val noMeta = TransferQuarantine.communityRead(app)
        assertEquals(listOf("unreadable", "unreadable"), listOf(noMeta.incarnation.getString("state"), noMeta.rows.getString("state")))
        // Not SQLite at all.
        clean(); db.writeText("not sqlite")
        val bad = TransferQuarantine.communityRead(app)
        assertEquals(listOf("unreadable", "unreadable"), listOf(bad.incarnation.getString("state"), bad.rows.getString("state")))
    }

    /** (가)+(다) Rows that live only in an uncheckpointed WAL are what an opener of the original would see; the
     * original family keeps its bytes and mtime. */
    @Test fun uncheckpointedWalRowsAreSeenAndTheOriginalIsNeverTouched() {
        val writer = SQLiteDatabase.openOrCreateDatabase(db, null)
        try {
            writer.enableWriteAheadLogging()
            writer.rawQuery("PRAGMA wal_autocheckpoint=0", null).use { it.moveToFirst() }
            writer.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
            writer.execSQL("INSERT INTO meta VALUES('db_incarnation', ?)", arrayOf(incarnation))
            writer.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { it.moveToFirst() }
            writer.execSQL("INSERT INTO meta VALUES('deletion_pending:wal-only','only in the wal')")
            writer.execSQL("CREATE TABLE auth_authority(id INTEGER PRIMARY KEY, phase TEXT)")
            writer.execSQL("INSERT INTO auth_authority VALUES(1,'stable')")
            val wal = File(db.path + "-wal")
            assertTrue("the rows are in the WAL", wal.isFile && wal.length() > 0)
            val main = String(db.readBytes(), Charsets.ISO_8859_1)
            assertFalse("not checkpointed into the main file", main.contains("only in the wal"))
            val before = family().map(::state)
            val read = TransferQuarantine.communityRead(app)
            assertEquals("original sha256/mtime unchanged", before, family().map(::state))
            assertEquals("present", read.incarnation.getString("state"))
            assertEquals(true, read.rows.getBoolean("authorityTable"))
            assertEquals("stable", read.rows.getJSONArray("authority").getJSONObject(0).getJSONObject("phase").getString("v"))
            val pending = read.rows.getJSONArray("deletionPending")
            assertEquals(1, pending.length())
            assertEquals("only in the wal", pending.getJSONObject(0).getJSONObject("value").getString("v"))
        } finally { writer.close() }
    }

    /** (가) A hot journal (transaction interrupted after its pages spilled into the main file) is rolled back in the
     * copy: the read shows the committed state, never the half-written one. */
    @Test fun aHotJournalIsRolledBackInTheCopyOnly() {
        val stage = File(app.cacheDir, "hot-journal-stage-${UUID.randomUUID()}").apply { mkdirs() }
        try {
            val committed: ByteArray
            SQLiteDatabase.openOrCreateDatabase(db, null).use { w ->
                w.rawQuery("PRAGMA journal_mode=DELETE", null).use { it.moveToFirst() }
                w.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
                w.execSQL("INSERT INTO meta VALUES('db_incarnation', ?)", arrayOf(incarnation))
                w.execSQL("INSERT INTO meta VALUES('deletion_pending:a','committed')")
                w.execSQL("CREATE TABLE filler(x BLOB)")
                committed = db.readBytes()
                w.rawQuery("PRAGMA cache_size=2", null).use { it.moveToFirst() }
                w.beginTransaction()
                try {
                    w.execSQL("UPDATE meta SET value='half-written' WHERE key='deletion_pending:a'")
                    repeat(400) { w.execSQL("INSERT INTO filler VALUES(randomblob(3000))") }
                    // The process "dies" here: the main file already holds spilled pages, the journal the originals.
                    File(db.path).copyTo(File(stage, "community.db"))
                    File(db.path + "-journal").copyTo(File(stage, "community.db-journal"))
                } finally { w.endTransaction() }
            }
            File(db.path + "-journal").delete()
            File(stage, "community.db").copyTo(db, overwrite = true)
            File(stage, "community.db-journal").copyTo(File(db.path + "-journal"), overwrite = true)
            assertFalse("the main file holds uncommitted pages", db.readBytes().contentEquals(committed))
            val before = family().map(::state)
            val read = TransferQuarantine.communityRead(app)
            assertEquals("the original hot journal is left as it was", before, family().map(::state))
            assertEquals("present", read.incarnation.getString("state"))
            assertEquals("committed", read.rows.getJSONArray("deletionPending").getJSONObject(0).getJSONObject("value").getString("v"))
        } finally { stage.deleteRecursively() }
    }

    /** (나) A same-size change of the WAL while copying makes BOTH values unreadable (sha256, not size). Removing
     * the before/after sha256 check makes this test fail. */
    @Test fun aSameSizeChangeWhileCopyingMakesBothUnreadable() {
        val writer = SQLiteDatabase.openOrCreateDatabase(db, null)
        try {
            writer.enableWriteAheadLogging()
            writer.rawQuery("PRAGMA wal_autocheckpoint=0", null).use { it.moveToFirst() }
            writer.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
            writer.execSQL("INSERT INTO meta VALUES('db_incarnation', ?)", arrayOf(incarnation))
            val wal = File(db.path + "-wal")
            assertTrue(wal.length() > 0)
            TransferQuarantine.afterIncarnationCopyForTest = {
                java.io.RandomAccessFile(wal, "rw").use { raf -> raf.seek(raf.length() - 1); val b = raf.read(); raf.seek(raf.length() - 1); raf.write(b xor 0xff) }
            }
            val size = wal.length()
            val read = TransferQuarantine.communityRead(app)
            assertEquals("same size", size, wal.length())
            assertEquals(listOf("unreadable", "unreadable"), listOf(read.incarnation.getString("state"), read.rows.getString("state")))
            assertTrue(read.rows.isNull("authority") && read.rows.isNull("creationReceipt"))
            assertTrue("the copy is removed", app.cacheDir.list()!!.none { it.startsWith("transfer-incarnation-") })
        } finally {
            TransferQuarantine.afterIncarnationCopyForTest = null
            writer.close()
        }
    }

    /** (라) Copies a dead process left are removed by the sweep channel (the local data wipe calls it) and by the
     * next read; an unrelated cache entry stays. */
    @Test fun theSweepChannelRemovesDeadCopiesOnly() {
        val stale = File(app.cacheDir, "transfer-incarnation-${UUID.randomUUID()}").apply { mkdirs() }
        File(stale, "community.db").writeText("copy of a dead process")
        val loose = File(app.cacheDir, "transfer-incarnation-${UUID.randomUUID()}").apply { writeText("x") }
        val unrelated = File(app.cacheDir, "transfer-other-${UUID.randomUUID()}").apply { writeText("keep") }
        try {
            assertNull(TransferQuarantine.call(app, "transferSweepTemporaryCopies", null))
            assertFalse(stale.exists() || loose.exists())
            assertEquals("keep", unrelated.readText())
            assertEquals(emptySet<String>(), TransferQuarantine.argumentKeys["transferSweepTemporaryCopies"])
            assertThrows(ChannelArgumentsInvalid::class.java) { TransferQuarantine.call(app, "transferSweepTemporaryCopies", mapOf("x" to 1)) }
        } finally { unrelated.delete() }
    }
}
