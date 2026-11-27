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
    // OWNER publication syscalls (lstat/link/unlink/dir fsync): Robolectric's android.system.Os cannot
    // lstat/link/open a directory, so the host runs the same calls through the JVM's real unix
    // filesystem API. EEXIST and other link failures reach the primitive as errno values.
    NativeStorage.publishSyscallsForTest=HostPublishSyscalls
}
internal object HostPublishSyscalls:com.fentanest.app_file_storage.PublishSyscalls {
    override fun stat(path:String):com.fentanest.app_file_storage.PublishSyscalls.Identity? {
        val attrs=try {Files.readAttributes(java.nio.file.Path.of(path),"unix:dev,ino,nlink,mode",java.nio.file.LinkOption.NOFOLLOW_LINKS)}
            catch(_:java.nio.file.NoSuchFileException){return null}
        val mode=(attrs["mode"] as Number).toInt()
        return com.fentanest.app_file_storage.PublishSyscalls.Identity((attrs["dev"] as Number).toLong(),(attrs["ino"] as Number).toLong(),(attrs["nlink"] as Number).toLong(),mode and 0xF000==0x8000)
    }
    override fun rename(stage: String, target: String) {
        Files.move(java.nio.file.Path.of(stage), java.nio.file.Path.of(target), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
    }
    override fun link(stage:String,target:String) {
        try {Files.createLink(java.nio.file.Path.of(target),java.nio.file.Path.of(stage))}
        catch(_:java.nio.file.FileAlreadyExistsException){throw com.fentanest.app_file_storage.PublishErrno(android.system.OsConstants.EEXIST)}
    }
    override fun unlink(path:String){Files.delete(java.nio.file.Path.of(path))}
    override fun syncDir(dir:String){FileChannel.open(java.nio.file.Path.of(dir),StandardOpenOption.READ).use {it.force(true)}}
    override fun sha256(path:String):String {
        val digest=java.security.MessageDigest.getInstance("SHA-256")
        File(path).inputStream().use {input ->val buffer=ByteArray(65536);while(true){val n=input.read(buffer);if(n<0)break;digest.update(buffer,0,n)}}
        return digest.digest().joinToString("") {"%02x".format(it)}
    }
}
internal fun clearStorageHostIo() {NativeStorage.systemCallsForTest=null;NativeStorage.publishSyscallsForTest=null;StorageHostLockIdentity.clear()}
