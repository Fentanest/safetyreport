package com.fentanest.community_attestation

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Bootstrap-only engine lifecycle. No second ready and no business body grant. */
internal class CampaignBootstrapChannel(
    private val ledger:CampaignLedger,
    private val engineId:String,
    private val runId:String,
    private val completed:(Boolean)->Unit,
):MethodChannel.MethodCallHandler {
    private var ended=false
    private var endedReady=false
    @Synchronized override fun onMethodCall(call:MethodCall,result:MethodChannel.Result) {
        try {
            when(call.method) {
                "ready" -> result.success(mapOf("task" to "community-campaign-wake","run_id" to runId,"campaignBootstrap" to true))
                "finish" -> {
                    if(call.argument<Boolean>("resourcesEnded")!=true)throw ControlError("Invalid")
                    if(ended) {
                        if(endedReady)result.success(null) else result.error("StorageWait","StorageWait",null)
                        return
                    }
                    val ready=ledger.observe(engineId).text("health")=="Ready"
                    if(!ready)ledger.bootstrapActualEnd(engineId)
                    if(ready)result.success(null) else result.error("StorageWait","StorageWait",null)
                    // The caller explicitly joined its actual bootstrap I/O.
                    // The Worker retries the same unclaimed ticket/absolute goal.
                    ended=true;endedReady=ready;completed(ready)
                }
                else -> result.notImplemented()
            }
        } catch(e:Exception) {val code=(e as? ControlError)?.code ?: "Fault";result.error(code,code,null)}
    }
    @Synchronized fun timeoutAfterVerifiedBootstrap():Boolean {
        if(ended)return true
        if(ledger.observe(engineId).text("health")!="Ready")return false
        // Ready is only committed after bootstrap I/O has actually settled.
        ended=true;endedReady=true;completed(true)
        return true
    }
}
