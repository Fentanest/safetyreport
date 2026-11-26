package com.fentanest.community_attestation

import android.content.Context
import java.io.File
import java.util.UUID
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.NativeFileLocks

object NativeInstallation {
    /** Strict read-existing port (D241 / CREATION-SCOPE §2). Typed, never allocates,
     * never writes, never repairs. Maps to the contract outcomes: Present / Absent /
     * Unreadable / UnsupportedOrConflict (Corrupt + LockUnavailable project to the last). */
    sealed interface InstallationRead {
        data class Present(val id:String,val source:String,val pendingNew:Boolean,val markerPhase:String?) : InstallationRead
        data object Absent : InstallationRead
        data object Unreadable : InstallationRead
        data object Corrupt : InstallationRead
        data object LockUnavailable : InstallationRead
    }
    /** Strict read-existing install ID (D241 / CREATION-SCOPE §2, F1·F2).
     * Reads the committed value, marker family and remnants without generating,
     * repairing, quarantining, deleting or acknowledging anything — including the
     * noBackup dir itself: the dataDir probe below never creates it, and the
     * framework getter runs only after the probe proves it already exists. Scope is
     * authenticated with the install lock: an existing lock file is held with a
     * non-blocking acquire (busy → LockUnavailable); when no lock file exists no
     * lock is taken and the read is revalidated afterwards (a writer always
     * creates the lock file first, so its continued absence proves no overlap).
     * validated with the same canonical-UUID rule a writer enforces. */
    fun inspectExisting(context:Context):InstallationRead {
        val probe:File
        try {
            probe=File(context.applicationInfo.dataDir,"no_backup")
            if(probe.canonicalFile.name!="no_backup")return InstallationRead.Unreadable
        } catch(_:Exception) {return InstallationRead.Unreadable}
        if(!probe.exists())return InstallationRead.Absent
        val root=try {context.noBackupFilesDir.canonicalFile}catch(_:Exception){return InstallationRead.Unreadable}
        try { if(root.canonicalFile!=probe.canonicalFile)return InstallationRead.Unreadable }catch(_:Exception){return InstallationRead.Unreadable}
        val lock=File(root,"community_install.lock")
        if(!lock.exists()) {
            val before=listNames(root) ?: return InstallationRead.Unreadable
            val result=readPeek(root)
            val after=listNames(root)
            if(after==null||lock.exists()||before!=after)return InstallationRead.Unreadable
            return result
        }
        val handle=try {NativeFileLocks.tryAcquire(root,"community_install.lock")}
        catch(e:java.io.IOException) {return InstallationRead.Unreadable}
            ?: return InstallationRead.LockUnavailable
        try {return readPeek(root)} finally {try {handle.close()}catch(_:java.io.IOException){}}
    }
    private fun listNames(root:File):Set<String>? =
        try {root.list()?.toSet()}catch(e:SecurityException){null}
    private fun validateInstallId(bytes:ByteArray) {
        val s=bytes.toString(Charsets.UTF_8);require(UUID.fromString(s).toString()==s)
    }
    private fun readPeek(root:File):InstallationRead {
        val peek=com.fentanest.app_file_storage.CheckedAtomicState.forPeek(File(root,"community_install.id"),"installation")
        val committed=peek.peekCommitted(::validateInstallId)
        val marker=peek.peekMarker()
        if(committed is com.fentanest.app_file_storage.ExistingPeek.IoFailed||marker is com.fentanest.app_file_storage.MarkerPeek.IoFailed)return InstallationRead.Unreadable
        if(committed is com.fentanest.app_file_storage.ExistingPeek.Invalid||marker is com.fentanest.app_file_storage.MarkerPeek.Ambiguous||marker is com.fentanest.app_file_storage.MarkerPeek.Invalid)return InstallationRead.Corrupt
        if(committed is com.fentanest.app_file_storage.ExistingPeek.LoneNew)return InstallationRead.Corrupt
        if(committed is com.fentanest.app_file_storage.ExistingPeek.Absent) {
            if(marker is com.fentanest.app_file_storage.MarkerPeek.Ok&&marker.phase=="publish_started")return InstallationRead.Corrupt
            val orphans=try {root.listFiles {f ->f.name.startsWith("community_install.id.unacknowledged-")}}catch(e:SecurityException){return InstallationRead.Unreadable}
                ?: return InstallationRead.Unreadable
            if(orphans.isNotEmpty())return InstallationRead.Corrupt
            return InstallationRead.Absent
        }
        committed as com.fentanest.app_file_storage.ExistingPeek.Committed
        return InstallationRead.Present(committed.bytes.toString(Charsets.UTF_8),committed.source,committed.pendingNew,(marker as? com.fentanest.app_file_storage.MarkerPeek.Ok)?.phase)
    }
    /** Channel projection of [inspectExisting] for the Dart read port
     * (InstallationIdentityPort.inspectExisting, method `inspectExistingInstallation`). No copy of the read:
     * every outcome keeps its own status; Corrupt/LockUnavailable are distinct and never Present/Absent. */
    fun channelReply(read:InstallationRead):Map<String,Any?> = when(read) {
        is InstallationRead.Present -> mapOf("status" to "present","installId" to read.id)
        InstallationRead.Absent -> mapOf("status" to "absent")
        InstallationRead.Unreadable -> mapOf("status" to "unreadable")
        InstallationRead.Corrupt -> mapOf("status" to "corrupt")
        InstallationRead.LockUnavailable -> mapOf("status" to "lockUnavailable")
    }
    /** CREATION-SCOPE §2 (F2) D228 adoption boundary: the installation ID is allocated if absent and reused if
     * present, under community_install.lock ([id]). Only a strict Absent read allocates; Unreadable/Corrupt/
     * LockUnavailable are returned as read (never repaired here). After allocation the strict read is taken
     * again and returned, so the caller only ever sees a committed Present value. */
    fun ensureForAdoption(context:Context):InstallationRead {
        val read=inspectExisting(context)
        if(read!=InstallationRead.Absent)return read
        id(context)
        return inspectExisting(context)
    }
    @Synchronized fun id(context:Context):String {
        val root=context.noBackupFilesDir.canonicalFile
        NativeFileLocks.acquire(root,"community_install.lock").use {descriptor->
            val held=descriptor.stateProof()
            val file=NativeStorage.checkedState(context,File(root,"community_install.id").path,held)
            fun validate(bytes:ByteArray) { UUID.fromString(bytes.toString(Charsets.UTF_8)) }
            file.read(::validate)?.let { return UUID.fromString(it.toString(Charsets.UTF_8)).toString() }
            val id=UUID.randomUUID().toString()
            NativeStorage.commitState(file,id.toByteArray(Charsets.UTF_8),::validate)
            return id
        }
    }
}
