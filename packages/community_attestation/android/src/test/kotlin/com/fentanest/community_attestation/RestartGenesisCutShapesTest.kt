package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** D274-R1-BLANKS C (v2): the shapes a genesis killed between its writes leaves on disk, measured on the actual
 * product genesis (`CampaignControl.get()` → `openOrCreateDatabase` → `CampaignLedger` init → pin), and whether
 * running the genesis again on each shape reaches the SAME end state as an uninterrupted genesis (schema, one control
 * row, initial values). A kill is the bytes on disk at that point: they are copied at the step and restored after the
 * process is gone (an in-process exception would roll back what a kill leaves behind). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class RestartGenesisCutShapesTest {
    private class Killed:RuntimeException()
    internal companion object {
        /** The pin's atomic write steps (staged under cacheDir, renamed into place). */
        val PIN_STEPS=linkedMapOf("pin_written" to "pin_written","pin_file_synced" to "pin_file_synced","pin_moved" to "pin_moved","pin_directory_synced" to "pin_directory_synced")
    }
    private val familyNames=listOf("campaign_control_v1.db","campaign_control_v1.db-wal","campaign_control_v1.db-shm","campaign_control_v1.db-journal")
    private fun snapshot(root:File,withPin:Boolean)=(familyNames+(if(withPin)listOf("native_origin_audit_v1.json") else emptyList()))
        .associateWith {File(root,it).takeIf {f ->f.exists()}?.readBytes()}
    private fun restore(root:File,shape:Map<String,ByteArray?>) {
        (familyNames+"native_origin_audit_v1.json").forEach {File(root,it).delete()}
        shape.forEach {(name,bytes) ->if(bytes!=null)File(root,name).writeBytes(bytes)}
    }
    /** Arms a kill at [point] of the actual genesis and returns the bytes on disk at that moment. */
    private fun killAt(w:RestartControlPortTest.World,point:String):Map<String,ByteArray?> {
        var shape:Map<String,ByteArray?>?=null
        fun kill(withPin:Boolean):Nothing {shape=snapshot(w.root,withPin);throw Killed()}
        when(point) {
            "after_open"->CampaignControl.afterOpenForTest={kill(false)}
            // The pin's atomic write (ControlRecoveryOriginAudit.store → writeAtomicFrom REPLACE): each of its steps.
            in PIN_STEPS.keys->ControlRecoveryIo.processCutForTest={if(it==PIN_STEPS.getValue(point))kill(true)}
            else->CampaignLedger.creationStepForTest={if(it==point)kill(false)}
        }
        try {runCatching {w.get()}}finally {CampaignControl.afterOpenForTest=null;CampaignLedger.creationStepForTest=null;ControlRecoveryIo.processCutForTest=null}
        w.restart()
        return shape ?: error("kill point $point not reached")
    }
    /** The end state an uninterrupted genesis leaves, without the per-run random identities. */
    private fun endState(file:File):JSONObject = SQLiteDatabase.openDatabase(file.path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
        val schema=db.rawQuery("SELECT type,name,sql FROM sqlite_master ORDER BY type,name",null).use {c ->buildList {while(c.moveToNext())add(listOf(c.getString(0),c.getString(1),c.getString(2)))}}
        val counts=CampaignLedger.tables.associateWith {t ->db.rawQuery("SELECT count(*) FROM $t",null).use {it.moveToFirst();it.getLong(0)}}
        val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
        body.remove("ledgerEpoch");body.remove("processEpoch")
        JSONObject().put("schema",schema.toString()).put("counts",JSONObject(counts as Map<*,*>)).put("control",JSONObject(body.toString()))
    }
    /** The same genesis the product runs, on a copy of the shape (the shape's own bytes are not touched). */
    private fun genesisOn(shape:Map<String,ByteArray?>):JSONObject {
        val dir=Files.createTempDirectory("r1-shape-").toFile()
        try {
            shape.forEach {(name,bytes) ->if(bytes!=null && name.startsWith("campaign_control"))File(dir,name).writeBytes(bytes)}
            val file=File(dir,"campaign_control_v1.db")
            SQLiteDatabase.openOrCreateDatabase(file.path,null,android.database.DatabaseErrorHandler { }).use {db ->CampaignLedger(db,uuid(),{1000L},{1000000L})}
            return endState(file)
        }finally {dir.deleteRecursively()}
    }
    private fun probe(w:RestartControlPortTest.World):String {
        val p=ControlRecoveryProbe(ControlRecoveryIo(w.app,w.root){}).inspect()
        return listOf(p.kind,p.emptyShape,p.readFailure?.wire,p.inventory.filter {it.present}.joinToString("+") {it.suffix.ifEmpty {"main"}+":"+it.size}).joinToString("/")
    }

    @Test fun everyKillPointOfTheGenesisLeavesAShapeWhoseRerunEqualsTheUninterruptedGenesis():Unit=RestartControlPortTest.World().use {w ->
        val reference=genesisOn(emptyMap())
        val points=listOf("after_open","synchronous")+CampaignLedger.tables.map {"table_$it"}+listOf("control_before_write","control_after_write","creation_committed")+PIN_STEPS.keys
        val report=StringBuilder()
        for(point in points) {
            w.deleteFamily();w.pin().delete()
            val shape=killAt(w,point)
            restore(w.root,shape)
            val seen=probe(w)
            // Only a shape without a committed genesis is "interrupted": from the commit on the family is HEALTHY and the
            // next open is an ordinary reopen (pin, then consumed), never a second genesis.
            val rerun=if(seen.startsWith("HEALTHY"))"not_a_genesis_shape" else runCatching {genesisOn(shape).toString()==reference.toString()}.getOrElse {"rerun_threw:${it.javaClass.simpleName}"}
            val status=runCatching {w.get();"opened"}.getOrElse {(it as? ControlError)?.code ?: it.javaClass.simpleName}
            w.restart()
            report.append("$point | probe=$seen | rerunEqualsUninterrupted=$rerun | get()=$status | pin=${shape["native_origin_audit_v1.json"]?.size}\n")
        }
        println("GENESIS_CUT_SHAPES\n$report")
        assertFalse(report.toString(),report.contains("rerunEqualsUninterrupted=false") || report.contains("rerun_threw"))
        // Pin atomic write: a kill at any of its steps leaves no pin or the complete pin, and the next open is never a
        // Fault (a torn in-place pin was a permanent Fault).
        assertFalse(report.toString(),report.lines().filter {it.startsWith("pin_")}.any {"get()=opened" !in it})
    }
    /** NOT cut: CONSTRUCTED shapes (no seam exists inside openOrCreateDatabase). SQLite creates the main file with
     * open(O_CREAT) and writes nothing until the first write: a kill there leaves a 0-byte main. Switching an empty
     * database to WAL writes page 1 (empty catalog) before Android's android_metadata transaction: a kill there leaves
     * a main with an empty catalog. Each is built directly and the genesis is run again on it. */
    @Test fun constructedPreCommitShapesRerunToTheUninterruptedGenesis():Unit=RestartControlPortTest.World().use {w ->
        val reference=genesisOn(emptyMap())
        val shapes=linkedMapOf<String,Map<String,ByteArray?>>()
        shapes["zero_bytes"]=mapOf("campaign_control_v1.db" to ByteArray(0))
        val empty=Files.createTempDirectory("r1-empty-").toFile()
        try {
            val f=File(empty,"campaign_control_v1.db")
            SQLiteDatabase.openDatabase(f.path,null,SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS or SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING).use {db ->
                db.rawQuery("PRAGMA journal_mode",null).use {it.moveToFirst();check(it.getString(0)=="wal")}
                db.rawQuery("PRAGMA user_version",null).use {it.moveToFirst()}
            }
            shapes["literal_catalog_tables_zero"]=familyNames.associateWith {n ->File(empty,n).takeIf {it.exists()}?.readBytes()}
        }finally {empty.deleteRecursively()}
        val report=StringBuilder()
        for((name,shape) in shapes) {
            w.deleteFamily();w.pin().delete();restore(w.root,shape)
            val seen=probe(w)
            val rerun=runCatching {genesisOn(shape).toString()==reference.toString()}.getOrElse {"rerun_threw:${it.javaClass.simpleName}"}
            report.append("$name(constructed) | probe=$seen | rerunEqualsUninterrupted=$rerun\n")
            assertTrue(report.toString(),seen.contains("/$name/"))
        }
        println("GENESIS_CONSTRUCTED_SHAPES\n$report")
        assertFalse(report.toString(),report.contains("=false") || report.contains("rerun_threw"))
    }

}
