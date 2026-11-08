package com.fentanest.community_attestation

import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID
import com.fentanest.app_file_storage.NativeStorage

object NativeInstallation {
    @Synchronized fun id(context:Context):String {
        val root=context.noBackupFilesDir
        RandomAccessFile(File(root,"community_install.lock"),"rw").use {lock->lock.channel.lock().use {
            val held=NativeStorage.borrowStateLock(context,File(root,"community_install.lock").path,lock,it)
            val file=NativeStorage.checkedState(context,File(root,"community_install.id").path,held)
            fun validate(bytes:ByteArray) { UUID.fromString(bytes.toString(Charsets.UTF_8)) }
            file.read(::validate)?.let { return UUID.fromString(it.toString(Charsets.UTF_8)).toString() }
            val id=UUID.randomUUID().toString()
            NativeStorage.commitState(file,id.toByteArray(Charsets.UTF_8),::validate)
            return id
        }}
    }
}
