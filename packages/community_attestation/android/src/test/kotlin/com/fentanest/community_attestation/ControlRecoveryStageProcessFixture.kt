package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** Independent JVM, real SQLite commit/close/fsync and Runtime.halt. Never a source approval. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryStageProcessFixture {
    @Test fun actualUnpublishedStage() {
        org.junit.Assume.assumeNotNull(System.getProperty("recovery.stage.dir"))
        val directory=File(requireNotNull(System.getProperty("recovery.stage.dir"))).also {it.mkdirs()}
        val output=File(requireNotNull(System.getProperty("recovery.stage.output")))
        val cut=System.getProperty("recovery.stage.cut","")
        try {
            stageOrResume(directory,output,cut)
        }catch(error:Throwable) {
            // First on stderr, which the parent reads through a pipe into its own output: that still works when the
            // disk is full (CI once cut the child's log file at 4096 bytes). Then a copy next to the result file.
            val body=obj("class" to error.javaClass.name,"message" to error.message,"stack" to error.stackTraceToString()).toString()
            System.err.println("FIRST_ERROR $body");System.err.flush()
            try {
                java.io.FileOutputStream(File(output.path.removeSuffix(".json")+".error.json")).use {it.write(body.toByteArray());it.fd.sync()}
            }catch(writeError:Throwable) {error.addSuppressed(writeError)}
            throw error
        }
    }
    private fun stageOrResume(directory:File,output:File,cut:String) {
        val repo=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"test/native/android_campaign_host/host-inputs.json").isFile}
        CampaignHostArtifact.requireCurrent(repo,File(requireNotNull(System.getProperty("recovery.stage.artifact"))))
        installStorageHostIo()
        val app=object:ContextWrapper(RuntimeEnvironment.getApplication()) {override fun getApplicationContext():Context=this;override fun getNoBackupFilesDir()=directory}
        val owner=CampaignOwnerLock(File(directory,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        val io=ControlRecoveryIo(app,directory){owner.storageProof().check()};val journal=ControlRecoveryJournal(io)
        var plan=journal.read()
        if(plan==null) {
            check(cut.isNotEmpty())
            SQLiteDatabase.openOrCreateDatabase(io.file("campaign_control_v1.db"),null).use {db ->
                db.disableWriteAheadLogging();val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val a=ledger.v2.attach(uuid())
                try {
                    val boot=ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject());val d=uuid()
                    ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to d))
                    val driver=ledger.v2.nativeRequest(a,"enterOrCoalesceDriver",obj("dbUuid" to d)).text("handle")
                    ledger.v2.nativeRequest(a,"dbResetObserved",obj("handle" to driver,"observedDbUuid" to uuid()))
                    ledger.v2.nativeRequest(a,"end",obj("handle" to driver))
                    db.execSQL("INSERT INTO barrier(id,body) VALUES(?,?)",arrayOf(uuid(),"{broken_auxiliary"))
                }finally {a.completionSession.serial.shutdownNow()}
            }
            val probe=ControlRecoveryProbe(io).inspect();check(probe.kind==RecoveryProbeKind.CONTROL_ONLY)
            plan=RecoveryPlan.planned(probe.inventory,probe.continuity,RecoveryOrigin.CONTROL);journal.commit(plan)
            plan=ControlRecoveryArchive(app,owner,io,journal){null}.preserve(plan)
        }
        val original=plan;check(original.phase==RecoveryJournalPhase.ARCHIVED)
        fun record(result:JSONObject) {
            result.put("pid",File("/proc/self/stat").readText().substringBefore(' ').toLong()).put("javaTmpdir",System.getProperty("java.io.tmpdir")).put("recoveryId",original.recoveryId).put("candidateEpoch",original.candidateEpoch).put("archiveOperation",original.archiveOperation)
            java.io.FileOutputStream(output).use {it.write(result.toString().toByteArray());it.fd.sync()}
        }
        fun reached(point:String) {
            if(point==cut) {record(obj("cutReached" to point,"phase" to journal.read()!!.phase.wire));Runtime.getRuntime().halt(0)}
        }
        io.cutForTest={reached(it)};CampaignLedger.creationStepForTest={reached(it)}
        try {
            val artifact=ControlRecoveryCandidate(io,journal,uuid()).stage(original)
            check(cut.isEmpty()) {"actual stage cut not reached: $cut"}
            val second=ControlRecoveryCandidate(io,journal,uuid()).stage(original);check(artifact==second)
            var gate:String?=null;var epoch:String?=null;var rootCount:Long?=null
            SQLiteDatabase.openDatabase(io.file(original.stageBasename).path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
                val row=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
                gate=row.text("recoveryGatePhase");epoch=row.text("ledgerEpoch")
                rootCount=db.rawQuery("SELECT count(*) FROM request_stream",null).use {it.moveToFirst();it.getLong(0)}
                check(row.text("resetState")==original.continuity!!.resetState && row.optString("resetTargetUuid").takeIf {it.isNotEmpty()}==original.continuity!!.resetTarget)
            }
            check(!io.file("campaign_control_v1.db").exists());check(journal.read()==original)
            record(obj("stageSha256" to artifact.sha256,"stageBytes" to artifact.size,"normalGatePhase" to gate,"stageLedgerEpoch" to epoch,"rootCount" to rootCount))
        }finally {CampaignLedger.creationStepForTest=null;clearStorageHostIo()}
    }
}
