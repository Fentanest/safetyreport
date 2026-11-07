package com.fentanest.app_file_storage

import android.app.Application
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[24,28,29,33,35])
class QuarantineManifestTest {
    private fun db(): File = File(File(RuntimeEnvironment.getApplication().cacheDir,UUID.randomUUID().toString()).apply { mkdirs() },"campaign_control_v1.db")
    private fun plan(db:File): QuarantineManifest {
        return QuarantineManifest.capture(db,UUID.randomUUID().toString(),listOf("","-wal","-shm","-journal").map { File(db.path + it + ".corrupt." + UUID.randomUUID()) },{})
    }
    @Test fun schemaRecordsAbsentSidecarsAndDoesNotChangeLedgerBytes() {
        val db = db().apply { writeText("corrupt main") }; File(db.path+"-wal").writeText("committed wal")
        val plan = plan(db); plan.persist({},JvmStateIo())
        val decoded = QuarantineManifest.parse(db,plan.file.readText())
        assertEquals(listOf(true,true,false,false),decoded.entries.map { it.present })
        assertEquals("corrupt main",db.readText()); assertEquals("needs_recovery",DatabaseStartupRecovery.inspect(db).status)
    }
    @Test fun everyPartialMoveIsRecoverableButMissingBothDuplicateAndWrongHashBlock() {
        val db = db(); listOf("","-wal","-shm","-journal").forEach { File(db.path+it).writeText("old$it") }
        val plan = plan(db); plan.persist({},JvmStateIo())
        for (entry in plan.entries) {
            assertEquals("needs_recovery",DatabaseStartupRecovery.inspect(db).status)
            check(File(db.path+entry.suffix).renameTo(entry.destination))
            assertEquals("needs_recovery",DatabaseStartupRecovery.inspect(db).status) // moved before progress update
        }
        val first = plan.entries.first()
        File(db.path).writeBytes(first.destination.readBytes())
        assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
        File(db.path).delete(); first.destination.writeText("changed")
        assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
        first.destination.delete(); assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
    }
    @Test fun baseAndNewRecognizeCheckedManifestRecoveryInsteadOfPermanentBlock() {
        val db=db().apply { writeText("original main") };File(db.path+"-wal").writeText("original wal")
        val plan=plan(db);plan.persist({},JvmStateIo())
        File(plan.file.path+".new").writeText(JSONObject(plan.json()).put("phase","moving").toString())
        assertEquals("needs_manifest_recovery",DatabaseStartupRecovery.inspect(db).status)
        assertEquals("original main",db.readText())
    }
    @Test fun newOnlyWithIntactOriginalSetRecognizesPreparedRecovery() {
        val db=db().apply { writeText("original main") };File(db.path+"-wal").writeText("original wal")
        val plan=plan(db);File(plan.file.path+".new").writeText(plan.json())
        assertEquals("needs_manifest_recovery",DatabaseStartupRecovery.inspect(db).status)
        assertFalse(plan.file.exists());assertEquals("original main",db.readText())
    }
    @Test fun committedBaseCleansInterruptedNextWriteAndKeepsDataAndProgressRecoverable() {
        for(moved in listOf(false,true)) for(partial in listOf(false,true)) {
            val db=db().apply { writeText("original main") };File(db.path+"-wal").writeText("original wal")
            val plan=plan(db);plan.persist({},JvmStateIo());val committed=plan.file.readBytes()
            if(moved)check(db.renameTo(plan.entries.first().destination))
            val progress=plan.recordedMoves({})
            try { progress.persist({},JvmStateIo { if(it=="rename")throw java.io.IOException("crash before commit") });fail() }
            catch (_: java.io.IOException) {}
            if(partial)File(plan.file.path+".new").writeText("half JSON")
            assertEquals("needs_manifest_recovery",DatabaseStartupRecovery.inspect(db).status)
            var checks=0
            val recovered=DatabaseStartupRecovery.recover(db,{checks++},JvmStateIo())
            assertEquals("needs_recovery",recovered.status);assertTrue(checks>0)
            assertArrayEquals(committed,plan.file.readBytes());assertFalse(File(plan.file.path+".new").exists())
            assertEquals("original main",(if(moved)plan.entries.first().destination else db).readText())
            assertEquals("original wal",File(db.path+"-wal").readText())
            recovered.operations.single().recordedMoves({}).persist({},JvmStateIo())
            assertEquals("needs_recovery",DatabaseStartupRecovery.recover(db,{},JvmStateIo()).status)
        }
    }
    @Test fun validBakRestoresMetadataAndCleansNewBeforeJudgingTheFileSet() {
        for(hasBase in listOf(false,true)) {
            val db=db().apply { writeText("main") };val plan=plan(db)
            File(plan.file.path+".bak").writeText(plan.json());File(plan.file.path+".new").writeText("half")
            if(hasBase)plan.file.writeText("damaged newer base")
            assertEquals("needs_manifest_recovery",DatabaseStartupRecovery.inspect(db).status)
            assertEquals("needs_recovery",DatabaseStartupRecovery.recover(db,{},JvmStateIo()).status)
            assertEquals(plan.json(),plan.file.readText());assertFalse(File(plan.file.path+".bak").exists());assertFalse(File(plan.file.path+".new").exists())
            assertEquals("main",db.readText())
        }
    }
    @Test fun provenFirstPreparedNewCanRecoverThroughMovesAndArchiveWithoutLosingOriginals() {
        val db=db().apply { writeText("main") };File(db.path+"-wal").writeText("wal")
        val plan=plan(db)
        try { plan.persist({},JvmStateIo { if(it=="rename")throw java.io.IOException("first commit interrupted") });fail() }
        catch (_: java.io.IOException) {}
        assertFalse(plan.file.exists());assertTrue(File(plan.file.path+".new").exists())
        var active=DatabaseStartupRecovery.recover(db,{},JvmStateIo()).operations.single()
        assertEquals("prepared",active.phase);assertTrue(plan.file.exists());assertFalse(File(plan.file.path+".new").exists())
        for(entry in active.entries.filter { it.present }) {
            check(File(db.path+entry.suffix).renameTo(entry.destination))
            active=active.recordedMoves({});active.persist({},JvmStateIo())
        }
        active.archive({},JvmStateIo())
        assertEquals("clean_with_archive",DatabaseStartupRecovery.inspect(db).status)
        assertEquals("main",active.entries[0].destination.readText());assertEquals("wal",active.entries[1].destination.readText())
    }
    @Test fun damagedAmbiguousOrChangedNewOnlyEvidenceIsPreservedAndBlocked() {
        for(kind in listOf("changed","missing","duplicate","unexpected_sidecar","moving","bad_json","wrong_operation","bad_bak")) {
            val db=db().apply { writeText("main") };val plan=plan(db)
            val fresh=File(plan.file.path+".new").apply { writeText(plan.json()) }
            when(kind) {
                "changed" -> db.writeText("changed")
                "missing" -> db.delete()
                "duplicate" -> plan.entries[0].destination.writeText("main")
                "unexpected_sidecar" -> File(db.path+"-wal").writeText("new wal")
                "moving" -> fresh.writeText(JSONObject(plan.json()).put("phase","moving").toString())
                "bad_json" -> fresh.writeText("half")
                "wrong_operation" -> fresh.writeText(JSONObject(plan.json()).put("operation_id",UUID.randomUUID().toString()).toString())
                "bad_bak" -> { plan.file.writeText(plan.json());File(plan.file.path+".bak").writeText("damaged") }
            }
            val before=db.parentFile!!.listFiles()!!.associate { it.name to it.readBytes().toList() }
            assertEquals(kind,"blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
            try { DatabaseStartupRecovery.recover(db,{},JvmStateIo());fail(kind) } catch (_: Exception) {}
            assertEquals(kind,before,db.parentFile!!.listFiles()!!.associate { it.name to it.readBytes().toList() })
        }
    }
    @Test fun invalidProofAndRecoveryIoFailureCannotBecomeSuccessfulOrChangeOriginalData() {
        for(point in listOf("proof","read_sync","rename","directory_sync")) {
            val db=db().apply { writeText("main") };val plan=plan(db);File(plan.file.path+".new").writeText(plan.json())
            try {
                DatabaseStartupRecovery.recover(db,{if(point=="proof")throw IllegalStateException("not owner")},
                    JvmStateIo { if(it==point)throw java.io.IOException(point) })
                fail(point)
            } catch (_: Exception) {}
            assertEquals("main",db.readText())
            assertTrue(plan.file.exists() || File(plan.file.path+".new").exists())
            assertEquals("needs_recovery",DatabaseStartupRecovery.recover(db,{},JvmStateIo()).status)
        }
    }
    @Test fun malformedManifestUnprovenNewOnlyOrOrphanWalPreserveAndBlock() {
        val db = db(); File(db.path+"-wal").writeText("only wal")
        assertEquals("blocked_orphan_sidecars",DatabaseStartupRecovery.inspect(db).status)
        File(db.path+"-wal").delete()
        val plan = plan(db); File(plan.file.path+".new").writeText("half")
        assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
        File(plan.file.path+".new").writeText(plan.json()) // valid JSON but no original hashes to prove
        assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
        File(plan.file.path+".new").delete(); plan.file.writeText("bad")
        assertEquals("blocked_manifest",DatabaseStartupRecovery.inspect(db).status)
    }
    @Test fun completeMustArchiveBeforeAnyNewDatabaseOpenAndArchivePreservesOldSet() {
        val db=db().apply { writeText("old ledger") }; val plan=plan(db);plan.persist({},JvmStateIo())
        check(db.renameTo(plan.entries.first().destination))
        val completed=plan.recordedMoves({});completed.persist({},JvmStateIo())
        assertEquals("needs_recovery",DatabaseStartupRecovery.inspect(db).status)
        completed.archive({},JvmStateIo())
        assertEquals("clean_with_archive",DatabaseStartupRecovery.inspect(db).status)
        db.writeText("new ledger identity")
        assertEquals("clean_with_archive",DatabaseStartupRecovery.inspect(db).status)
        assertEquals("old ledger",plan.entries.first().destination.readText())
    }
    @Test fun schemaRejectsPathEscapeTypesUnknownFieldsAndInvalidCompletion() {
        val db = db().apply { writeText("main") }; val plan = plan(db)
        for (mutation in listOf<(JSONObject)->Unit>(
            { it.put("format_version",2) }, { it.put("extra",true) },
            { it.getJSONArray("files").getJSONObject(0).put("destination","/tmp/escape.corrupt."+UUID.randomUUID()) },
            { it.getJSONArray("files").getJSONObject(0).put("was_present","true") },
            { it.put("phase","complete") }
        )) {
            val json = JSONObject(plan.json()); mutation(json)
            try { QuarantineManifest.parse(db,json.toString()); fail() } catch (_: IllegalArgumentException) {}
        }
    }
}
