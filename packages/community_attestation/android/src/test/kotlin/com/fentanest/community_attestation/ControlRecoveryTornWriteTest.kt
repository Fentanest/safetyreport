package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

/** D274 R1 step 3 (orchestrator item 1): every `writeSplitSynced` caller killed in the middle of its write. A kill is
 * the bytes on disk at that point, restored after the process is gone. Reports what the NEXT start answers. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryTornWriteTest {
    private class Killed:RuntimeException()
    private fun files(root:File)=root.listFiles()!!.filter {it.isFile && it.name!="campaign_owner.lock"}.associate {it.name to it.readBytes()}
    private fun restore(root:File,shape:Map<String,ByteArray>) {
        root.listFiles()!!.filter {it.isFile && it.name!="campaign_owner.lock"}.forEach {it.delete()}
        shape.forEach {(n,b) ->File(root,n).writeBytes(b)}
    }
    /** Kills at the n-th `journal_half_write` (the split point of every writeSplitSynced caller) inside [action]. */
    private fun killAtHalfWrite(w:RestartControlPortTest.World,n:Int,action:()->Unit):Map<String,ByteArray> {
        var seen=0;var shape:Map<String,ByteArray>?=null
        ControlRecoveryIo.processCutForTest={if(it=="journal_half_write" && ++seen==n){shape=files(w.root);throw Killed()}}
        try {runCatching {action()}}finally {ControlRecoveryIo.processCutForTest=null}
        w.restart();restore(w.root,shape ?: error("half write $n not reached"))
        return shape!!
    }
    private fun next(w:RestartControlPortTest.World):String {
        val status=runCatching {w.get();"opened"}.getOrElse {(it as? ControlError)?.code ?: it.javaClass.simpleName}
        w.restart()
        val seen=runCatching {w.observe().let {"${it.text("state")}/${it.optString("phase")}/${it.optString("reason")}"}}.getOrElse {"threw:"+((it as? ControlError)?.code ?: it.javaClass.simpleName)}
        w.restart()
        return "get()=$status observe=$seen"
    }
    @Test fun tornWritesOfEverySplitWriter():Unit=RestartControlPortTest.World().use {w ->
        val report=StringBuilder()
        // The pin no longer uses a split write (atomic, RestartGenesisCutShapesTest). The journal does: `.new` then rename.
        // 2. journal first commit (`.new`, no base yet) — observe plans
        fun clean()=w.root.listFiles()!!.filter {it.isFile}.forEach {it.delete()}
        clean();w.boundLedger();w.damageJson()
        killAtHalfWrite(w,1){w.observe()} // the journal's first `.new`
        report.append("journal first .new | files=${w.root.list()!!.filter {it.startsWith("campaign_control_recovery")}} | ${next(w)}\n")
        // 3. a later journal commit over a committed base (sourceVerified → awaiting_pending)
        clean();val d=w.boundLedger();w.damageJson()
        val session=NativeCompletionSession.engine();val seen=w.observe(session)
        val program=RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,d,null,null,null,null)
        killAtHalfWrite(w,1){CampaignControl.recover(w.app,session,obj("protocol" to 2,"action" to "sourceVerified","sessionId" to session.sessionId,
            "recoveryId" to seen.text("recoveryId"),"challenge" to seen.text("challenge"),"candidateEpoch" to seen.text("candidateEpoch"),"sourceCheckId" to seen.text("sourceCheckId"),
            "sourceRevision" to uuid(),"program" to program.json(),"sourceEvidence" to obj("kind" to "verified_control_only")))}
        report.append("journal later .new over base | files=${w.root.list()!!.filter {it.startsWith("campaign_control_recovery")}} | ${next(w)}\n")
        println("TORN_WRITES\n$report")
        // Measurement: what the next start answers after a torn `.new` (reported, see D274-R1-STEP).
        assertTrue(report.toString(),report.isNotEmpty())
    }
}
