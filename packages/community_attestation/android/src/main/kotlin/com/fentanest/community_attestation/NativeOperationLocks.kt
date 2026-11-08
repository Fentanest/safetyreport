package com.fentanest.community_attestation

import android.content.Context
import java.io.File
import com.fentanest.app_file_storage.NativeFileLocks
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** DB-independent process/engine lock for rotating community refresh tokens. */
object NativeOperationLocks {
    private data class Lease(val id:String,val descriptor:NativeFileLocks.Handle)
    private val held=mutableMapOf<String,Lease>()
    private val timer=Executors.newSingleThreadScheduledExecutor()
    internal var scheduleForTest:((()->Unit,Long,TimeUnit)->Unit)?=null
    @Synchronized fun acquire(context:Context,id:String):Boolean {
        require(Regex("^[0-9a-f-]{36}$").matches(id))
        val path=File(context.applicationContext.noBackupFilesDir,"community_auth_refresh.lock").path
        if(held.containsKey(path))return held[path]!!.id==id&&held[path]!!.descriptor.valid()
        val descriptor=NativeFileLocks.tryAcquire(File(path).parentFile!!,"community_auth_refresh.lock")?:return false
        held[path]=Lease(id,descriptor)
        val expiry={release(context,id)}
        val scheduler=scheduleForTest
        if(scheduler!=null)scheduler(expiry,90,TimeUnit.SECONDS)
        else timer.schedule(expiry,90,TimeUnit.SECONDS)
        return true
    }
    @Synchronized fun release(context:Context,id:String) {
        val path=File(context.applicationContext.noBackupFilesDir,"community_auth_refresh.lock").path
        val lease=held[path]
        if(lease?.id==id){held.remove(path);lease.descriptor.close()}
    }
}
