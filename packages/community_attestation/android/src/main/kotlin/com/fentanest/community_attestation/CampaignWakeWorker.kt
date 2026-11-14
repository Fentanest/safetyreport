package com.fentanest.community_attestation

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

/** Persisted class-name compatibility only. Even missing/corrupt old tickets are retired before any app I/O. */
class CampaignWakeWorker(context:Context,params:WorkerParameters):Worker(context,params) {
    override fun doWork():Result=Result.success()
}
