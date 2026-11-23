package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class ControlRecoveryEvidenceTest {
    private fun evidence(recovery:String,epoch:String,version:Int=1,presentKey:String?=null):JSONObject {
        val schema=controlV2Schemas.getJSONObject("intakeReadSet")
        val reads=obj();schema.getJSONObject("properties").getJSONObject("reads").getJSONArray("required").let {keys ->for(i in 0 until keys.length())reads.put(keys.getString(i),"absent")}
        if(presentKey!=null)reads.put(presentKey,"present")
        val set=obj("version" to version,"reads" to reads)
        val value=obj("kind" to "legacy_empty_exception_D228","legacyIntakeId" to uuid(),"adoptionOperationId" to uuid(),"creationScopeId" to uuid(),"dbUuid" to uuid(),"phase" to "eligible_input","intakeReadSet" to set)
        val record=obj("formatVersion" to 1,"recoveryId" to recovery,"candidateEpoch" to epoch,"intakeReadSet" to set)
        for(key in listOf("legacyIntakeId","adoptionOperationId","creationScopeId","dbUuid"))record.put(key,value.get(key))
        return value.put("intakeRecordSha256",digest(canonical(record)))
    }
    private fun nativeAbsent():JSONObject {
        val schema=controlV2Schemas.getJSONObject("nativeIntakeReadSet");val reads=obj()
        schema.getJSONObject("properties").getJSONObject("reads").getJSONArray("required").let {keys ->for(i in 0 until keys.length())reads.put(keys.getString(i),"absent")}
        return obj("version" to schema.getJSONObject("properties").getJSONObject("version").get("const"),"reads" to reads)
    }
    @Test fun everyDeclaredReadRejectsMissingExtraPositiveFailedOrUnknownVersionWithoutDefaulting() {
        val r=uuid();val c=uuid();val valid=evidence(r,c)
        ControlRecoveryEvidence.parse(valid).apply {checkIntakeRecord(r,c);checkOriginalNativeIntake(nativeAbsent())}
        val keys=valid.getJSONObject("intakeReadSet").getJSONObject("reads").keys().asSequence().toList()
        for(key in keys)for(state in listOf("missing","present","unreadable","malformed")) {
            val bad=JSONObject(valid.toString());val reads=bad.getJSONObject("intakeReadSet").getJSONObject("reads")
            if(state=="missing")reads.remove(key) else reads.put(key,state)
            assertThrows(ControlError::class.java){ControlRecoveryEvidence.parse(bad)}
        }
        val extra=JSONObject(valid.toString());extra.getJSONObject("intakeReadSet").getJSONObject("reads").put("unapproved_extra_source","absent")
        assertThrows(ControlError::class.java){ControlRecoveryEvidence.parse(extra)}
        val version=JSONObject(valid.toString());version.getJSONObject("intakeReadSet").put("version",999)
        assertThrows(ControlError::class.java){ControlRecoveryEvidence.parse(version)}
    }
    @Test fun matchingPresentNativeReadRequiresD370Evidence() {
        val recovery = uuid()
        val epoch = uuid()
        val key = "activationTrace"
        val native = nativeAbsent().apply { getJSONObject("reads").put(key, "present") }
        val d370 = ControlRecoveryEvidence.parse(evidence(recovery, epoch, version = 2, presentKey = key))
        d370.checkIntakeRecord(recovery, epoch)
        d370.checkOriginalNativeIntake(native)

        val v1 = evidence(recovery, epoch, presentKey = key)
        assertThrows(ControlError::class.java) { ControlRecoveryEvidence.parse(v1) }
        // Exercise the independent native check even if a v1 declaration escaped schema validation.
        val unchecked = d370.copy(encoded = canonical(v1))
        val error = assertThrows(ControlError::class.java) {
            unchecked.checkOriginalNativeIntake(native)
        }
        assertEquals("CompletionMismatch", error.code)
    }

    @Test fun immutableInitialRecordIsNotReplacedByAdoptionPhaseAndNativeFactsAreIndependent() {
        val r=uuid();val c=uuid();val raw=evidence(r,c);val parsed=ControlRecoveryEvidence.parse(raw)
        parsed.checkIntakeRecord(r,c);assertThrows(ControlError::class.java){parsed.checkIntakeRecord(uuid(),c)}
        assertThrows(ControlError::class.java){parsed.checkFinal()}
        // E8 (D271): a D228 adoption is final once OWNER's adoption record is PUBLISHED; "activated" is no longer its final phase.
        val published=ControlRecoveryEvidence.parse(JSONObject(raw.toString()).put("phase","published"))
        assertEquals(parsed.immutableIdentity(),published.immutableIdentity());published.checkFinal();published.checkIntakeRecord(r,c)
        assertThrows(Exception::class.java){ControlRecoveryEvidence.parse(JSONObject(raw.toString()).put("phase","activated"))}
        val native=nativeAbsent();val key=native.getJSONObject("reads").keys().next();native.getJSONObject("reads").put(key,"present")
        assertThrows(ControlError::class.java){parsed.checkOriginalNativeIntake(native)}
        assertThrows(ControlError::class.java){parsed.checkOriginalNativeIntake(null)}
    }
    @Test fun appliedNoticeKeepsOriginalResultAfterChallengeAdvanceAndRejectsChangedPayloadOrOtherActualSession() {
        val a=NativeCompletionSession.engine();val b=NativeCompletionSession.engine();val binding=ControlRecoveryBinding(a,uuid(),uuid())
        val request=obj("protocol" to 2,"action" to "sourceVerified","sessionId" to a.sessionId,"recoveryId" to binding.recoveryId,"candidateEpoch" to binding.candidateEpoch,"challenge" to binding.challenge,"sourceCheckId" to binding.sourceCheckId,
            "sourceRevision" to uuid(),"program" to RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,uuid(),null,null,null,null).json(),"sourceEvidence" to obj("kind" to "verified_control_only"))
        assertNull(binding.replayOrValidate(a,request));val oldChallenge=binding.challenge
        val result=binding.recordApplied(a,request){challenge,check ->obj("nextChallenge" to challenge,"nextCheck" to check)}
        assertNotEquals(oldChallenge,binding.challenge);assertEquals(canonical(result),canonical(binding.replayOrValidate(a,request)))
        assertThrows(ControlError::class.java){binding.replayOrValidate(a,JSONObject(request.toString()).put("sourceRevision",uuid()))}
        assertThrows(ControlError::class.java){binding.replayOrValidate(b,request)}
        assertThrows(ControlError::class.java){binding.replayOrValidate(a,JSONObject(request.toString()).put("candidateEpoch",uuid()))}
    }
}
