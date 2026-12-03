package com.fentanest.app_file_storage

import android.content.Context
import java.io.File

/**
 * The OWNER part of the F6 T2 decisive evidence ([OwnerTransferReader]), installed by [AppFileStoragePlugin] at
 * engine attach — before any `transferEvidence` call can reach [TransferQuarantine.evidence]. Before D274-O3 no
 * product code installed a reader, so these values were `unreadable` on every phone.
 *
 * Every read is strict and read-only: nothing is created, repaired or renamed; a read failure is UNREADABLE,
 * never ABSENT.
 */
object OwnerTransferEvidence : OwnerTransferReader {
    fun install() { OwnerTransfer.reader = this }

    private val recordFamilySuffixes = listOf(
        CreationScopeRecord.RECORD_SUFFIX, CreationScopeRecord.TMP_SUFFIX, CreationScopeRecord.BAK_SUFFIX,
    )

    /**
     * The OWNER creation record family of THE community store (CREATION-SCOPE T2 decisive set; design §8):
     * `no_backup/creation-scope/<key>.creation-record.json` + `.tmp` + `.bak`, key = SHA-256 of the canonical
     * `databases/community.db` path (the Dart [CreationScopeRecord] rule). Presence is proved by listing the
     * folder (as Dart `slotExists`): a listed name that is not a plain file is unreadable. Without a `databases/`
     * folder no key can be fixed: only a folder with no record family file at all is absent.
     */
    override fun creationRecordFamily(context: Context): TransferRead = try {
        // Resolve the OS-supplied root spelling, never the record directory
        // below it. An absent child under a trusted alias is still absent.
        val configured = CreationScopeRecord.root(context)
        val scope = File(checkNotNull(configured.parentFile).canonicalFile, configured.name)
        when {
            StoragePaths.isLink(scope) -> TransferRead.UNREADABLE
            !scope.exists() -> TransferRead.ABSENT
            !scope.isDirectory -> TransferRead.UNREADABLE
            else -> {
                val names = (scope.list() ?: throw java.io.IOException("creation scope inventory")).toSet()
                val databases = File(TransferQuarantine.dataRoot(context), "databases")
                if (!databases.exists() && !StoragePaths.isLink(databases)) {
                    if (names.none { n -> recordFamilySuffixes.any { n.endsWith(it) } }) TransferRead.ABSENT else TransferRead.UNREADABLE
                } else {
                    val key = CreationScopeRecord.keyFor(CreationScopeRecord.canonicalize(File(databases, "community.db").path))
                    val present = recordFamilySuffixes.map { key + it }.filter { it in names }
                    when {
                        present.any { val f = File(scope, it); StoragePaths.isLink(f) || !f.isFile } -> TransferRead.UNREADABLE
                        present.isEmpty() -> TransferRead.ABSENT
                        else -> TransferRead.PRESENT
                    }
                }
            }
        }
    } catch (_: Exception) { TransferRead.UNREADABLE }
}
