package com.fentanest.community_attestation

import android.content.Context
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** One process dispatcher and independently persisted periodic recovery registration. */
internal object CampaignEvaluationScheduler {
    const val RECOVERY="campaign-control-recovery-v2"
    const val DRAIN="campaign-control-drain-v2"
    private val executor=Executors.newSingleThreadScheduledExecutor()
    private val lock=Any()
    private var running=false
    private var dirty=false
    @android.annotation.SuppressLint("RestrictedApi")
    fun register(context:Context,ledger:CampaignLedger):Boolean {
        return try {
            val manager=WorkManager.getInstance(context.applicationContext)
            val periodic=PeriodicWorkRequest.Builder(CampaignControlRecoveryWorker::class.java,15,TimeUnit.MINUTES).setInitialDelay(15,TimeUnit.MINUTES).build()
            manager.enqueueUniquePeriodicWork(RECOVERY,ExistingPeriodicWorkPolicy.KEEP,periodic).result.get()
            val infos=manager.getWorkInfosForUniqueWork(RECOVERY).get().filter {!it.state.isFinished}
            val registered=infos.size==1 && infos.all {info ->
                val spec=(manager as WorkManagerImpl).workDatabase.workSpecDao().getWorkSpec(info.id.toString())
                spec!=null && spec.workerClassName==CampaignControlRecoveryWorker::class.java.name && spec.intervalDuration==TimeUnit.MINUTES.toMillis(15)
            }
            ledger.v2RecoveryRegistered=registered
            registered
        }catch(e:Exception) {ledger.v2RecoveryRegistered=false;false}
    }
    fun install(context:Context,ledger:CampaignLedger) {
        register(context,ledger)
        ledger.v2AfterCommit={kick(context,ledger)}
        kick(context,ledger)
    }
    fun kick(context:Context,ledger:CampaignLedger) {
        synchronized(lock) {
            dirty=true
            if(running)return
            running=true
        }
        executor.execute {
            try {
                while(true) {
                    synchronized(lock) {dirty=false}
                    if(!drain(context,ledger))scheduleDue(context)
                    synchronized(lock) {if(!dirty){running=false;return@execute}}
                }
            }catch(e:Exception) {
                // Retain demand and an actual retry owner; never claim scheduling success.
                ledger.v2RecoveryRegistered=false
                synchronized(lock) {running=false}
                executor.schedule({kick(context,ledger)},30,TimeUnit.SECONDS)
            }
        }
    }
    private fun scheduleDue(context:Context) {
        val wake=OneTimeWorkRequest.Builder(CampaignControlRecoveryWorker::class.java).setInitialDelay(30,TimeUnit.SECONDS).build()
        WorkManager.getInstance(context.applicationContext).enqueueUniqueWork(DRAIN,ExistingWorkPolicy.KEEP,wake).result.get()
    }
    fun drain(context:Context,ledger:CampaignLedger):Boolean {
        if(!ledger.v2RecoveryRegistered && !register(context,ledger))return false
        val snapshot=ledger.observe(ledger.v2.schedulerAttachment.engineId)
        if(snapshot.text("health")!="Ready") {
            CommunityBackgroundWorker.schedule(context,"community-status-bootstrap-v3",CommunityBackgroundWorker.STATUS_TASK,null,0,"keep",false)
            return false
        }
        val value=try {ledger.ensureEvaluationDelivery(ledger.v2.schedulerAttachment)}catch(e:ControlError) {
            if(e.code in setOf("StorageWait","CapacityWait","SchedulerUnavailable"))return false
            throw e
        }
        val ticket=value.optJSONObject("ticket") ?: return true
        val adapter=CampaignDeliveryAdapter(ledger,AndroidCampaignWork(context.applicationContext))
        val id=ticket.number("seq").toString()
        ledger.retainDeliveryEffect(id)
        val effect=try {adapter.repair(id)}finally {ledger.releaseDeliveryEffect(id)}
        if(effect!="Applied")return false
        ledger.evaluationScheduled(ticket,value.number("demandSeq"))
        return true
    }
}
