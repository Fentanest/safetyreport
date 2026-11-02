package com.fentanest.community_attestation

import java.util.concurrent.atomic.AtomicBoolean

/** WM future completion and actual engine resource completion are independent. */
internal class CampaignWorkerCompletion(private val destroy:()->Unit) {
    private val futureDone=AtomicBoolean(false)
    private val resourcesDone=AtomicBoolean(false)
    fun finish(actualResourcesEnded:Boolean, completeFuture:()->Unit) {
        if(actualResourcesEnded && resourcesDone.compareAndSet(false,true))destroy()
        if(futureDone.compareAndSet(false,true))completeFuture()
    }
}
