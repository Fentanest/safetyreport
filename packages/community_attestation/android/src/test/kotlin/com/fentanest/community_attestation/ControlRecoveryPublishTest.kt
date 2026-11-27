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
import java.security.MessageDigest

/** D221 K1a §1.2-2: one cold observe archives the original family, builds the gated stage at OWNER's
 * fixed name, pins the publication authorization, publishes without clobbering, and re-enters the
 * same operation. Approval/source steps are K1b; normal admission stays closed here. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryPublishTest {
    private fun sha(f:File)=MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") {"%02x".format(it)}
    private fun stamp(f:File)=SQLiteDatabase.openDatabase(f.path,null,SQLiteDatabase.OPEN_READONLY).use {db ->db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}}
    @Test fun controlOnlyObservePublishesGatedCandidateAndReentersSameOperation():Unit=K1aWorld(withOwner=true).use {w ->
        val bound=w.ledger()!!;w.damageJson()
        val reply=w.observe(w.coordinator())
        assertEquals(listOf("recovering","awaiting_source","verified_control_only"),listOf(reply.text("state"),reply.text("phase"),reply.text("origin")))
        val plan=w.journal()!!
        assertEquals(RecoveryJournalPhase.AWAITING_SOURCE,plan.phase);assertEquals(2,plan.format)
        assertEquals(reply.text("recoveryId"),plan.recoveryId);assertEquals(reply.text("sourceCheckId"),plan.publication!!.sourceCheckId)
        for(part in plan.inventory) {
            val saved=File(w.root,"campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}")
            assertEquals(part.present,saved.exists());if(part.present)assertEquals(part.sha256,sha(saved))
            if(part.suffix.isNotEmpty())assertFalse(File(w.root,"campaign_control_v1.db${part.suffix}").exists())
        }
        val canonical=File(w.root,"campaign_control_v1.db")
        assertEquals(plan.publication!!.stageSha256,sha(canonical));assertFalse(File(w.root,ControlPublishNames.STAGE).exists())
        val row=stamp(canonical)
        assertEquals("awaiting_source",row.text("recoveryGatePhase"));assertEquals(plan.candidateEpoch,row.text("ledgerEpoch"));assertEquals(bound,row.text("boundDbUuid"))
        assertEquals(plan.recoveryId,row.getJSONObject("recoveryCandidate").text("recoveryId"))
        val published=JSONObject(File(w.root,ControlPublishNames.JOURNAL).readText())
        assertEquals("PUBLISHED",published.text("phase"));assertEquals(plan.archiveOperation,published.text("op"));assertEquals(plan.publication!!.entryEpoch,published.number("epoch"))
        assertEquals(plan.publication!!.sourceCheckId,published.getJSONObject("programRef").text("sourceCheckId"))
        // A new cold owner (process restart) re-enters the same operation; the pinned check stays.
        closeOwnerForTest(w.owner!!);w.owner=CampaignOwnerLock(File(w.root,"campaign_owner.lock")){java.nio.file.Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        val again=w.observe(w.coordinator())
        assertEquals(listOf("recovering","awaiting_source"),listOf(again.text("state"),again.text("phase")))
        assertEquals(plan.recoveryId,again.text("recoveryId"));assertNotEquals(plan.publication!!.sourceCheckId,again.text("sourceCheckId"))
        assertEquals(plan,w.journal())
    }
    @Test fun pageDamageTakesTheSameRecoveryPath():Unit=K1aWorld(withOwner=true).use {w ->
        w.ledger();w.damagePage()
        val reply=w.observe(w.coordinator())
        assertEquals(listOf("recovering","awaiting_source","verified_control_only"),listOf(reply.text("state"),reply.text("phase"),reply.text("origin")))
    }
    /** no_clobber_target_appears: after the pinned authorization a file shows up at the canonical name. */
    @Test fun appearingTargetIsNeverReplaced():Unit=K1aWorld(withOwner=true).use {w ->
        w.ledger();w.damageJson()
        val foreign="foreign bytes".toByteArray()
        ControlRecoveryIo.processCutForTest={if(it=="candidate_publication_pinned")File(w.root,"campaign_control_v1.db").writeBytes(foreign)}
        val reply=w.observe(w.coordinator())
        assertEquals(listOf("fault","canonical_invalid"),listOf(reply.text("state"),reply.text("reason")))
        assertArrayEquals(foreign,File(w.root,"campaign_control_v1.db").readBytes())
        val plan=w.journal()!!;assertEquals(RecoveryJournalPhase.CANDIDATE,plan.phase)
        assertTrue(File(w.root,ControlPublishNames.STAGE).exists()) // the complete stage stays for inspection
        for(part in plan.inventory.filter {it.present})assertEquals(part.sha256,sha(File(w.root,"campaign_control_v1.db${part.suffix}.corrupt.${plan.archiveOperation}")))
    }
    /** Publication lineage is classified history, never "unclassified native control file". */
    @Test fun publicationNamesAreClassifiedNativeLineage():Unit=K1aWorld(withOwner=true).use {w ->
        w.ledger();w.damageJson();w.observe(w.coordinator())
        val io=ControlRecoveryIo(w.app,w.root){w.owner!!.storageProof().check()}
        val audit=ControlRecoveryInventory(w.app,io,ControlRecoveryProbe(io).inspect()).capture().json().getJSONObject("sources")
        assertEquals("present",audit.getString("file.control_history"))
        assertEquals("present",audit.getString("native.creation"))
        assertEquals("absent",audit.getString("native.unclassified"))
    }
}
