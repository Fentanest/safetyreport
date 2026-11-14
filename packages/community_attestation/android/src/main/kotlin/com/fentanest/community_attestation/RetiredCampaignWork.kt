package com.fentanest.community_attestation

import android.content.Context
import androidx.work.WorkManager

/** Exact retired identifiers only. Normal upload/login/notification work is outside this set. */
internal object RetiredCampaignWork {
    const val TASK="community-campaign-wake"
    private val uniqueNames=setOf("campaign-control-recovery-v2","campaign-control-drain-v2")
    fun isRetiredTask(task:String)=task==TASK || task in uniqueNames
    fun isRetiredRegistration(unique:String,task:String)=isRetiredTask(task) || unique in uniqueNames || unique.startsWith("ccw:")
    fun cancelExisting(context:Context) {
        val manager=WorkManager.getInstance(context.applicationContext)
        manager.cancelAllWorkByTag("community-task:$TASK").result.get()
        for(name in uniqueNames)manager.cancelUniqueWork(name).result.get()
    }
}
