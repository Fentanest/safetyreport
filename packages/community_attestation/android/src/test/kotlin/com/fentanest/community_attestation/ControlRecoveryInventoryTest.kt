package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files
import java.security.KeyStore
import java.security.cert.CertificateFactory

/** Catalog fixtures seed REAL native artifacts; no status or expected-value input enters capture(). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryInventoryTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-intake-artifacts-").toFile();private val prefix=uuid()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getApplicationInfo() =
                android.content.pm.ApplicationInfo(base.applicationInfo).apply { dataDir = root.path }
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name: String, mode: Int) =
                if (name == "community_native_work") nativeWorkPrefsAt(base, root)
                else base.getSharedPreferences("$prefix-$name", mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo;val runtime:AttestationRuntime
        val keys=KeyStore.getInstance("JKS").apply {load(null,null)}
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(app,root){owner.storageProof().check()};File(root,"campaign_control_v1.db").writeText("")
            runtime=AttestationRuntime.get(app);runtime.inspectionKeyStoreForTest={keys}
        }
        fun capture(fail:String?=null):NativeRecoveryAudit {
            val probe=ControlRecoveryProbe(io).inspect();return ControlRecoveryInventory(app,io,probe).also {it.failReaderForTest=fail}.capture()
        }
        fun plan()=RecoveryPlan.planned(io.inventory(),null,RecoveryOrigin.NONE)
        override fun close(){runtime.inspectionKeyStoreForTest=null;(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}
    }
    private fun sources(a:NativeRecoveryAudit)=a.json().getJSONObject("sources")
    @Test fun completeEmptyOriginalNamespaceIsAbsentButMissingOrFailedReaderCannotApproveAnIntake():Unit=World().use {w ->
        val audit=w.capture();val values=sources(audit)
        assertEquals(12,values.length());values.keys().forEach {assertEquals(it,"absent",values.text(it))}
        audit.intake().getJSONObject("reads").keys().forEach {key ->assertEquals("absent",audit.intake().getJSONObject("reads").text(key))}
        for(id in values.keys().asSequence().toList()) {
            val failed=w.capture(id);assertEquals(id,"unreadable",sources(failed).text(id));assertTrue(failed.intake().getJSONObject("reads").keys().asSequence().any {failed.intake().getJSONObject("reads").text(it)!="absent"})
        }
        val changed=JSONObject(audit.encoded).put("catalogSha256","a".repeat(64));assertThrows(Exception::class.java){NativeRecoveryAudit(changed.toString()).intake()}
        val previous = JSONObject(audit.encoded).put(
            "catalogSha256", "a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1",
        )
        assertEquals(audit.intake().toString(), NativeRecoveryAudit(previous.toString()).intake().toString())
    }
    @Test fun individualNativeArtifactsAreActuallyReadAcrossEveryCatalogedSource() {
        val ids=listOf("file.control_history","native.creation","native.activation","native.attestation_key","native.sequence_inventory","native.issuance_probe","native.shared_work","native.shared_worklogs","native.current_generation","native.control_valid_row","native.original_control_rows","native.unclassified")
        for(id in ids)World().use {w ->
            when(id) {
                "file.control_history"->{
                    val q=NativeStorage.quarantineFiles(w.app,File(w.root,"campaign_control_v1.db").path);val op=uuid()
                    val plan=q.captureForOwner(op,listOf("","-wal","-shm","-journal").map {File(w.root,"campaign_control_v1.db$it.corrupt.$op")},w.owner.storageProof())
                    q.persistForOwner(plan,w.owner.storageProof())
                }
                "native.creation","native.current_generation"->ControlRecoveryJournal(w.io).commit(w.plan())
                "native.activation"->{
                    SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->db.disableWriteAheadLogging();val l=CampaignLedger(db,uuid(),{1000L},{1000L});val c=l.v2Read("control","1")!!.put("recoveryApproval",obj("recoveryId" to uuid(),"approvalNonce" to uuid(),"verifiedRevision" to uuid(),"candidateEpoch" to uuid()));db.execSQL("UPDATE control SET body=?",arrayOf(c.toString()))}
                }
                "native.attestation_key"->{val cert=javaClass.classLoader!!.getResourceAsStream("recovery-ec-cert.pem")!!.use {CertificateFactory.getInstance("X.509").generateCertificate(it)};w.keys.setCertificateEntry("community_attestation_ec_v1",cert)}
                "native.sequence_inventory"->assertEquals(1L,w.runtime.nextSequence("b".repeat(64)))
                "native.issuance_probe"->File(w.app.filesDir,"attestation_spike.config.json").writeText("{\"fixture\":true}")
                "native.shared_work"->CommunityBackgroundWorker.record(w.app,CommunityBackgroundWorker.DIAGNOSTICS_TASK,uuid(),"executed")
                "native.shared_worklogs"->{
                    val codes=JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
                    val store=NativeWorkLogStore(File(w.root,"work_logs"),codes,installId=uuid(),context=w.app)
                    store.begin("unbound","unbound",null,"upload","upload","1.0.0","actual-producer")
                }
                "native.control_valid_row","native.original_control_rows"->{
                    SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->db.disableWriteAheadLogging();val l=CampaignLedger(db,uuid(),{1000L},{1000L});if(id=="native.original_control_rows")l.v2.attach(uuid())}
                }
                else->File(w.root,"campaign_control_future_unknown.state").writeText("unknown")
            }
            val before=w.io.inventory();val audit=w.capture();val observed=sources(audit).text(id)
            assertEquals(id,if(id=="native.unclassified")"malformed" else "present",observed)
            assertEquals(before,w.io.inventory())
            val failure=w.capture(id);assertEquals(id,"unreadable",sources(failure).text(id))
        }
    }
    @Test fun actualRoomWorkDatabaseWithoutPreferenceRowsStillRevealsSharedRegistrations()=World().use {w ->
        w.app.getDatabasePath("androidx.work.workdb").parentFile!!.mkdirs()
        val database=androidx.room.Room.databaseBuilder(w.app,androidx.work.impl.WorkDatabase::class.java,"androidx.work.workdb").allowMainThreadQueries().build()
        val id=uuid()
        try {
            database.workSpecDao().insertWorkSpec(androidx.work.impl.model.WorkSpec(id,"com.fentanest.community_attestation.CommunityBackgroundWorker"))
            database.workTagDao().insert(androidx.work.impl.model.WorkTag("community-task:community-upload-wake-v3",id))
        }finally {database.close()}
        assertEquals("present",sources(w.capture()).text("native.shared_work"))
        SQLiteDatabase.openOrCreateDatabase(w.app.getDatabasePath("androidx.work.workdb"),null).use {it.execSQL("PRAGMA user_version=999")}
        assertEquals("malformed",sources(w.capture()).text("native.shared_work"))
    }
    @Test fun genericPersonalBootstrapAndSyncLogsRemainNeutralWithoutLoadingOrRepairingThem()=World().use {w ->
        val codes=JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use {it.readText()})
        val log=NativeWorkLogStore(File(w.root,"work_logs"),codes,installId=uuid(),context=w.app)
        val a=log.begin("unbound","unbound",null,"bootstrap","bootstrap","1.0.0","personal-main");log.finish(a["execution_id"] as String,"completed",obj("succeeded" to 1))
        val b=log.begin("unbound","unbound",null,"sync","prepare_raw","1.0.0","personal-sync");log.finish(b["execution_id"] as String,"completed",obj("succeeded" to 1))
        fun snapshot()=File(w.root,"work_logs").listFiles()!!.associate {it.name to it.readBytes().toList()}
        val before=snapshot();assertEquals("absent",sources(w.capture()).text("native.shared_worklogs"));assertEquals(before,snapshot())
        File(w.root,"work_logs/2026-01-01.jsonl").writeText("{\"row\":{\"category\":\"sync\",\"stage\":\"bootstrap\"}}\n")
        assertEquals("malformed",sources(w.capture()).text("native.shared_worklogs"))
    }
    @Test fun producerGapsArePositiveWithoutOverwritingTheOrdinaryAudit() = World().use { w ->
        val root = File(w.root, "work_logs").apply { mkdir() }
        val stream = uuid()
        val state = obj(
            "format_version" to 2,
            "install_id" to uuid(),
            "store_generation" to uuid(),
            "execution_high_water" to 0,
            "active" to obj(),
            "current" to obj(),
            "streams" to obj(stream to obj(
                "owner" to "unbound", "ack_seq" to 1, "last_seq" to 4,
                "gaps" to org.json.JSONArray(listOf(
                    obj("from_seq" to 2, "to_seq" to 2, "reason" to "retention"),
                    obj("from_seq" to 3, "to_seq" to 3, "reason" to "oversize"),
                    obj("from_seq" to 4, "to_seq" to 4, "reason" to "schema_invalid"),
                )),
            )),
        )
        val file = File(root, "state.json").apply { writeText(state.toString()) }
        fun capture() = ControlRecoveryInventory(w.app, w.io, ControlRecoveryProbe(w.io).inspect())
            .captureWithProducerReads()

        val (audit, producer) = capture()
        assertEquals("malformed", sources(audit).text("native.shared_worklogs"))
        assertEquals(NativeHistoryRead.PRESENT, producer)
        assertEquals(state.toString(), file.readText())

        val streamState = state.getJSONObject("streams").getJSONObject(stream)
        val probe = obj("batch_id" to uuid(), "expected_ack_seq" to 1, "max_seq" to 4)
        streamState.put("owner", uuid()).put("probe", probe)
        file.writeText(state.toString())
        assertEquals(NativeHistoryRead.PRESENT, capture().second)
        probe.put("max_seq", 5)
        file.writeText(state.toString())
        assertEquals(NativeHistoryRead.MALFORMED, capture().second)
        streamState.remove("probe")

        val gaps = streamState.getJSONArray("gaps")
        gaps.getJSONObject(1).put("from_seq", 2)
        file.writeText(state.toString())
        assertEquals(NativeHistoryRead.MALFORMED, capture().second)
        gaps.getJSONObject(1).put("from_seq", 3).put("reason", "unknown")
        file.writeText(state.toString())
        assertEquals(NativeHistoryRead.MALFORMED, capture().second)
        gaps.getJSONObject(1).put("reason", "oversize")
        gaps.remove(1)
        file.writeText(state.toString())
        assertEquals(NativeHistoryRead.MALFORMED, capture().second)
    }

    @Test fun cleanupReceiptsKeepOrdinaryAndProducerVerdictsAcrossStateCandidates() = World().use { w ->
        val root = File(w.root, "work_logs")
        val file = File(root, "state.json")
        val codes = JSONObject(w.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
        val originalTime = 1795410000000L
        var time = originalTime
        val log = NativeWorkLogStore(root, codes, { time }, context = w.app)
        val run = log.begin(null, "unbound", null, "rating", "upload", "2.7.12")
        log.finish(run["execution_id"] as String, "completed", obj("succeeded" to 1))
        time += java.util.concurrent.TimeUnit.DAYS.toMillis(14)
        log.metadata(uuid())
        val current = file.readText()
        val old = JSONObject(current).apply { remove("cleanup_provenance") }.toString()

        fun capture(expected: NativeHistoryRead): String {
            val inventory = ControlRecoveryInventory(w.app, w.io, ControlRecoveryProbe(w.io).inspect())
            val (audit, producer) = inventory.captureWithProducerReads()
            val d370 = inventory.captureForD370(ignoreOwnJournal = false)
            assertEquals("malformed", sources(audit).text("native.shared_worklogs"))
            assertEquals(audit, d370.ordinary)
            assertEquals(expected, producer)
            assertEquals(expected, d370.producerWorkLogs)
            return d370.snapshotSha256
        }

        file.writeText(old)
        val originalDigest = capture(NativeHistoryRead.PRESENT)
        file.writeText(current)
        assertNotEquals(originalDigest, capture(NativeHistoryRead.PRESENT))
        val corruptions: List<(JSONObject, JSONObject) -> Unit> = listOf(
            { _, receipt -> receipt.put("personal_only", true) },
            { _, receipt -> receipt.put("store_generation", uuid()) },
            { _, receipt -> receipt.getJSONArray("streams").getJSONObject(0).getJSONArray("ranges")
                .getJSONObject(0).getJSONArray("tuples").getJSONObject(0).put("category", "*") },
            { _, receipt -> receipt.getJSONArray("streams").getJSONObject(0).getJSONArray("ranges")
                .getJSONObject(0).getJSONArray("tuples").getJSONObject(0).put("result_code", "anything") },
            { _, receipt -> receipt.getJSONArray("streams").getJSONObject(0).getJSONArray("ranges")
                .getJSONObject(0).put("from_seq", 99) },
            { state, receipt -> state.getJSONArray("cleanup_provenance").put(receipt) },
            { state, receipt ->
                // Two well-formed, nonoverlapping claims of one source file conflict.
                val second = JSONObject(receipt.toString())
                val left = receipt.getJSONArray("streams").getJSONObject(0).getJSONArray("ranges").getJSONObject(0)
                val right = second.getJSONArray("streams").getJSONObject(0).getJSONArray("ranges").getJSONObject(0)
                left.put("to_seq", 1).put("count", 1).getJSONArray("tuples").remove(1)
                right.put("from_seq", 2).put("count", 1).getJSONArray("tuples").remove(0)
                state.getJSONArray("cleanup_provenance").put(second)
            },
            { state, _ -> state.put("pending_cleanup", JSONObject()) },
            { state, _ -> state.put("unknown", true) },
        )
        for (name in listOf("state.json", "state.json.bak", "state.json.new")) {
            val candidate = File(root, name)
            file.writeText(old)
            candidate.writeText(current)
            capture(NativeHistoryRead.PRESENT)
            for (corrupt in corruptions) {
                val state = JSONObject(current)
                corrupt(state, state.getJSONArray("cleanup_provenance").getJSONObject(0))
                candidate.writeText(state.toString())
                capture(NativeHistoryRead.MALFORMED)
            }
            candidate.writeText(current.replaceFirst("\"schema_version\":1", "\"schema_version\":1,\"schema_version\":1"))
            capture(NativeHistoryRead.MALFORMED)
            candidate.writeBytes(current.toByteArray() + 0xc3.toByte())
            capture(NativeHistoryRead.MALFORMED)
            assertTrue(candidate.delete())
        }
    }

    @Test fun transferQuarantineNamespaceIsKnownItem()=World().use {w ->
        File(w.root,"transfer-quarantine").mkdir()
        assertEquals("absent",sources(w.capture()).text("native.unclassified"))
    }
    @Test fun transferQuarantineFileIsUnclassified()=World().use {w ->
        File(w.root,"transfer-quarantine").writeText("not a namespace")
        assertEquals("malformed",sources(w.capture()).text("native.unclassified"))
    }
    @Test fun transferQuarantineSymlinkIsUnclassified()=World().use {w ->
        val target=File(w.root,"realdir").also {it.mkdir()}
        java.nio.file.Files.createSymbolicLink(File(w.root,"transfer-quarantine").toPath(),target.toPath())
        assertEquals("malformed",sources(w.capture()).text("native.unclassified"))
    }
}
