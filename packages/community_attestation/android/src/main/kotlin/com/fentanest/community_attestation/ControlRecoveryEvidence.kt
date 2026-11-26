package com.fentanest.community_attestation

import org.json.JSONObject

/** The original private source's declaration. Parsing it is NOT an independent source-read proof. */
internal data class ControlRecoveryEvidence private constructor(val encoded:String) {
    fun json()=JSONObject(encoded)
    val isD370Alias get() = json().text("kind") == D370_ALIAS_KIND
    val origin get()=if (isD370Alias) RecoveryOrigin.LEGACY_EXCEPTION else RecoveryOrigin.entries.single {it.wire==json().text("kind")}
    val phase get()=json().optString("phase").takeIf {it.isNotEmpty()}
    fun immutableIdentity():String=canonical(json().apply {remove("phase")})
    fun checkProgram(program:RecoveryProgram) {
        val e=json();if(e.has("dbUuid") && e.text("dbUuid")!=program.dbUuid)throw ControlError("CompletionMismatch")
    }
    /** pendingResolved final phase: original_creation must be activated; a D228 adoption is final once OWNER's
     * adoption record is PUBLISHED (E8, D271) — activation and the first bind run after approval in the ordinary
     * bootstrap, because native refuses ordinary get until this approval. */
    fun checkFinal() {
        val required=when(origin) {RecoveryOrigin.CONTROL->null;RecoveryOrigin.LEGACY_EXCEPTION->"published";else->"activated"}
        if(required!=null && phase!=required)throw ControlError("CompletionPending")
    }
    fun checkOriginalNativeIntake(native:JSONObject?) {
        if(origin!=RecoveryOrigin.LEGACY_EXCEPTION)return
        val snapshot=native ?: throw ControlError("CompletionPending")
        if(!controlV2Matches(controlV2Schemas.getJSONObject("nativeIntakeReadSet"),snapshot))throw ControlError("Fault")
        val intake = json().getJSONObject("intakeReadSet")
        val source = intake.getJSONObject("reads")
        val actual = snapshot.getJSONObject("reads")
        val allowsPresent = intake.number("version") == 2L
        actual.keys().forEach { key ->
            val status = actual.text(key)
            if ((status != "absent" && !(allowsPresent && status == "present")) ||
                !source.has(key) || source.text(key) != status) {
                throw ControlError("CompletionMismatch")
            }
        }
    }
    fun checkIntakeRecord(recoveryId:String,candidateEpoch:String) {
        if(origin!=RecoveryOrigin.LEGACY_EXCEPTION)return
        val e=json();val record=obj("formatVersion" to 1,"recoveryId" to recoveryId,"candidateEpoch" to candidateEpoch,"legacyIntakeId" to e.text("legacyIntakeId"),
            "adoptionOperationId" to e.text("adoptionOperationId"),"creationScopeId" to e.text("creationScopeId"),"dbUuid" to e.text("dbUuid"),"intakeReadSet" to e.getJSONObject("intakeReadSet"))
        if (isD370Alias) record.put("receiptDigest", e.text("receiptDigest"))
        if(digest(canonical(record))!=e.text("intakeRecordSha256"))throw ControlError("CompletionMismatch")
    }
    companion object {
        fun parse(evidence:JSONObject):ControlRecoveryEvidence {
            if(!controlV2Matches(controlV2Schemas.getJSONObject("recoverySourceEvidence"),evidence))invalid()
            return ControlRecoveryEvidence(canonical(evidence))
        }
    }
}
/** Per-actual-session memory binding and applied-result cache. No I/O/source approval is performed here. */
internal class ControlRecoveryBinding(val session:NativeCompletionSession,val recoveryId:String,val candidateEpoch:String) {
    var challenge=uuid();private set
    var sourceCheckId=uuid();private set
    val consumer=uuid()
    private data class Applied(val digest:String,val result:String)
    private val applied=linkedMapOf<String,Applied>()
    init {requireRecoveryUuid(recoveryId);requireRecoveryUuid(candidateEpoch)}
    private fun actualSession(caller:NativeCompletionSession,value:JSONObject) {
        if(caller!==session || value.text("sessionId")!=session.sessionId || caller.engineId!=session.engineId || caller.detached || caller.scopeClosed)throw ControlError("CompletionMismatch")
        if(value.text("recoveryId")!=recoveryId || value.text("candidateEpoch")!=candidateEpoch)throw ControlError("CompletionMismatch")
    }
    fun checkInspection(caller:NativeCompletionSession,value:JSONObject) {
        if(caller!==session || caller.closing || caller.detached || caller.scopeClosed || value.text("sessionId")!=session.sessionId || value.text("recoveryId")!=recoveryId || value.text("challenge")!=challenge)throw ControlError("CompletionMismatch")
    }
    /** Replay is deliberately tested BEFORE the current challenge, which advances with application. */
    fun replayOrValidate(caller:NativeCompletionSession,value:JSONObject):JSONObject? {
        actualSession(caller,value)
        val id=value.text("sourceCheckId");val hash=digest(canonical(value))
        applied[id]?.let {if(it.digest!=hash)throw ControlError("CompletionMismatch");return JSONObject(it.result)}
        if(id!=sourceCheckId || value.text("challenge")!=challenge)throw ControlError("CompletionMismatch")
        return null
    }
    /** Call only in the coordinator's same serial transition AFTER the actual effect succeeded. */
    fun recordApplied(caller:NativeCompletionSession,value:JSONObject,result:(String,String)->JSONObject):JSONObject {
        replayOrValidate(caller,value)?.let {return it}
        require(applied.size<2)
        val nextChallenge=uuid();val nextCheck=uuid()
        val reply=result(nextChallenge,nextCheck)
        applied[value.text("sourceCheckId")]=Applied(digest(canonical(value)),canonical(reply))
        challenge=nextChallenge;sourceCheckId=nextCheck
        return JSONObject(reply.toString())
    }
}
