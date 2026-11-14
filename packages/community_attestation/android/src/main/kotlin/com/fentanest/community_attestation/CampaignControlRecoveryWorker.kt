package com.fentanest.community_attestation

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

/** Flutter-free persisted demand/delivery recovery. Never changes Recovering to Ready. */
class CampaignControlRecoveryWorker(context:Context,params:WorkerParameters):Worker(context,params) {
    override fun doWork():Result=try {
        val ledger=CampaignControl.get(applicationContext)
        if(CampaignEvaluationScheduler.drain(applicationContext,ledger))Result.success() else Result.retry()
    }catch(e:Exception) {Result.retry()}
}
