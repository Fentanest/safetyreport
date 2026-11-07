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
    @Test fun corruptManifestNewOnlyOrOrphanWalNeverAuthorizesFreshDatabase() {
        val db = db(); File(db.path+"-wal").writeText("only wal")
        assertEquals("blocked_orphan_sidecars",DatabaseStartupRecovery.inspect(db).status)
        File(db.path+"-wal").delete()
        val plan = plan(db); File(plan.file.path+".new").writeText("half")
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
