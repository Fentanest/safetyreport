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
    class Unavailable : PublicFiles.LocationRequired()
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

    /** Positive ownership is persisted as the normal fingerprint record.
     * Only a completed, stable query proving a different owner is memoized as
     * negative. Null/empty/ambiguous metadata and exceptions remain retryable.
     */
    private fun adoptLegacy(context: Context, target: File, record: File, before: JSONObject): Boolean = try {
        val attempted = StoragePaths.within(record.parentFile!!, File(record.path + ".legacy-checked"))
        // The old byte 1 meant only "query attempted" and may have been written
        // before a transient failure. It is not proof of a negative result.
        if (attempted.isFile && attempted.length() == 1L && attempted.readBytes().contentEquals(byteArrayOf(2))) false
        else if (android.os.Build.VERSION.SDK_INT < 29) false
        else {
            val root = android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_DOCUMENTS).canonicalFile
            val parent = StoragePaths.within(root, target.parentFile!!)
            val relative = "Documents/" + parent.path.removePrefix(root.path + "/") + "/"
            validate(relative, target.name)
            val columns = arrayOf(android.provider.MediaStore.MediaColumns.OWNER_PACKAGE_NAME,
                android.provider.MediaStore.MediaColumns.RELATIVE_PATH, android.provider.MediaStore.MediaColumns.DISPLAY_NAME,
                android.provider.MediaStore.MediaColumns.DATA, android.provider.MediaStore.MediaColumns.IS_PENDING)
            val cursor = context.contentResolver.query(android.provider.MediaStore.Files.getContentUri(android.provider.MediaStore.VOLUME_EXTERNAL_PRIMARY),
                columns, "${columns[1]}=? AND ${columns[2]}=?", arrayOf(relative, target.name), null)
            // null = inconclusive, true = ours, false = confirmed other package.
            // Complete cursor consumption and close before persisting anything.
            val ours: Boolean? = cursor?.use {
                if (!it.moveToFirst()) null else {
                    val owner = it.getString(0)
                    val data = it.getString(3)
                    val path = if (data == null) null else StoragePaths.within(root, File(data))
                    val exact = it.getString(1) == relative && it.getString(2) == target.name && path == target.canonicalFile &&
                        !it.isNull(4) && it.getInt(4) == 0 && !owner.isNullOrBlank()
                    val single = !it.moveToNext()
                    if (exact && single) owner == context.packageName else null
                }
            }
            if (ours == null || fingerprint(target).toString() != before.toString()) false
            else if (!ours) {
                PrivateFiles.write(context, attempted.path, byteArrayOf(2), false)
                false
            } else {
                PrivateFiles.write(context, record.path, JSONObject().put("version", 1).put("path", target.path)
                    .put("candidates", JSONArray().put(before)).toString().toByteArray(), false)
                true
            }
        }
    } catch (_: Exception) { false }

    fun prepare(context: Context, target: File, temporary: File): () -> Unit {
        require(!StoragePaths.isLink(target))
        val record = record(context, target)
        val old = if (target.exists()) {
            require(target.isFile)
            val current = fingerprint(target)
            if (!record.isFile && !adoptLegacy(context, target, record, current)) throw Unavailable()
            val proof = JSONObject(record.readText())
            require(proof.getString("path") == target.path && proof.getInt("version") == 1)
            val fingerprints = proof.getJSONArray("candidates")
            if (!(0 until fingerprints.length()).any { fingerprints.getJSONObject(it).toString() == current.toString() }) throw Unavailable()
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
