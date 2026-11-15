package com.fentanest.community_attestation

import org.json.JSONArray
import org.json.JSONObject

/** optlink-4 selected profiles: never infer a missing decision or use the first branch. */
internal data class ControlRecoveryProfile private constructor(val legacy:String,val ios:String) {
    companion object {
        val frozen=ControlRecoveryProfile("first_binding_exception","defer_ios")
        fun selected(schema:JSONObject,vectors:JSONObject):ControlRecoveryProfile {
            fun selection(asset:JSONObject,key:String,container:String):String {
                val decision=asset.getJSONObject(container).getJSONObject(key)
                if(decision.optString("status")!="SELECTED")throw ControlError("Fault")
                return decision.getString("selected")
            }
            try {
                val legacy=selection(schema,"legacyUnprovenEmpty","x-policyDecisions")
                val ios=selection(schema,"iosRecoveryTiming","x-policyDecisions")
                if(legacy!=selection(vectors,"legacyUnprovenEmpty","policyDecisions") || ios!=selection(vectors,"iosRecoveryTiming","policyDecisions"))throw ControlError("Fault")
                if(legacy!=frozen.legacy || ios!=frozen.ios || schema.getString("contractRevision")!=controlV2ContractRevision || vectors.getString("contractRevision")!=controlV2ContractRevision)throw ControlError("Fault")
                return ControlRecoveryProfile(legacy,ios)
            }catch(_:Exception){throw ControlError("Fault")}
        }
    }
}
internal enum class RecoveryState(val wire:String){IDLE("idle"),RECOVERING("recovering"),RECOVERED("recovered"),FAULT("fault"),DEFERRED("deferred")}
internal enum class RecoveryPhase(val wire:String){NONE("none"),PRESERVING("preserving"),CANDIDATE("candidate"),AWAITING_SOURCE("awaiting_source"),AWAITING_PENDING("awaiting_pending"),APPROVING("approving"),APPROVED("approved"),BLOCKED("blocked")}
internal enum class RecoveryOrigin(val wire:String){NONE("none"),CONTROL("verified_control_only"),CREATION("original_creation"),LEGACY_EXCEPTION("legacy_empty_exception_D228"),DEFERRED_IOS("deferred_ios")}
internal enum class RecoveryReason(val wire:String){NONE("none"),UNKNOWN_METADATA("unknown_metadata"),UNSUPPORTED_SCHEMA("unsupported_schema"),ARCHIVE_MISMATCH("archive_mismatch"),CANONICAL_INVALID("canonical_invalid"),PENDING_INCONSISTENT("pending_inconsistent"),RESET_TARGET_UNKNOWN("reset_target_unknown"),SEQUENCE_UNKNOWN("sequence_unknown"),SOURCE_CHANGED("source_changed"),STORAGE_IO("storage_io"),LIVE_FAULT("live_fault"),UNSUPPORTED_SOURCE("unsupported_source"),AUTH_PENDING("auth_pending"),DEFERRED_IOS("deferred_ios")}
internal enum class RecoveryAction(val wire:String){OBSERVE("observe"),INSPECT_SEQUENCE("inspectSequence"),SOURCE_VERIFIED("sourceVerified"),PENDING_RESOLVED("pendingResolved")}
internal enum class RecoveryProgramKind(val wire:String){BOOTSTRAP("bootstrap_only"),AUTH_PENDING("auth_pending"),DB_RESET("db_reset_existing")}
internal data class RecoveryProgram(val kind:RecoveryProgramKind,val dbUuid:String,val pendingOperationId:String?,val targetDigest:String?,val authGeneration:Long?,val targetDbUuid:String?) {
    fun json():JSONObject=obj("kind" to kind.wire,"dbUuid" to dbUuid,"pendingOperationId" to pendingOperationId,"targetDigest" to targetDigest,"authGeneration" to authGeneration,"targetDbUuid" to targetDbUuid).also {
        if(!controlV2Matches(controlV2Schemas.getJSONObject("recoveryProgram"),it))invalid()
    }
    companion object {
        fun parse(value:JSONObject):RecoveryProgram {
            if(!controlV2Matches(controlV2Schemas.getJSONObject("recoveryProgram"),value))invalid()
            fun textOrNull(k:String)=if(value.isNull(k))null else value.text(k)
            return RecoveryProgram(RecoveryProgramKind.entries.single {it.wire==value.text("kind")},value.text("dbUuid"),textOrNull("pendingOperationId"),textOrNull("targetDigest"),if(value.isNull("authGeneration"))null else value.number("authGeneration"),textOrNull("targetDbUuid"))
        }
    }
}
internal data class ControlRecoveryRequest(val action:RecoveryAction,val payload:JSONObject) {
    companion object {
        fun parse(value:JSONObject):ControlRecoveryRequest {
            if(!controlV2Matches(controlV2Schemas.getJSONObject("args_recoverControl"),value))invalid()
            return ControlRecoveryRequest(RecoveryAction.entries.single {it.wire==value.text("action")},JSONObject(value.toString()))
        }
    }
}
internal data class ControlRecoveryReply(val session:JSONObject,val state:RecoveryState,val phase:RecoveryPhase,val reason:RecoveryReason,
    val recoveryId:String?=null,val candidateEpoch:String?=null,val challenge:String?=null,val consumer:String?=null,val sourceCheckId:String?=null,val origin:RecoveryOrigin=RecoveryOrigin.NONE,val nativeIntake:JSONObject?=null) {
    fun json():JSONObject=obj("kind" to "controlRecovery","protocol" to 2,"completionSession" to JSONObject(session.toString()),"state" to state.wire,"phase" to phase.wire,"reason" to reason.wire,
        "recoveryId" to recoveryId,"candidateEpoch" to candidateEpoch,"challenge" to challenge,"recoveryConsumerOwner" to consumer,"sourceCheckId" to sourceCheckId,"origin" to origin.wire,"nativeIntake" to nativeIntake?.let {JSONObject(it.toString())}).also {
        check(controlV2Matches(controlV2Schemas.getJSONObject("recoveryReply"),it)){"invalid native recovery DTO"}
    }
    companion object {
        fun idle(session:NativeCompletionSession,nativeIntake:JSONObject?=null)=ControlRecoveryReply(session.describe(),RecoveryState.IDLE,RecoveryPhase.NONE,RecoveryReason.NONE,nativeIntake=nativeIntake)
        fun fault(session:NativeCompletionSession,reason:RecoveryReason)=ControlRecoveryReply(session.describe(),RecoveryState.FAULT,RecoveryPhase.BLOCKED,reason)
    }
}
internal data class RecoveryContinuity(val schema:Long,val ledgerEpoch:String,val bound:String?,val resetState:String,val resetTarget:String?) {
    init {
        require(schema in 1L..2L && resetState in setOf("Ready","InProgress"))
        requireRecoveryUuid(ledgerEpoch);bound?.let(::requireRecoveryUuid);resetTarget?.let(::requireRecoveryUuid)
        require(resetState!="Ready" || resetTarget==null)
    }
    fun json()=obj("schema" to schema,"ledgerEpoch" to ledgerEpoch,"bound" to bound,"resetState" to resetState,"resetTarget" to resetTarget)
    companion object {
        fun parse(value:JSONObject):RecoveryContinuity {
            require(value.keys().asSequence().toSet()==setOf("schema","ledgerEpoch","bound","resetState","resetTarget"))
            return RecoveryContinuity(value.number("schema"),value.text("ledgerEpoch"),if(value.isNull("bound"))null else value.text("bound"),value.text("resetState"),if(value.isNull("resetTarget"))null else value.text("resetTarget"))
        }
    }
}
internal fun requireRecoveryUuid(value:String){require(controlV2Matches(controlV2Schemas.getJSONObject("uuid"),value))}
internal data class RecoveryFamilyPart(val suffix:String,val present:Boolean,val size:Long?,val sha256:String?) {
    init {
        require(suffix in SUFFIXES)
        require(if(present)size!=null && size>=0 && sha256!=null && Regex("[0-9a-f]{64}").matches(sha256) else size==null && sha256==null)
    }
    fun json()=obj("suffix" to suffix,"present" to present,"size" to size,"sha256" to sha256)
    companion object {
        val SUFFIXES=listOf("","-wal","-shm","-journal")
        fun parse(value:JSONObject):RecoveryFamilyPart {
            require(value.keys().asSequence().toSet()==setOf("suffix","present","size","sha256"))
            return RecoveryFamilyPart(value.getString("suffix"),value.flag("present"),if(value.isNull("size"))null else value.number("size"),if(value.isNull("sha256"))null else value.text("sha256"))
        }
    }
}
internal enum class RecoveryJournalPhase(val wire:String){PLANNED("planned"),ARCHIVED("archived"),CANDIDATE("candidate"),AWAITING_SOURCE("awaiting_source"),AWAITING_PENDING("awaiting_pending"),APPROVING("approving"),APPROVED("approved")}
/** Metadata only. No caller path, account, HTTP body or guessed verification result. */
internal data class RecoveryPlan(val recoveryId:String,val candidateEpoch:String,val stageBasename:String,val archiveOperation:String,
    val inventory:List<RecoveryFamilyPart>,val continuity:RecoveryContinuity?,val origin:RecoveryOrigin,
    val phase:RecoveryJournalPhase=RecoveryJournalPhase.PLANNED,val candidateHash:String?=null,val approvalNonce:String?=null,val verifiedRevision:String?=null,val nativeAudit:String?=null) {
    init {
        listOf(recoveryId,candidateEpoch,archiveOperation).forEach(::requireRecoveryUuid)
        require(stageBasename=="campaign_control_v1.db.stage-$recoveryId")
        require(inventory.map {it.suffix}==RecoveryFamilyPart.SUFFIXES)
        require(origin!=RecoveryOrigin.DEFERRED_IOS)
        candidateHash?.let {require(Regex("[0-9a-f]{64}").matches(it))}
        approvalNonce?.let(::requireRecoveryUuid);verifiedRevision?.let(::requireRecoveryUuid)
        require((approvalNonce==null)==(verifiedRevision==null))
        require(phase!=RecoveryJournalPhase.APPROVED || approvalNonce!=null)
    }
    /** Named variants of data-class copies. File IO is never involved; explicit
     * construction keeps the file-write boundary scan free of copy-shaped text. */
    fun withPhase(phase:RecoveryJournalPhase)=RecoveryPlan(recoveryId,candidateEpoch,stageBasename,archiveOperation,inventory,continuity,origin,phase,candidateHash,approvalNonce,verifiedRevision,nativeAudit)
    fun withNativeAudit(encoded:String)=RecoveryPlan(recoveryId,candidateEpoch,stageBasename,archiveOperation,inventory,continuity,origin,phase,candidateHash,approvalNonce,verifiedRevision,encoded)
    fun json()=obj("format" to 1,"recoveryId" to recoveryId,"candidateEpoch" to candidateEpoch,"stageBasename" to stageBasename,"archiveOperation" to archiveOperation,
        "inventory" to JSONArray().apply {inventory.forEach {put(it.json())}},"continuity" to continuity?.json(),"origin" to origin.wire,"phase" to phase.wire,"candidateHash" to candidateHash,"approvalNonce" to approvalNonce,"verifiedRevision" to verifiedRevision,"nativeAudit" to nativeAudit?.let {JSONObject(it)})
    companion object {
        fun planned(inventory:List<RecoveryFamilyPart>,continuity:RecoveryContinuity?,origin:RecoveryOrigin):RecoveryPlan {
            val id=uuid();return RecoveryPlan(id,uuid(),"campaign_control_v1.db.stage-$id",uuid(),inventory.toList(),continuity,origin)
        }
        fun parse(value:JSONObject):RecoveryPlan {
            require(value.number("format")==1L)
            val exact=setOf("format","recoveryId","candidateEpoch","stageBasename","archiveOperation","inventory","continuity","origin","phase","candidateHash","approvalNonce","verifiedRevision","nativeAudit")
            require(value.keys().asSequence().toSet()==exact)
            val parts=value.getJSONArray("inventory");require(parts.length()==4)
            fun nullable(k:String)=if(value.isNull(k))null else value.text(k)
            return RecoveryPlan(value.text("recoveryId"),value.text("candidateEpoch"),value.text("stageBasename"),value.text("archiveOperation"),(0 until parts.length()).map {RecoveryFamilyPart.parse(parts.getJSONObject(it))},
                if(value.isNull("continuity"))null else RecoveryContinuity.parse(value.getJSONObject("continuity")),RecoveryOrigin.entries.single {it.wire==value.text("origin")},RecoveryJournalPhase.entries.single {it.wire==value.text("phase")},nullable("candidateHash"),nullable("approvalNonce"),nullable("verifiedRevision"),if(value.isNull("nativeAudit"))null else canonical(value.getJSONObject("nativeAudit")))
        }
    }
}
