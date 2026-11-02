package com.fentanest.community_attestation

import android.content.Context
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

internal enum class CampaignWorkState { ABSENT,LIVE,TERMINAL,CORRUPT }
internal interface CampaignWork {
    fun observe(t:JSONObject):CampaignWorkState
    fun enqueueKeep(t:JSONObject)
}
@android.annotation.SuppressLint("RestrictedApi")
internal class AndroidCampaignWork(private val app:Context):CampaignWork {
    private val manager get()=WorkManager.getInstance(app)
    override fun observe(t:JSONObject):CampaignWorkState {
        val request=t.text("requestUuid")
        val infos=manager.getWorkInfosForUniqueWork(t.text("uniqueName")).get()
        if(infos.any {it.id.toString()!=request})return CampaignWorkState.CORRUPT
        val info=manager.getWorkInfoById(UUID.fromString(request)).get() ?: return CampaignWorkState.ABSENT
        // WorkInfo omits inputData. Read WM's persisted WorkSpec for the identity check;
        // never infer identity from a tag or treat a failed query as absence.
        val spec=(manager as WorkManagerImpl).workDatabase.workSpecDao().getWorkSpec(request) ?: return CampaignWorkState.CORRUPT
        if(spec.workerClassName!=CampaignWakeWorker::class.java.name)return CampaignWorkState.CORRUPT
        val d=spec.input
        if(d.getString("task")!="community-campaign-wake" || d.getString("ledgerEpoch")!=t.text("ledgerEpoch") ||
            d.getLong("seq",-1)!=t.number("seq") || d.getString("intentId")!=t.text("intentId") || d.getString("requestUuid")!=request ||
            spec.constraints.requiresBatteryNotLow()!=t.getJSONObject("constraints").flag("batteryNotLow") || spec.constraints.requiredNetworkType!=NetworkType.CONNECTED) return CampaignWorkState.CORRUPT
        return if(info.state.isFinished)CampaignWorkState.TERMINAL else CampaignWorkState.LIVE
    }
    override fun enqueueKeep(t:JSONObject) {
        val input=Data.Builder().putString("task","community-campaign-wake").putString("ledgerEpoch",t.text("ledgerEpoch"))
            .putLong("seq",t.number("seq")).putString("intentId",t.text("intentId")).putString("requestUuid",t.text("requestUuid")).build()
        val request=OneTimeWorkRequest.Builder(CampaignWakeWorker::class.java).setId(UUID.fromString(t.text("requestUuid")))
            .setInputData(input).setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED)
                .setRequiresBatteryNotLow(t.getJSONObject("constraints").flag("batteryNotLow")).build())
            .setInitialDelay((t.number("absDueMs")-System.currentTimeMillis()).coerceAtLeast(0),TimeUnit.MILLISECONDS)
            .addTag("community-task:community-campaign-wake").addTag("campaign-epoch:${t.text("ledgerEpoch")}").build()
        manager.enqueueUniqueWork(t.text("uniqueName"),ExistingWorkPolicy.KEEP,request).result.get()
        if(observe(t) !in setOf(CampaignWorkState.LIVE,CampaignWorkState.TERMINAL)) throw ControlError("ScheduleWait")
    }
}
internal class CampaignDeliveryAdapter(private val ledger:CampaignLedger,private val work:CampaignWork) {
    companion object {private val flights=ConcurrentHashMap<String,Boolean>()}
    fun repair(id:String):String {
        val t=ledger.deliveryForApply(id) ?: return "Suspended"
        val key=t.text("ledgerEpoch")+":"+id
        if(flights.putIfAbsent(key,true)!=null)return "Busy"
        try {
            // The ledger lock/transaction has ended before any WorkManager wait.
            return when(work.observe(t)) {
                CampaignWorkState.ABSENT -> {if(ledger.deliveryForApply(id)==null) "Suspended" else {work.enqueueKeep(t);ledger.applied(id);"Applied"}}
                CampaignWorkState.LIVE -> {ledger.applied(id);"Applied"}
                CampaignWorkState.TERMINAL -> {ledger.terminalUndelivered(id);"ScheduleWait"}
                CampaignWorkState.CORRUPT -> {ledger.corrupt(id);"RejectedObsolete"}
            }
        } catch(e:Exception) {ledger.scheduleWait(id);return "ScheduleWait"} finally {flights.remove(key)}
    }
}

/** A bounded repair may observe somebody else's still-pending operation. */
internal fun campaignDeliveryResult(effects:List<String>):String =
    listOf("ScheduleWait","Busy","Suspended","RejectedObsolete").firstOrNull {it in effects} ?: "Applied"
