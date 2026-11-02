package com.fentanest.community_attestation

import org.json.JSONObject
import java.util.concurrent.atomic.AtomicBoolean

/** Lifecycle shared by the real Worker and JVM tests. Stop never destroys an engine. */
internal class CampaignBodyLifetime(
    private val revoke:()->Unit,
    private val actualEnd:()->JSONObject,
    private val destroy:()->Unit,
) {
    private val ended=AtomicBoolean(false)
    fun stopped() {revoke()}
    fun resourcesEnded(beforeDestroy:()->Unit = {}):Boolean {
        if(actualEnd().text("code")!="Ended")return false
        beforeDestroy()
        if(ended.compareAndSet(false,true))destroy()
        return true
    }
}
