package com.fentanest.app_file_storage

import android.content.Context
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Linked by the isolated activity to verify that this library selected b18Debug. */
object B18StorageVariant {
    fun marker(): String = "SR_B18_STORAGE_VARIANT_V1"

    fun observe(step: (String) -> Unit) {
        TransferQuarantine.historyStepForTest = step
        TransferQuarantine.beginStepForTest = { step("transfer_begin_$it") }
        TransferQuarantine.moveStepForTest = { step("transfer_move_$it") }
    }

    /** Lay down the obstruction after the writer publishes the ordinary T2 manifest. */
    fun blockTransferKeyWrite(app: Context): String {
        val root = TransferQuarantine.namespace(app)
        val dir = checkNotNull(root.listFiles()).single()
        val id = dir.name
        check(UUID.fromString(id).toString() == id && dir.parentFile == root && dir.canonicalFile == dir)
        val manifest = TransferQuarantine.parse(File(dir, "manifest.json").readText(), id)
        check(manifest.getString("route") == "decisiveAbsent")
        check(manifest.getString("content") == "sharedFiles" && manifest.getString("state") == "moving")
        val blocker = File(dir, "keys.json.tmp")
        check(blocker.mkdir())
        check(OsConstants.S_ISDIR(Os.lstat(blocker.path).st_mode))
        try {
            val fd = Os.open(blocker.path, OsConstants.O_RDWR or OsConstants.O_NOFOLLOW, 0)
            Os.close(fd)
            error("B18 obstruction accepted a write open")
        } catch (failure: ErrnoException) {
            check(failure.errno == OsConstants.EISDIR) { "Expected EISDIR, got ${failure.errno}" }
        }
        return id
    }

    fun genesisPermitted(app: Context): Boolean = TransferQuarantine.completeUserRestart(app)

    fun completedTransferId(app: Context): String? {
        val root = TransferQuarantine.namespace(app)
        if (!root.exists()) return null
        val dirs = checkNotNull(root.listFiles()).filter { !it.name.startsWith(".") }
        if (dirs.isEmpty()) return null
        val dir = dirs.single()
        val id = dir.name
        check(UUID.fromString(id).toString() == id && dir.parentFile == root && dir.canonicalFile == dir)
        val manifest = TransferQuarantine.parse(File(dir, "manifest.json").readText(), id)
        check(manifest.getString("route") == "decisiveAbsent")
        return id.takeIf { manifest.getString("state") == "complete" }
    }

    /** Legacy format-1 comparison seeds only. The format-2 cases use the normal request and intake paths. */
    fun seedLegacyManifest(app: Context, moveControl: Boolean) {
        val id = UUID.randomUUID().toString()
        val dir = File(TransferQuarantine.namespace(app), id)
        val relative = if (moveControl) "no_backup/campaign_control_v1.db" else "databases/community.db"
        val source = File(app.applicationInfo.dataDir, relative)
        val saved = File(dir, "files/$relative")
        check(source.parentFile!!.isDirectory || source.parentFile!!.mkdirs())
        check(saved.parentFile!!.mkdirs())
        if (!moveControl) {
            check(source.createNewFile())
            write(source, "SR_B18_LEGACY_ORIGINAL_V1\n".toByteArray())
        }
        check(source.isFile)
        check(listOf("-wal", "-shm", "-journal").none { File(source.path + it).exists() })
        check(source.renameTo(saved))
        val entry = JSONObject().put("path", relative).put("moveAs", relative)
            .put("bytes", saved.length()).put("sha256", sha(saved))
        val keys = File(dir, "keys.json")
        write(keys, """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray())
        val manifest = JSONObject().put("formatVersion", 1).put("quarantineId", id)
            .put("route", "userRestart").put("content", "sharedFiles").put("reason", "user_confirmed_restart")
            .put("state", "complete").put("files", JSONArray().put(entry))
            .put("sharedDbIncarnation", JSONObject.NULL).put("keys", JSONObject().put("file", keys.name).put("sha256", sha(keys)))
            .put("createdAtMs", System.currentTimeMillis())
        TransferQuarantine.parse(manifest.toString(), id)
        write(File(dir, "manifest.json"), manifest.toString().toByteArray())
        check(genesisPermitted(app) == moveControl)
    }

    private fun write(file: File, bytes: ByteArray) = FileOutputStream(file).use {
        it.write(bytes)
        it.fd.sync()
    }

    private fun sha(file: File) = MessageDigest.getInstance("SHA-256").digest(file.readBytes())
        .joinToString("") { "%02x".format(it) }
}
