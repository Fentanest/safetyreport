package com.fentanest.app_file_storage

import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ApplicationInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
class OwnerTransferTrustedRootAliasTest {
    @Test fun trustedRootAliasKeepsAbsentChildAndRejectsDescendantLink() {
        val data = Files.createTempDirectory("owner-root-alias").toFile()
        try {
            val root = File(data, "no_backup").also { it.mkdirs() }
            File(data, "databases").mkdirs()
            val alias = File(data, "os-spelling-no-backup")
            Files.createSymbolicLink(alias.toPath(), root.toPath())
            val base = RuntimeEnvironment.getApplication()
            val app = object : ContextWrapper(base) {
                override fun getApplicationContext(): Context = this
                override fun getNoBackupFilesDir() = alias
                override fun getApplicationInfo() = ApplicationInfo(base.applicationInfo).apply { dataDir = data.path }
            }
            val scope = File(root, "creation-scope")
            assertEquals(TransferRead.ABSENT, OwnerTransferEvidence.creationRecordFamily(app))
            assertFalse(scope.exists())
            val outside = File(data, "outside").also { it.mkdirs() }
            Files.createSymbolicLink(scope.toPath(), outside.toPath())
            try {
                assertEquals(TransferRead.UNREADABLE, OwnerTransferEvidence.creationRecordFamily(app))
            } finally {
                Files.delete(scope.toPath())
            }
        } finally {
            data.deleteRecursively()
        }
    }
}
