package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class ControlRecoveryModelsTest {
    private fun asset(name:String):JSONObject {
        val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2").isDirectory}
        return JSONObject(File(root,"contracts/campaign-control-v2/$name").readText())
    }
    @Test fun selectedProfilesRequireTheExactFrozenPairInBothAssets() {
        val s=asset("schema.json");val g=asset("golden-transitions.json")
        assertEquals(ControlRecoveryProfile.frozen,ControlRecoveryProfile.selected(s,g))
        for(change in listOf("missing","unselected","wrong","mismatch")) {
            val bad=JSONObject(s.toString());val d=bad.getJSONObject("x-policyDecisions").getJSONObject("legacyUnprovenEmpty")
            when(change){"missing"->d.remove("selected");"unselected"->d.put("status","PENDING");"wrong"->d.put("selected","reject_unknown");else->g.getJSONObject("policyDecisions").getJSONObject("legacyUnprovenEmpty").put("selected","reject_unknown")}
            assertThrows(ControlError::class.java){ControlRecoveryProfile.selected(bad,g)}
        }
    }
    @Test fun replyUsesOriginalMemorySessionAndStrictFrozenShapesWithoutOpeningAnyLedger() {
        val session=NativeCompletionSession.engine();val idle=ControlRecoveryReply.idle(session).json()
        assertEquals("idle",idle.text("state"));assertEquals(canonical(session.describe()),canonical(idle.getJSONObject("completionSession")))
        val pending=ControlRecoveryReply(session.describe(),RecoveryState.RECOVERING,RecoveryPhase.AWAITING_SOURCE,RecoveryReason.NONE,uuid(),uuid(),uuid(),uuid(),uuid(),RecoveryOrigin.NONE).json()
        assertTrue(controlV2Matches(controlV2Schemas.getJSONObject("recoveryReply"),pending));assertNull(session.boundLedger)
        assertEquals("fault",ControlRecoveryReply.fault(session,RecoveryReason.UNKNOWN_METADATA).json().text("state"))
        assertThrows(IllegalStateException::class.java){ControlRecoveryReply(session.describe(),RecoveryState.RECOVERED,RecoveryPhase.APPROVED,RecoveryReason.NONE).json()}
    }
    @Test fun programAndRequestRejectBroaderCallerProofAndPreserveTargetBinding() {
        val program=RecoveryProgram(RecoveryProgramKind.DB_RESET,uuid(),"original-operation","a".repeat(64),null,uuid())
        assertEquals(program,RecoveryProgram.parse(program.json()))
        val request=obj("protocol" to 2,"action" to "sourceVerified","sessionId" to uuid(),"recoveryId" to uuid(),"candidateEpoch" to uuid(),"challenge" to uuid(),"sourceCheckId" to uuid(),"sourceRevision" to uuid(),"program" to program.json(),"sourceEvidence" to obj("kind" to "verified_control_only"))
        assertEquals(RecoveryAction.SOURCE_VERIFIED,ControlRecoveryRequest.parse(request).action)
        assertThrows(ControlError::class.java){ControlRecoveryRequest.parse(JSONObject(request.toString()).put("verified",true))}
        assertThrows(ControlError::class.java){RecoveryProgram.parse(program.json().put("targetDbUuid",JSONObject.NULL))}
    }
    @Test fun journalPlanIsBoundedAndHasFixedNativeStageEpochAndInventoryWithoutAProofDefault() {
        val plan=RecoveryPlan.planned(RecoveryFamilyPart.SUFFIXES.map {RecoveryFamilyPart(it,false,null,null)},null,RecoveryOrigin.NONE)
        assertEquals(plan,RecoveryPlan.parse(JSONObject(plan.json().toString())))
        assertTrue(plan.json().toString().toByteArray().size<16384)
        assertThrows(IllegalArgumentException::class.java){plan.copy(stageBasename="../other.db")}
        assertThrows(IllegalArgumentException::class.java){plan.copy(phase=RecoveryJournalPhase.APPROVED)}
        assertThrows(IllegalArgumentException::class.java){RecoveryPlan.parse(plan.json().put("checked",true))}
    }
}
