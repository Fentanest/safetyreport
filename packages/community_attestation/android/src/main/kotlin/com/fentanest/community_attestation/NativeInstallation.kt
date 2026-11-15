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
    fun inspectExisting(context:Context):InstallationRead = throw UnsupportedOperationException("D241 not implemented")
    @Synchronized fun id(context:Context):String {
        val root=context.noBackupFilesDir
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
