package com.fentanest.community_attestation

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

/** Compatibility tombstone for development builds that persisted the retired recovery class. */
class CampaignControlRecoveryWorker(context:Context,params:WorkerParameters):Worker(context,params) {
    override fun doWork():Result=Result.success()
}
