package com.fentanest.community_attestation

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

/** Dedicated ticket worker. No REPLACE, cancellation, timeout-as-End or stopped-engine destruction. */
class CampaignWakeWorker(context:Context,params:WorkerParameters):ListenableWorker(context,params) {
    private val main=Handler(Looper.getMainLooper())
    private val engineId=uuid()
    private val completionState=CampaignWorkerCompletion {main.post {destroyEngine()}}
    private var engine:FlutterEngine?=null
    private var entry:JSONObject?=null
    private var bootstrap=false
    private var bootstrapChannel:CampaignBootstrapChannel?=null
    private var lifetime:CampaignBodyLifetime?=null
    private var timeoutHook:Runnable?=null
    private fun destroyEngine() {
        timeoutHook?.let {main.removeCallbacks(it)};timeoutHook=null
        engine?.destroy();engine=null;CampaignControl.runningWorkers.remove(engineId)
    }
    private lateinit var ledger:CampaignLedger
    private fun args(vararg fields:Pair<String,Any?>):JSONObject {
        val s=ledger.observe(engineId)
        return obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),*fields)
    }
    private fun bindLifetime() {
        val handle=entry?.optString("handle")?.takeIf {it.isNotEmpty()} ?: return
        if(lifetime!=null)return
        lifetime=CampaignBodyLifetime(
            {ledger.call("revoke",args("handle" to handle),engineId)},
            {ledger.call("end",args("handle" to handle),engineId)},
            {main.post {destroyEngine()}},
        )
    }
    private fun ticket()=obj("ledgerEpoch" to inputData.getString("ledgerEpoch"),"seq" to inputData.getLong("seq",-1),
        "intentId" to inputData.getString("intentId"),"requestUuid" to inputData.getString("requestUuid"))
    override fun startWork():ListenableFuture<Result> = CallbackToFutureAdapter.getFuture { completion ->
        fun finish(result:Result,destroy:Boolean) {
            completionState.finish(destroy) {completion.set(result)}
        }
        CampaignControl.io.execute {
            try {
                if(inputData.getString("task")!="community-campaign-wake" || inputData.getString("requestUuid")!=id.toString()) {finish(Result.failure(),false);return@execute}
                try {validateCampaignTicket(ticket())}catch(e:ControlError){finish(Result.failure(),false);return@execute}
                ledger=CampaignControl.get(applicationContext)
                val state=ledger.observe(engineId)
                val ticketState=ledger.ticketStatus(ticket())
                if(ticketState!="Eligible") {finish(Result.success(Data.Builder().putString("campaign_control_code",ticketState).build()),false);return@execute}
                bootstrap=state.text("health")=="Recovering"
                if(!bootstrap) {
                    entry=ledger.claim(ticket(),engineId)
                    if(entry!!.text("code")!="Reserved") {finish(Result.success(Data.Builder().putString("campaign_control_code",entry!!.text("code")).build()),false);return@execute}
                    bindLifetime()
                }
                if(bootstrap)bootstrapChannel=CampaignBootstrapChannel(ledger,engineId,id.toString()) {finish(Result.retry(),true)}
                CampaignControl.runningWorkers[engineId]=this
                main.post {
                    try {
                        if(isStopped) {revoke();finish(Result.retry(),true);return@post}
                        val loader=FlutterInjector.instance().flutterLoader()
                        loader.startInitialization(applicationContext);loader.ensureInitializationComplete(applicationContext,null)
                        CampaignControl.engineIdentity.set(engineId)
                        val flutter=try {FlutterEngine(applicationContext)} finally {CampaignControl.engineIdentity.remove()}
                        engine=flutter
                        MethodChannel(flutter.dartExecutor.binaryMessenger,CommunityBackgroundWorker.CONTROL).setMethodCallHandler { call,reply ->
                            CampaignControl.io.execute {
                                try {
                                    if(bootstrap) {
                                        bootstrapChannel!!.onMethodCall(call,object:MethodChannel.Result {
                                            override fun success(value:Any?){main.post {reply.success(value)}}
                                            override fun error(code:String,message:String?,details:Any?){main.post {reply.error(code,message,details)}}
                                            override fun notImplemented(){main.post {reply.notImplemented()}}
                                        })
                                        return@execute
                                    }
                                    when(call.method) {
                                        "ready" -> {
                                            val payload=mapOf("task" to "community-campaign-wake","run_id" to id.toString(),"campaignControl" to codec(entry))
                                            main.post {reply.success(payload)}
                                        }
                                        "finish" -> {
                                            if(call.argument<Boolean>("resourcesEnded")!=true)throw ControlError("Invalid")
                                            val h=entry?.optString("handle")
                                            if(!h.isNullOrEmpty()) {
                                                if(lifetime?.resourcesEnded { main.post {reply.success(null)} }!=true)throw ControlError("InvalidTransition")
                                            }
                                            main.post {
                                                if(h.isNullOrEmpty()) {
                                                    reply.success(null)
                                                    destroyEngine()
                                                }
                                                // The tracked lifetime queued reply before engine destruction.
                                                finish(Result.success(),false)
                                            }
                                        }
                                        else -> main.post {reply.notImplemented()}
                                    }
                                } catch(e:Exception) {val code=(e as? ControlError)?.code ?: "Fault";main.post {reply.error(code,code,null)}}
                            }
                        }
                        flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(),"communityBackgroundMain"))
                        timeoutHook=Runnable {
                            CampaignControl.io.execute {
                                val verified=runCatching {bootstrap && bootstrapChannel!!.timeoutAfterVerifiedBootstrap()}.getOrDefault(false)
                                if(!verified){revoke();finish(Result.retry(),false)}
                            }
                        }
                        main.postDelayed(timeoutHook!!,8*60*1000L)
                    } catch(e:Exception) {
                        // Only Reserved (no execution grant ever) can be ended here.
                        CampaignControl.io.execute {
                            val h=entry?.optString("handle")
                            var neverEntered=false
                            if(!h.isNullOrEmpty())runCatching {
                                val r=ledger.call("heartbeat",args("handle" to h),engineId)
                                if(r.text("code")=="Reserved") {
                                    val ended=ledger.call("finishDriverWithoutPlan",args("handle" to h,"outcome" to "failed","resourcesEnded" to true),engineId)
                                    neverEntered=ended.text("code")=="Ended"
                                    if(neverEntered)CampaignControl.repair(applicationContext,ledger,engineId)
                                } else revoke()
                            }
                            finish(Result.retry(),engine==null || neverEntered)
                        }
                    }
                }
            } catch(e:Exception) {finish(Result.retry(),false)}
        }
        "campaign-ticket-v1"
    }
    private fun revoke() {
        CampaignControl.io.execute {runCatching {lifetime?.let {it.stopped();CampaignControl.repair(applicationContext,ledger,engineId)}}}
    }
    override fun onStopped() {revoke();super.onStopped()}
}
