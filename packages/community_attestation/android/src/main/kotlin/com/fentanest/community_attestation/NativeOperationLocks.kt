package com.fentanest.community_attestation

import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock
import java.nio.channels.OverlappingFileLockException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** DB-independent process/engine lock for rotating community refresh tokens. */
object NativeOperationLocks {
    private data class Lease(val id:String,val file:RandomAccessFile,val lock:FileLock)
    private val held=mutableMapOf<String,Lease>()
    private val timer=Executors.newSingleThreadScheduledExecutor()
    @Synchronized fun acquire(context:Context,id:String):Boolean {
        require(Regex("^[0-9a-f-]{36}$").matches(id))
        val path=File(context.applicationContext.noBackupFilesDir,"community_auth_refresh.lock").path
        if(held.containsKey(path))return held[path]!!.id==id
        val file=RandomAccessFile(path,"rw")
        val lock=try{file.channel.tryLock()}catch(_:OverlappingFileLockException){null}
        if(lock==null){file.close();return false}
        held[path]=Lease(id,file,lock)
        timer.schedule({release(context,id)},90,TimeUnit.SECONDS)
        return true
    }
    @Synchronized fun release(context:Context,id:String) {
        val path=File(context.applicationContext.noBackupFilesDir,"community_auth_refresh.lock").path
        val lease=held[path]
        if(lease?.id==id){held.remove(path);lease.lock.release();lease.file.close()}
    }
}
