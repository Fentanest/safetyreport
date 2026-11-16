package com.fentanest.community_attestation

import com.fentanest.app_file_storage.ControlBootstrapIo
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication

/** D221 K1b (ENGINE-ORPHAN §7, plan v2 §7.4): recovery-source owners per native-issued sourceCheckId, registered
 * with storage through the real CampaignControl.recover entry; a lost session hands the SAME recovery to the next
 * session only after its source leases drained, and the pinned publication check never changes. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class RecoverySourceGateRebindTest {
    private fun observe(w:K1aWorld,s:NativeCompletionSession)=CampaignControl.recover(w.app,s,obj("protocol" to 2,"action" to "observe"))
    private fun world(block:(K1aWorld)->Unit)=K1aWorld(withOwner=false).use {w ->
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName);w.ledger();w.damageJson();block(w)
    }
    @Test fun ownersAreIssuedPerCheckBoundToTheEngineAndSealedByTheStepResult()=world {w ->
        val a=NativeCompletionSession.engine();val first=observe(w,a)
        val gate=ControlBootstrapIo.recoverySourceGate!!
        val mine=Any();BootstrapIoGate.bindEngine(mine,a.engineId)
        val foreign=Any();BootstrapIoGate.bindEngine(foreign,uuid())
        val check=first.text("sourceCheckId")
        assertEquals("database_bootstrap_foreign",assertThrows(IllegalStateException::class.java){gate.admit(uuid(),"owner",uuid(),mine)}.message)
        assertEquals("database_bootstrap_foreign",assertThrows(IllegalStateException::class.java){gate.admit(check,"owner",uuid(),foreign)}.message)
        val lease=uuid();gate.admit(check,"owner",lease,mine)
        val verified=CampaignControl.recover(w.app,a,obj("protocol" to 2,"action" to "sourceVerified","sessionId" to a.sessionId,"recoveryId" to first.text("recoveryId"),"challenge" to first.text("challenge"),
            "candidateEpoch" to first.text("candidateEpoch"),"sourceCheckId" to check,"sourceRevision" to uuid(),
            "program" to RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,w.journal()!!.continuity!!.bound!!,null,null,null,null).json(),"sourceEvidence" to obj("kind" to "verified_control_only")))
        // The applied step sealed its own owner: no new lease for that id; the next issued id has its owner.
        assertEquals("database_bootstrap_sealed",assertThrows(IllegalStateException::class.java){gate.admit(check,"owner",uuid(),mine)}.message)
        gate.released(check,lease)
        gate.admit(verified.text("sourceCheckId"),"owner",uuid(),mine)
    }
    @Test fun lostSessionHandsTheSameRecoveryOverOnlyAfterItsLeasesDrained()=world {w ->
        val a=NativeCompletionSession.engine();val first=observe(w,a);val pinned=w.journal()!!.publication!!
        val gate=ControlBootstrapIo.recoverySourceGate!!
        val binding=Any();BootstrapIoGate.bindEngine(binding,a.engineId)
        val lease=uuid();gate.admit(first.text("sourceCheckId"),"owner",lease,binding)
        // A live other session does not take over the binding.
        val b=NativeCompletionSession.engine()
        assertEquals(first.text("sourceCheckId"),observe(w,b).text("sourceCheckId"))
        a.sealDetached() // the original engine is gone (production detach seal)
        assertEquals("CompletionPending",assertThrows(ControlError::class.java){observe(w,b)}.code) // its source I/O still runs
        assertEquals("database_bootstrap_sealed",assertThrows(IllegalStateException::class.java){gate.admit(first.text("sourceCheckId"),"owner",uuid(),binding)}.message)
        gate.released(first.text("sourceCheckId"),lease)
        val next=observe(w,b)
        assertEquals(listOf("recovering","awaiting_source"),listOf(next.text("state"),next.text("phase")))
        assertEquals(first.text("recoveryId"),next.text("recoveryId"));assertEquals(first.text("candidateEpoch"),next.text("candidateEpoch"))
        assertNotEquals(first.text("sourceCheckId"),next.text("sourceCheckId"));assertNotEquals(first.text("recoveryConsumerOwner"),next.text("recoveryConsumerOwner"))
        assertEquals(b.sessionId,next.getJSONObject("completionSession").text("sessionId"))
        assertEquals(pinned,w.journal()!!.publication) // the publication-authorizing check stays pinned
    }
}
