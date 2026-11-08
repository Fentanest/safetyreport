package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.StorageSystemCalls
import java.io.File
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption

/** Real host syscalls, never no-ops. This tests Android legacy readers and
 * callers against checked IO; actual Android filesystem verification stays C5.
 */
internal fun installStorageHostIo() {
    StorageHostLockIdentity.install()
    // A new Robolectric application has a new private directory, unlike an
    // Android process. Do not carry a previous test application's singleton.
    for(type in listOf(AttestationRuntime::class.java,NativeWorkLogStore::class.java)) {
        type.getDeclaredField("instance").apply {isAccessible=true}.set(null,null)
    }
    NativeStorage.systemCallsForTest=object:StorageSystemCalls {
        override fun syncDirectory(directory:File) {
            check(directory.isDirectory)
            FileChannel.open(directory.toPath(),StandardOpenOption.READ).use {it.force(true)}
        }
        override fun rename(from:File,to:File) {
            Files.move(from.toPath(),to.toPath(),StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING)
        }
        override fun remove(file:File) {Files.delete(file.toPath())}
    }
}
internal fun clearStorageHostIo() {NativeStorage.systemCallsForTest=null;StorageHostLockIdentity.clear()}
