package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ApplicationInfo
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeDecisive
import com.fentanest.app_file_storage.RecoverySourceFailure
import com.fentanest.app_file_storage.OwnerTransfer
import com.fentanest.app_file_storage.OwnerTransferEvidence
import com.fentanest.app_file_storage.TransferQuarantine
import com.fentanest.app_file_storage.TransferDecisive
import com.fentanest.app_file_storage.TransferLedger
import com.fentanest.app_file_storage.TransferRead
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import io.flutter.plugin.common.BinaryMessenger
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files

/** F6 T2 결정 묶음 native 판독. Fail-first: read()는 스텁이라 전부 실패한다. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class TransferDecisiveEvidenceTest {
    private val app:Context=RuntimeEnvironment.getApplication()
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication()
        val root=Files.createTempDirectory("transfer-decisive-").toFile()
        val data = File(root, "data").apply { mkdir() }
        val app:Context=object:ContextWrapper(base) {
            override fun getApplicationInfo(): ApplicationInfo =
                ApplicationInfo(base.applicationInfo).apply { dataDir = data.absolutePath }
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(data,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("tdec-$name",mode)
        }
        fun snap():Map<String,ByteArray> = root.walkTopDown().filter {it.isFile}.associate {it.relativeTo(root).path to it.readBytes()}
        private fun sameBytes(a:Map<String,ByteArray>,b:Map<String,ByteArray>) = a.keys==b.keys && a.all {(k,v) ->b[k]?.contentEquals(v)==true}
        fun read():NativeDecisive {val before=snap();return TransferDecisiveEvidence().read(app).also {assertTrue(sameBytes(before,snap()))}}
        override fun close(){root.deleteRecursively()}
    }
    private fun seedControlDb(world:World,body:JSONObject?) {
        val file=File(world.root,"campaign_control_v1.db")
        SQLiteDatabase.openOrCreateDatabase(file,null).use {db ->
            db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
            db.execSQL("CREATE TABLE request_head(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
            db.execSQL("CREATE TABLE operation_receipt(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
            if(body!=null)db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",body.toString()))
        }
    }
    private fun seedWorkDb(world:World,unique:String,tag:String,worker:String="com.fentanest.community_attestation.CommunityBackgroundWorker") {
        val id=uuid();val file=File(world.root,"androidx.work.workdb")
        SQLiteDatabase.openOrCreateDatabase(file,null).use {db ->
            db.execSQL("PRAGMA user_version=24")
            for(t in listOf("Dependency","WorkProgress","Preference"))db.execSQL("CREATE TABLE $t(x TEXT)")
            db.execSQL("CREATE TABLE WorkSpec(id TEXT PRIMARY KEY,worker_class_name TEXT)")
            db.execSQL("CREATE TABLE WorkTag(tag TEXT,work_spec_id TEXT)")
            db.execSQL("CREATE TABLE WorkName(name TEXT PRIMARY KEY,work_spec_id TEXT)")
            db.execSQL("CREATE TABLE SystemIdInfo(x TEXT)")
            db.execSQL("CREATE TABLE room_master_table(id INTEGER PRIMARY KEY,identity_hash TEXT)")
            db.execSQL("INSERT INTO room_master_table(id,identity_hash) VALUES(42,'08b926448d86528e697981ddd30459f7')")
            db.execSQL("INSERT INTO WorkSpec(id,worker_class_name) VALUES('$id','$worker')")
            db.execSQL("INSERT INTO WorkName(name,work_spec_id) VALUES('$unique','$id')")
            db.execSQL("INSERT INTO WorkTag(tag,work_spec_id) VALUES('$tag','$id')")
        }
    }

    @Test fun emptyNamespaceReadsAllAbsent() {
        World().use {
            val r=it.read()
            assertEquals(TransferRead.ABSENT,r.nativeControlFamily)
            assertEquals(TransferRead.ABSENT,r.attestationSequence)
            assertEquals(TransferRead.ABSENT,r.nativeWorkState)
            assertEquals(TransferLedger.NEVER_BOUND,r.ledger)
        }
    }
    @Test fun emptyControlFileIsPresentFamilyButNeverBoundLedger() {
        World().use {
            File(it.root,"campaign_control_v1.db").writeBytes(ByteArray(0))
            val r=it.read()
            assertEquals(TransferRead.PRESENT,r.nativeControlFamily)
            assertEquals(TransferLedger.NEVER_BOUND,r.ledger)
        }
    }
    @Test fun boundLedgerReadsBound() {
        World().use {
            seedControlDb(it,obj("schemaVersion" to 2,"ledgerEpoch" to uuid(),"boundDbUuid" to uuid(),"resetState" to "Ready"))
            assertEquals(TransferLedger.BOUND,it.read().ledger)
        }
    }
    @Test fun unfinishedHeadReadsPending() {
        World().use {w ->
            seedControlDb(w,obj("schemaVersion" to 2,"resetState" to "Ready"))
            SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->
                db.execSQL("INSERT INTO request_head(id,body) VALUES(?,?)",arrayOf("r:work","{}"))
            }
            assertEquals(TransferLedger.PENDING,w.read().ledger)
        }
    }
    @Test fun sequenceFileReadsPresent() {
        World().use {
            val dir=File(it.root,"community_attestation").also {d ->d.mkdirs()}
            File(dir,"sequence-abc").writeBytes("41".toByteArray())
            assertEquals(TransferRead.PRESENT,it.read().attestationSequence)
        }
    }
    @Test fun neutralWorkDbTagReadsAbsent() {
        World().use {
            seedWorkDb(it,"community-diagnostics-periodic-v1","community-task:community-diagnostics-v1")
            assertEquals(TransferRead.ABSENT,it.read().nativeWorkState)
        }
    }
    @Test fun neutralWorkDbReadsAbsent() {
        World().use {
            val file=File(it.root,"androidx.work.workdb")
            SQLiteDatabase.openOrCreateDatabase(file,null).use {db ->
                db.execSQL("PRAGMA user_version=24")
                for(t in listOf("Dependency","WorkProgress","Preference"))db.execSQL("CREATE TABLE $t(x TEXT)")
                db.execSQL("CREATE TABLE WorkSpec(id TEXT PRIMARY KEY,worker_class_name TEXT)")
                db.execSQL("CREATE TABLE WorkTag(tag TEXT,work_spec_id TEXT)")
                db.execSQL("CREATE TABLE WorkName(name TEXT PRIMARY KEY,work_spec_id TEXT)")
                db.execSQL("CREATE TABLE SystemIdInfo(x TEXT)")
                db.execSQL("CREATE TABLE room_master_table(id INTEGER PRIMARY KEY,identity_hash TEXT)")
                db.execSQL("INSERT INTO room_master_table(id,identity_hash) VALUES(42,'08b926448d86528e697981ddd30459f7')")
            }
            assertEquals(TransferRead.ABSENT,it.read().nativeWorkState)
        }
    }
    @Test fun unknownWorkDbTagReadsPresent() {
        World().use {
            seedWorkDb(it,"community-upload-v1","community-task:community-upload-v1")
            assertEquals(TransferRead.PRESENT,it.read().nativeWorkState)
        }
    }
    @Test fun the197FamilyAfterWorkPruningHasNoDecisiveTrace() {
        World().use { world ->
            val shared = "databases/community.db"
            val file = File(world.data, shared).apply { parentFile!!.mkdirs() }
            SQLiteDatabase.openOrCreateDatabase(file, null).use { db ->
                db.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
                db.execSQL("INSERT INTO meta VALUES('local_dataset_id', '9c02f15d-1e74-4c45-a613-acbfa37c2a38')")
                db.execSQL("CREATE TABLE source_journal(event_id TEXT PRIMARY KEY)")
                db.execSQL("INSERT INTO source_journal VALUES('fixture-event')")
            }
            val work = File(world.root, "androidx.work.workdb")
            seedWorkDb(
                world,
                "community-upload-periodic",
                "dev.fluttercommunity.workmanager.BackgroundWorker",
                "dev.fluttercommunity.workmanager.BackgroundWorker",
            )
            val fixturePath = "test/fixtures/transfer_evidence_v3.json"
            val fixture = generateSequence(File(requireNotNull(System.getProperty("user.dir")))) { it.parentFile }
                .map { File(it, fixturePath) }
                .first { it.isFile }
            val expected = JSONObject(fixture.readText())
            // The measured byte length depends on the SQLite page size on the test host.
            expected.getJSONObject("sharedFiles").getJSONObject(shared).put("bytes", file.length())

            val oldNative = TransferDecisive.reader
            val oldOwner = OwnerTransfer.reader
            try {
                TransferDecisiveEvidence.install()
                OwnerTransferEvidence.install()
                val scheduled = TransferQuarantine.evidence(world.app, listOf(shared))
                assertEquals("present", scheduled.getJSONObject("decisive").getString("nativeWorkState"))
                SQLiteDatabase.openDatabase(work.path, null, SQLiteDatabase.OPEN_READWRITE).use { db ->
                    db.execSQL("DELETE FROM WorkTag")
                    db.execSQL("DELETE FROM WorkName")
                    db.execSQL("DELETE FROM WorkSpec")
                }
                val before = world.snap()
                val actual = TransferQuarantine.evidence(world.app, listOf(shared))
                assertEquals(expected.keys().asSequence().toSet(), actual.keys().asSequence().toSet())
                expected.keys().forEach { key -> assertEquals(key, expected.get(key).toString(), actual.get(key).toString()) }
                val after = world.snap()
                assertEquals(before.keys, after.keys)
                before.forEach { (name, bytes) -> assertArrayEquals(name, bytes, after[name]) }
            } finally {
                TransferDecisive.reader = oldNative
                OwnerTransfer.reader = oldOwner
            }
        }
    }

    @Test fun transferablePrefsDoNotCount() {
        World().use {
            it.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
                .putString("definition:community-status-check-v3","fixed-entry-v1|community-status-check-v3|900000|0|false").putInt("schema:community-status-check-v3",1).commit()
            assertEquals(TransferRead.ABSENT,it.read().nativeWorkState)
        }
    }
    @Test fun corruptControlFileReadsUnreadable() {
        World().use {
            File(it.root,"campaign_control_v1.db").writeBytes("not a database at all".toByteArray())
            val r=it.read()
            assertEquals(TransferRead.PRESENT,r.nativeControlFamily)
            assertEquals(TransferLedger.UNREADABLE,r.ledger)
        }
    }
    @Test fun controlSidecarsWithoutMainArePresentWithUnreadableLedger() {
        World().use {
            val sidecar = File(it.root, "campaign_control_v1.db-wal")
            val bytes = byteArrayOf(11, 12, 13)
            sidecar.writeBytes(bytes)
            val evidence = it.read()
            assertEquals(TransferRead.PRESENT, evidence.nativeControlFamily)
            assertEquals(TransferLedger.UNREADABLE, evidence.ledger)
            assertFalse(File(it.root, "campaign_control_v1.db").exists())
            assertArrayEquals(bytes, sidecar.readBytes())
        }
    }
    @Test fun symlinkedControlDbRejectsEvidence() {
        World().use {
            val target=File(it.root,"real.db");target.writeBytes(ByteArray(32))
            java.nio.file.Files.createSymbolicLink(File(it.root,"campaign_control_v1.db").toPath(),target.toPath())
            assertEquals(RecoverySourceFailure.Kind.unsafePath, assertThrows(RecoverySourceFailure::class.java) { it.read() }.kind)
        }
    }
    @Test fun unknownControlFamilyNameIsUnreadable() {
        World().use {
            File(it.root,"campaign_control_custom.json").writeText("{}")
            assertEquals(TransferRead.UNREADABLE,it.read().nativeControlFamily)
        }
    }
    @Test fun symlinkedSequenceRejectsEvidence() {
        World().use {
            val dir=File(it.root,"community_attestation").also {d ->d.mkdirs()}
            val target=File(dir,"real");target.writeBytes("42".toByteArray())
            java.nio.file.Files.createSymbolicLink(File(dir,"sequence-abc").toPath(),target.toPath())
            assertEquals(RecoverySourceFailure.Kind.unsafePath, assertThrows(RecoverySourceFailure::class.java) { it.read() }.kind)
        }
    }
    @Test fun transferableDatabasesWorkDbDoesNotCount() {
        World().use {
            val dbDir=File(it.data,"databases").also {d ->d.mkdirs()}
            SQLiteDatabase.openOrCreateDatabase(File(dbDir,"androidx.work.workdb"),null).use {db ->
                db.execSQL("PRAGMA user_version=24")
                for(t in listOf("Dependency","WorkName","WorkProgress","Preference"))db.execSQL("CREATE TABLE $t(x TEXT)")
                db.execSQL("CREATE TABLE WorkSpec(worker_class_name TEXT)")
                db.execSQL("CREATE TABLE WorkTag(tag TEXT)")
                db.execSQL("CREATE TABLE SystemIdInfo(x TEXT)")
                db.execSQL("CREATE TABLE room_master_table(id INTEGER PRIMARY KEY,identity_hash TEXT)")
                db.execSQL("INSERT INTO room_master_table(id,identity_hash) VALUES(42,'08b926448d86528e697981ddd30459f7')")
                db.execSQL("INSERT INTO WorkTag(tag) VALUES('community-task:community-diagnostics-v1')")
            }
            assertEquals(TransferRead.ABSENT,it.read().nativeWorkState)
        }
    }
    @Test fun readerSurvivesOneEngineDetach() {
        TransferDecisive.reader=null
        fun messenger()=object:BinaryMessenger {
            override fun send(channel:String,message:ByteBuffer?) {}
            override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {}
            override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?) {}
        }
        val plugin1=CommunityAttestationPlugin();val plugin2=CommunityAttestationPlugin()
        try {
            plugin1.onAttachedToEngine(FakeBinding(app,messenger()))
            assertNotNull(TransferDecisive.reader)
            plugin2.onAttachedToEngine(FakeBinding(app,messenger()))
            plugin1.onDetachedFromEngine(FakeBinding(app,messenger()))
            assertNotNull("process lifetime: one engine detach must not clear the reader",TransferDecisive.reader)
            plugin2.onDetachedFromEngine(FakeBinding(app,messenger()))
            assertNotNull(TransferDecisive.reader)
        } finally {
            try {plugin1.onDetachedFromEngine(FakeBinding(app,messenger()))}catch(_:Exception){}
            try {plugin2.onDetachedFromEngine(FakeBinding(app,messenger()))}catch(_:Exception){}
            TransferDecisive.reader=null
        }
    }
    @Test fun zeroByteBaseWithWalRejectsTheFamily() {
        World().use {
            File(it.root,"campaign_control_v1.db").writeBytes(ByteArray(0))
            File(it.root,"campaign_control_v1.db-wal").writeBytes(ByteArray(64))
            assertEquals(RecoverySourceFailure.Kind.changedFamily, assertThrows(RecoverySourceFailure::class.java) { it.read() }.kind)
        }
    }
    @Test fun zeroByteBaseWithEmptyWalIsNeverBound() {
        World().use {
            File(it.root,"campaign_control_v1.db").writeBytes(ByteArray(0))
            File(it.root,"campaign_control_v1.db-wal").writeBytes(ByteArray(0))
            File(it.root,"campaign_control_v1.db-shm").writeBytes(ByteArray(0))
            assertEquals(TransferLedger.NEVER_BOUND,it.read().ledger)
        }
    }
    @Test fun zeroByteBaseWithJournalRejectsTheFamily() {
        World().use {
            File(it.root,"campaign_control_v1.db").writeBytes(ByteArray(0))
            File(it.root,"campaign_control_v1.db-journal").writeBytes(ByteArray(64))
            assertEquals(RecoverySourceFailure.Kind.changedFamily, assertThrows(RecoverySourceFailure::class.java) { it.read() }.kind)
        }
    }
    @Test fun installUninstallWiresReader() {        assertEquals(null,TransferDecisive.reader)
        TransferDecisiveEvidence.install()
        try {assertTrue(TransferDecisive.reader is TransferDecisiveEvidence)}
        finally {TransferDecisiveEvidence.uninstall()}
        assertEquals(null,TransferDecisive.reader)
    }
}
