package com.fentanest.community_attestation

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File

/** D221 K1a §1.1: the app's status-first entry. Damaged auxiliary rows or pages behind a readable
 * control row route to cold recovery (non-sticky BootstrapRequired) instead of an ordinary open
 * that would clear them; an unreadable control row stays a sticky Fault; a retained plan routes
 * before any read of the original family. Fails without the routing/probe/order repair. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryRoutingTest {
    private fun world()=K1aWorld(withOwner=false).also {ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)}
    private fun refused(w:K1aWorld)=assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code
    @Test fun jsonDamageStatusFirstRoutesWithoutOpeningOrClearing():Unit=world().use {w ->
        w.ledger();w.damageJson();val main=w.bytes("campaign_control_v1.db")
        assertEquals("BootstrapRequired",refused(w));assertEquals("BootstrapRequired",refused(w)) // not sticky
        assertEquals(main,w.bytes("campaign_control_v1.db"));assertNull(w.journal())
        android.database.sqlite.SQLiteDatabase.openDatabase(w.control.path,null,android.database.sqlite.SQLiteDatabase.OPEN_READONLY).use {db ->
            assertEquals(1L,db.rawQuery("SELECT count(*) FROM barrier WHERE body='{broken'",null).use {it.moveToFirst();it.getLong(0)}) // nothing cleared
        }
    }
    @Test fun pageDamageStatusFirstRoutesInsteadOfStickyFault():Unit=world().use {w ->
        w.ledger();w.damagePage();val main=w.bytes("campaign_control_v1.db")
        assertEquals("BootstrapRequired",refused(w));assertEquals("BootstrapRequired",refused(w))
        assertEquals(main,w.bytes("campaign_control_v1.db"));assertNull(w.journal())
    }
    @Test fun healthyBoundLedgerOpensOrdinarily():Unit=world().use {w ->
        w.ledger();assertNotNull(CampaignControl.get(w.app))
    }
    @Test fun unreadableControlRowStaysStickyFault():Unit=world().use {w ->
        w.ledger()
        android.database.sqlite.SQLiteDatabase.openDatabase(w.control.path,null,android.database.sqlite.SQLiteDatabase.OPEN_READWRITE).use {db ->
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();org.json.JSONObject(it.getString(0))}
            db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(body.put("resetState","unrecognized").toString()))
        }
        val main=w.bytes("campaign_control_v1.db")
        assertEquals("Fault",refused(w));assertEquals("Fault",refused(w));assertEquals(main,w.bytes("campaign_control_v1.db"))
    }
    /** A plan recorded at planned (killed before the move) must still match the original family in
     * the next process: get() routes before its read-only open would rewrite the WAL index (-shm). */
    @Test fun retainedPlanRoutesBeforeAnyReadOfTheOriginal():Unit=world().use {w ->
        w.ledger(wal=true);w.damageJson()
        val session=NativeCompletionSession.engine()
        ControlRecoveryIo.processCutForTest={if(it=="journal_after_rename")throw ProcessCut()}
        assertThrows(ProcessCut::class.java){CampaignControl.recover(w.app,session,obj("protocol" to 2,"action" to "observe"))}
        ControlRecoveryIo.processCutForTest=null
        val plan=w.journal()!!;assertEquals(RecoveryJournalPhase.PLANNED,plan.phase)
        val family=listOf("","-wal","-shm","-journal").associateWith {w.bytes("campaign_control_v1.db$it")}
        resetCampaignControlForTest() // the killed process is gone
        assertEquals("BootstrapRequired",refused(w))
        assertEquals(family,listOf("","-wal","-shm","-journal").associateWith {w.bytes("campaign_control_v1.db$it")})
        val resumed=CampaignControl.recover(w.app,NativeCompletionSession.engine(),obj("protocol" to 2,"action" to "observe"))
        assertEquals("recovering",resumed.text("state"));assertEquals("awaiting_source",resumed.text("phase"));assertEquals(plan.recoveryId,resumed.text("recoveryId"))
        session.serial.shutdownNow()
    }
    /** K2 case 57 finding: both entry points give the same verdict for a disputed quarantine directory, and neither
     * writes the original-intake pin there. */
    @Test fun invalidManifestIsTheSameFaultForStatusAndObserve():Unit=world().use {w ->
        w.ledger()
        java.io.File(w.root,"campaign_control_v1.db.quarantine-${uuid()}.manifest.json").writeText("{\"format\":1}")
        assertEquals("Fault",refused(w))
        resetCampaignControlForTest()
        val seen=CampaignControl.recover(w.app,NativeCompletionSession.engine(),obj("protocol" to 2,"action" to "observe"))
        assertEquals(listOf("fault","archive_mismatch"),listOf(seen.text("state"),seen.text("reason")))
        assertFalse(java.io.File(w.root,"native_origin_audit_v1.json").exists());assertNull(w.journal())
    }
    /** Probe work copies of a process that died mid-probe are removed by the next process's first owner, and do not
     * survive to accumulate. (Before the sweep nobody removed them.) */
    @Test fun deadProcessProbeCopiesAreRemovedByTheNextOwner():Unit=world().use {w ->
        w.ledger();w.damageJson()
        // What a probe killed after its copy step leaves (a halted process never runs the probe's finally; the
        // actual halt is covered by test_recovery_publish_process_cuts.py probe_after_copy).
        val stem="campaign_control_probe-${uuid()}.db"
        java.nio.file.Files.copy(w.control.toPath(),java.io.File(w.root,stem).toPath())
        java.io.File(w.root,"$stem-journal").writeBytes(ByteArray(0))
        val foreign=java.io.File(w.root,"campaign_control_probe-not-a-copy").also {it.writeText("x")}
        val copies={w.root.list()!!.filter {it.startsWith("campaign_control_probe-") && it!=foreign.name}}
        assertEquals(2,copies().size)
        assertEquals("BootstrapRequired",refused(w))
        assertEquals(emptyList<String>(),copies())
        assertTrue(foreign.exists()) // only exact probe-copy names are swept
    }
    private class ProcessCut:RuntimeException()
}
