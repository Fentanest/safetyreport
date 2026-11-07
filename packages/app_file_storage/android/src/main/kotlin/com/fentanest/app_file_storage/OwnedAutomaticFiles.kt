package com.fentanest.app_file_storage

import android.content.Context
import android.system.Os
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

/** Explicit, installation-local ownership proof for two automatic CSV slots.
 * Never infer ownership from a public filename, package UID or readable bytes.
 * Called under PublicFiles' folder lock. A precommitted candidate fingerprint
 * makes rename the last fallible operation; a failed rename still owns the old
 * fingerprint. Unknown/modified/prior-installation files are never replaced.
 */
internal object OwnedAutomaticFiles {
    fun validate(directory: String, filename: String) {
        require(Regex("^Documents/mysafetyreport(-staging)?/sunwi/$").matches(directory))
        require(filename in setOf("sunwi_category_all_latest.csv", "sunwi_category_top5_latest.csv"))
    }

    private fun fingerprint(file: File): JSONObject {
        val stat = Os.lstat(file.path)
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) { val n = input.read(buffer); if (n < 0) break; digest.update(buffer, 0, n) }
        }
        return JSONObject().put("device", stat.st_dev).put("inode", stat.st_ino)
            .put("size", file.length()).put("sha256", digest.digest().joinToString("") { "%02x".format(it) })
    }

    private fun record(context: Context, target: File): File {
        val id = MessageDigest.getInstance("SHA-256").digest(target.path.toByteArray())
            .joinToString("") { "%02x".format(it) }
        return File(PrivateFiles.ensureDirectory(context, File(context.noBackupFilesDir, "automatic-public-ownership").path), "$id.json")
    }

    fun prepare(context: Context, target: File, temporary: File): () -> Unit {
        require(!StoragePaths.isLink(target))
        val record = record(context, target)
        val old = if (target.exists()) {
            require(target.isFile)
            val current = fingerprint(target)
            val proof = if (record.isFile) JSONObject(record.readText()) else error("앱이 만든 자동 파일인지 확인하지 못했어요.")
            require(proof.getString("path") == target.path && proof.getInt("version") == 1)
            val fingerprints = proof.getJSONArray("candidates")
            require((0 until fingerprints.length()).any { fingerprints.getJSONObject(it).toString() == current.toString() }) {
                "다른 파일을 덮어쓰지 않았어요."
            }
            current
        } else null
        val candidates = JSONArray().apply { if (old != null) put(old); put(fingerprint(temporary)) }
        PrivateFiles.write(context, record.path, JSONObject().put("version", 1).put("path", target.path)
            .put("candidates", candidates).toString().toByteArray(), false)
        // Recheck immediately before the atomic rename, after potentially slow
        // fsync/registry IO. External actors are outside our lock (documented).
        return {
            require(!StoragePaths.isLink(target))
            if (old == null) check(!target.exists()) else check(target.isFile && fingerprint(target).toString() == old.toString())
        }
    }
}
