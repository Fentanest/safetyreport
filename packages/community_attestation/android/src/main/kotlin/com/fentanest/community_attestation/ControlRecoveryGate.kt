package com.fentanest.community_attestation

import org.json.JSONObject

/** Native admission for one original verified program, not a caller-purpose or consumer-only allowlist. */
internal class ControlRecoveryGate(val session:NativeCompletionSession,val consumer:String,val program:RecoveryProgram) {
    init {requireRecoveryUuid(consumer);program.json()}
    /** Only the bound recovery session attaches. Another engine's session is told to route through
     * recoverControl observe (BootstrapRequired, as before the source notice — CREATION-SCOPE §5 row (3)): after an
     * engine loss that observe is where the same recovery is handed to it (ENGINE-ORPHAN §7). */
    fun checkAttachment(actual:NativeCompletionSession?) {
        if(actual==null)throw ControlError("StorageWait")
        if(actual!==session)throw ControlError("BootstrapRequired")
    }
    fun checkTicket(a:CampaignAttachment,owner:String,producer:String) {
        if(a.completionSession!==session || owner!=consumer || producer!="dartRoot")throw ControlError("IntentOwnerMismatch")
    }
    private fun chain(control:JSONObject)=control.optJSONObject("recoveryChain") ?: obj("handles" to obj(),"barriers" to obj(),"permits" to obj())
    private fun requireOwned(map:JSONObject,key:String) {if(!map.has(key))throw ControlError("IntentOwnerMismatch")}
    fun before(control:JSONObject,a:CampaignAttachment,handle:JSONObject,method:String,payload:JSONObject) {
        checkTicket(a,handle.text("consumerOwner"),handle.text("producer"))
        val c=chain(control);val nonce=handle.text("intentNonce");val reset=control.text("resetState")=="InProgress"
        fun ordinaryPreparation(){if(reset || program.kind==RecoveryProgramKind.DB_RESET)throw ControlError("StorageWait")}
        when(method) {
            "beginWrite","enterWrite","abandonWrite","actualTxnEnd"->throw ControlError("StorageWait")
            "beginBootstrap","bootstrapDbVerified","bootstrapActualEnd"->{
                ordinaryPreparation()
                if(method=="bootstrapDbVerified" && payload.text("dbUuid")!=program.dbUuid)throw ControlError("Stale")
            }
            "enterOrCoalesceDriver"->{
                ordinaryPreparation();if(payload.text("dbUuid")!=program.dbUuid)throw ControlError("Stale")
                if(c.has("driverIntent") && c.text("driverIntent")!=nonce)throw ControlError("StorageWait")
            }
            "reserveUnit"->{ordinaryPreparation();if(payload.text("dbUuid")!=program.dbUuid || payload.text("unit")!="U-C.local" || payload.text("parentHandle")!=c.optString("driver"))throw ControlError("IntentOwnerMismatch")}
            "enterUnit","heartbeat","revoke","end","finishDriverWithoutPlan"->{requireOwned(c.getJSONObject("handles"),payload.text("handle"))}
            "acquireStop"->{
                if(program.kind==RecoveryProgramKind.BOOTSTRAP)throw ControlError("StorageWait")
                if(c.has("stopIntent") && c.text("stopIntent")!=nonce && c.getJSONObject("barriers").keys().asSequence().any {c.getJSONObject("barriers").optBoolean(it)})throw ControlError("StorageWait")
            }
            "renewStop","drain","releaseStop"->{requireOwned(c.getJSONObject("barriers"),payload.text("barrierId"))}
            "beginProtected"->{
                requireOwned(c.getJSONObject("barriers"),payload.text("barrierId"));if(payload.text("dbUuid")!=program.dbUuid)throw ControlError("Stale")
                val kind=payload.text("kind")
                if(program.kind==RecoveryProgramKind.AUTH_PENDING) {if(reset || kind!="community_prepare")throw ControlError("StorageWait")}
                else if(program.kind==RecoveryProgramKind.DB_RESET) {if(!reset || kind!="db_reset" || control.optString("resetTargetUuid")!=program.targetDbUuid)throw ControlError("StorageWait")}
                else throw ControlError("StorageWait")
            }
            "enterProtected","closeProtected","dbResetBegin","dbResetComplete"->{
                requireOwned(c.getJSONObject("permits"),payload.text("permitId"))
                if(method in setOf("dbResetBegin","dbResetComplete") && (program.kind!=RecoveryProgramKind.DB_RESET || payload.text("newDbUuid")!=program.targetDbUuid))throw ControlError("Stale")
            }
            else->throw ControlError("StorageWait")
        }
    }
    /** Persisted in the SAME SQLite transaction as execution/receipt; rollback cannot consume an intent. */
    fun after(control:JSONObject,handle:JSONObject,method:String,payload:JSONObject,result:JSONObject) {
        val c=chain(control);val nonce=handle.text("intentNonce")
        when(method) {
            "enterOrCoalesceDriver"->if(result.optString("code")=="Reserved"){c.put("driverIntent",nonce).put("driver",result.text("handle"));c.getJSONObject("handles").put(result.text("handle"),"driver")}
            "reserveUnit"->if(result.has("handle"))c.getJSONObject("handles").put(result.text("handle"),"child")
            "acquireStop"->if(result.optString("code")=="Held"){c.put("stopIntent",nonce);c.getJSONObject("barriers").put(result.text("barrierId"),true)}
            "releaseStop"->if(result.optString("code")=="Released")c.getJSONObject("barriers").put(payload.text("barrierId"),false)
            "beginProtected"->if(result.has("permitId"))c.getJSONObject("permits").put(result.text("permitId"),payload.text("kind"))
        }
        control.put("recoveryChain",c)
    }
}
