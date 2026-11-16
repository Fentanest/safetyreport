package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

/** D221 plan v2 §7.1: RecoveryPlan format 2 (OWNER stage name, pinned publication, control program),
 * format 1 still readable, pinned values immutable, one-time format-1 control plan continuation. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryPlanFormatTest {
    private val absent=RecoveryFamilyPart.SUFFIXES.map {RecoveryFamilyPart(it,false,null,null)}
    private val facts=RecoveryContinuity(2,uuid(),uuid(),"Ready",null)
    private fun hex()=digest(uuid())
    @Test fun formatOneStaysReadableAndUnchanged() {
        val v2=RecoveryPlan.planned(absent,null,RecoveryOrigin.NONE)
        val v1=RecoveryPlan(v2.recoveryId,v2.candidateEpoch,"campaign_control_v1.db.stage-${v2.recoveryId}",v2.archiveOperation,absent,null,RecoveryOrigin.NONE,format=1)
        val wire=v1.json();assertFalse(wire.has("publication"));assertFalse(wire.has("controlProgram"));assertEquals(1L,wire.number("format"))
        assertEquals(v1,RecoveryPlan.parse(JSONObject(wire.toString())))
        assertThrows(IllegalArgumentException::class.java){RecoveryPlan.parse(JSONObject(wire.toString()).put("publication",JSONObject.NULL))}
        assertThrows(IllegalArgumentException::class.java){v1.copy(stageBasename=RecoveryPlan.PUBLISH_STAGE)}
    }
    @Test fun formatTwoUsesOwnerStageAndPinsPublication() {
        val p=RecoveryPlan.planned(absent,facts,RecoveryOrigin.CONTROL)
        assertEquals(2,p.format);assertEquals("campaign_control_v1.db.publish-stage",p.stageBasename)
        val hash=hex();val pinned=p.copy(phase=RecoveryJournalPhase.CANDIDATE,candidateHash=hash,publication=RecoveryPublication(uuid(),1,hash),
            controlProgram=canonical(RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,facts.bound!!,null,null,null,null).json()))
        assertEquals(pinned,RecoveryPlan.parse(JSONObject(pinned.json().toString())))
        assertThrows(IllegalArgumentException::class.java){p.copy(phase=RecoveryJournalPhase.CANDIDATE)} // never published without the pinned authorization
        assertThrows(IllegalArgumentException::class.java){p.copy(candidateHash=hash,publication=RecoveryPublication(uuid(),1,hex()))} // pin hash = candidate hash
        assertThrows(IllegalArgumentException::class.java){p.copy(stageBasename="campaign_control_v1.db.stage-${p.recoveryId}")}
        assertThrows(IllegalArgumentException::class.java){RecoveryPublication(uuid(),0,hash)}
        assertThrows(IllegalArgumentException::class.java){RecoveryPlan.planned(absent,null,RecoveryOrigin.NONE).copy(candidateHash=hash,publication=RecoveryPublication(uuid(),1,hash))} // control-only only
    }
    @Test fun pinnedPublicationNeverChangesInTheJournal():Unit=K1aWorld(withOwner=true).use {w ->
        val io=ControlRecoveryIo(w.app,w.root){w.owner!!.storageProof().check()};val journal=ControlRecoveryJournal(io)
        val p=RecoveryPlan.planned(absent,facts,RecoveryOrigin.CONTROL);journal.commit(p)
        val archived=p.copy(phase=RecoveryJournalPhase.ARCHIVED);journal.commit(archived)
        val hash=hex();val pinned=archived.copy(phase=RecoveryJournalPhase.CANDIDATE,candidateHash=hash,publication=RecoveryPublication(uuid(),3,hash));journal.commit(pinned)
        val other=hex()
        assertEquals("Fault",assertThrows(ControlError::class.java){journal.commit(pinned.copy(candidateHash=other,publication=RecoveryPublication(uuid(),3,other)))}.code)
        assertEquals("Fault",assertThrows(ControlError::class.java){journal.commit(pinned.copy(publication=pinned.publication!!.copy(entryEpoch=4)))}.code)
        journal.commit(pinned.copy(phase=RecoveryJournalPhase.AWAITING_SOURCE));assertEquals(pinned.publication,journal.read()!!.publication)
    }
    @Test fun formatOneControlPlanContinuesAsTheSameOperation():Unit=K1aWorld(withOwner=true).use {w ->
        val io=ControlRecoveryIo(w.app,w.root){w.owner!!.storageProof().check()};val journal=ControlRecoveryJournal(io)
        val id=uuid();val v1=RecoveryPlan(id,uuid(),"campaign_control_v1.db.stage-$id",uuid(),absent,facts,RecoveryOrigin.CONTROL,format=1)
        journal.commit(v1)
        // A crash inside the migration leaves the format-2 form in .new: the format-1 base stays authoritative.
        val upgraded=v1.copy(format=2,stageBasename=RecoveryPlan.PUBLISH_STAGE)
        File(w.root,"campaign_control_recovery_v1.json.new").writeText(upgraded.json().toString())
        assertEquals(v1,journal.read())
        assertEquals(upgraded,journal.migrateControlPlanToFormat2(v1));assertEquals(upgraded,journal.read())
        // Anything already moved/staged is not a resumable format-1 plan.
        val id2=uuid();val staged=RecoveryPlan(id2,uuid(),"campaign_control_v1.db.stage-$id2",uuid(),absent,facts,RecoveryOrigin.CONTROL,format=1)
        File(w.root,"campaign_control_recovery_v1.json").delete();journal.commit(staged);File(w.root,staged.stageBasename).writeText("x")
        assertEquals("Fault",assertThrows(ControlError::class.java){journal.migrateControlPlanToFormat2(staged)}.code)
    }
}
