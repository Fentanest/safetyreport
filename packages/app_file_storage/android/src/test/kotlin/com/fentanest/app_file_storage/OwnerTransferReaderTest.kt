package com.fentanest.app_file_storage

import android.app.Application
import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest

/** D274-O3: the OWNER decisive reader exists on the PRODUCT path. Nothing here installs a reader by hand: the
 * real plugin is attached (as the engine does at start) and `transferEvidence` goes through the real handler and
 * codec. Before O3 the plugin installed no reader, so `ownerCreationRecord` was `unreadable` on every phone and a
 * transferred phone (and a same phone with a never-bound control row) stayed `TransferUnresolved`. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [29])
class OwnerTransferReaderTest {
    private lateinit var app: Application
    private var handler: BinaryMessenger.BinaryMessageHandler? = null
    private val messenger = object : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) = Unit
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (channel == "com.fentanest.app_file_storage/files") this@OwnerTransferReaderTest.handler = handler
        }
    }
    private val root: File get() = TransferQuarantine.dataRoot(app)
    private val scope: File get() = File(app.noBackupFilesDir, "creation-scope")
    private val communityKey: String get() =
        CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(File(root, "databases/community.db").path))

    @Before fun attach() {
        app = RuntimeEnvironment.getApplication()
        OwnerTransfer.reader = null; TransferDecisive.reader = null
        scope.setReadable(true); scope.setExecutable(true); scope.deleteRecursively()
        File(root, "databases").deleteRecursively()
        val binding = FlutterPlugin.FlutterPluginBinding::class.java.constructors.single()
            .newInstance(app, null, messenger, null, null, null, null) as FlutterPlugin.FlutterPluginBinding
        AppFileStoragePlugin().onAttachedToEngine(binding)
    }
    @After fun reset() { scope.setReadable(true); scope.setExecutable(true); OwnerTransfer.reader = null }

    private fun invoke(method: String, arguments: Any?): Any? {
        var reply: ByteBuffer? = null; var replied = false
        val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, arguments)).apply { flip() }
        handler!!.onMessage(message) { reply = it; replied = true }
        val deadline = System.currentTimeMillis() + 10_000
        while (!replied && System.currentTimeMillis() < deadline) { shadowOf(Looper.getMainLooper()).idle(); Thread.sleep(5) }
        assertTrue("$method replied", replied)
        return StandardMethodCodec.INSTANCE.decodeEnvelope(reply!!.apply { rewind() })
    }

    private fun evidence(): Map<*, *> =
        invoke("transferEvidence", mapOf("sharedFiles" to listOf("databases/community.db"))) as Map<*, *>
    private fun ownerRecord() = (evidence()["decisive"] as Map<*, *>)["ownerCreationRecord"]

    /** A pre-4.9 shared DB as a v2.7.5 phone (or the copy a transfer brought) has it: no receipt. */
    private fun sharedDb(receipt: String? = null) {
        val db = File(root, "databases/community.db").apply { parentFile!!.mkdirs() }
        SQLiteDatabase.openOrCreateDatabase(db, null).use { sql ->
            sql.rawQuery("PRAGMA journal_mode=DELETE", null).use { it.moveToFirst() }
            sql.execSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
            sql.execSQL("INSERT INTO meta VALUES('db_incarnation','0f8fad5b-d9cb-469f-a165-70867728950e')")
            if (receipt != null) sql.execSQL("INSERT INTO meta VALUES('creation_receipt', ?)", arrayOf(receipt))
        }
        File(db.path + "-journal").delete()
    }
    private fun tree(dir: File): Map<String, String> = if (!dir.exists()) emptyMap() else dir.walkTopDown().filter { it.isFile }
        .associate { it.relativeTo(dir).path to MessageDigest.getInstance("SHA-256").digest(it.readBytes()).joinToString("") { b -> "%02x".format(b) } }

    @Test fun thePluginInstallsTheOwnerReaderAtAttach() {
        assertSame(OwnerTransferEvidence, OwnerTransfer.reader)
    }

    /** ② transferred phone (no-backup empty, shared DB copied) and ①′ same phone with a never-bound row (no
     * record, no receipt): the record family is positively ABSENT on the product path, and the receipt rows the
     * Dart C-row rule needs arrive (none here). */
    @Test fun aPhoneWithoutTheCommunityRecordReadsAbsentThroughTheRealChannel() {
        sharedDb()
        val e = evidence()
        assertEquals("absent", (e["decisive"] as Map<*, *>)["ownerCreationRecord"])
        val rows = e["communityRows"] as Map<*, *>
        assertEquals("present", rows["state"])
        assertEquals(emptyList<Any>(), rows["creationReceipt"])
        assertFalse("reading creates nothing", scope.exists())
    }

    @Test fun theCommunityRecordFamilyIsPresentAndOtherKeysDoNotCount() {
        sharedDb(receipt = "{\"v\":1,\"creator\":\"fixture\",\"operation\":\"legacy\",\"created_at\":\"2026-01-01T00:00:00Z\"}")
        scope.mkdirs()
        File(scope, "${"a".repeat(64)}.creation-record.json").writeText("{}") // another store's record (personal DB)
        assertEquals("another key is not the community record", "absent", ownerRecord())
        for (suffix in listOf(".creation-record.json.tmp", ".creation-record.json.bak", ".creation-record.json")) {
            File(scope, communityKey + suffix).writeText("{}")
            assertEquals(suffix, "present", ownerRecord())
        }
        val receipt = ((evidence()["communityRows"] as Map<*, *>)["creationReceipt"] as List<*>).single() as Map<*, *>
        assertEquals("text", receipt["t"])
        val before = tree(scope)
        evidence()
        assertEquals("read-only", before, tree(scope))
    }

    @Test fun readFailuresAreUnreadableNeverAbsent() {
        sharedDb()
        scope.parentFile!!.mkdirs(); scope.writeText("not a folder")
        assertEquals("scope is a file", "unreadable", ownerRecord())
        scope.delete(); scope.mkdirs()
        File(scope, "$communityKey.creation-record.json").mkdirs()
        assertEquals("the record name is a folder", "unreadable", ownerRecord())
        File(scope, "$communityKey.creation-record.json").delete()
        val outside = java.nio.file.Files.createTempDirectory("owner-record-link-").toFile()
        try {
            java.nio.file.Files.createSymbolicLink(File(scope, "$communityKey.creation-record.json.bak").toPath(), File(outside, "x").apply { writeText("{}") }.toPath())
            assertEquals("a link", "unreadable", ownerRecord())
            File(scope, "$communityKey.creation-record.json.bak").delete()
        } finally { outside.deleteRecursively() }
        assertTrue(scope.setReadable(false) && scope.setExecutable(false))
        assertNull("precondition: the test process honours the permission", scope.list())
        assertEquals("the folder cannot be listed", "unreadable", ownerRecord())
    }

    @Test fun withoutADatabasesFolderOnlyAnEmptyScopeIsAbsent() {
        assertEquals("nothing at all", "absent", ownerRecord())
        scope.mkdirs()
        File(scope, "unrelated.lock").writeText("")
        assertEquals("no record file", "absent", ownerRecord())
        File(scope, "${"b".repeat(64)}.creation-record.json").writeText("{}")
        assertEquals("a record whose key cannot be fixed", "unreadable", ownerRecord())
    }
}
