package com.fentanest.community_attestation

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID

object NativeInstallation {
    @Synchronized fun id(context:Context):String {
        val root=context.noBackupFilesDir
        RandomAccessFile(File(root,"community_install.lock"),"rw").use {lock->lock.channel.lock().use {
            val file=AtomicFile(File(root,"community_install.id"))
            if(file.baseFile.exists()||File(root,"community_install.id.bak").exists()) {
                return UUID.fromString(file.openRead().bufferedReader().use {it.readText()}).toString()
            }
            val id=UUID.randomUUID().toString();val output=file.startWrite()
            try {output.write(id.toByteArray());file.finishWrite(output)}catch(e:Exception){file.failWrite(output);throw e}
            return id
        }}
    }
}
