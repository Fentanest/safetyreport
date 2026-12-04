package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.B18StorageVariant
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowSQLiteConnection
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class B18LegacySeedTest {
    @Test fun legacyControlCanMoveAsASingleClosedFileUnderTruncateDefault() {
        val app = RuntimeEnvironment.getApplication()
        ShadowSQLiteConnection.setDefaultJournalMode("TRUNCATE")
        val probe = File(app.cacheDir, "truncate.db")
        SQLiteDatabase.openOrCreateDatabase(probe, null).use {
            it.disableWriteAheadLogging()
            it.execSQL("CREATE TABLE probe(x INTEGER)")
        }
        val probeJournal = File(probe.path + "-journal")
        assertTrue(probeJournal.isFile)
        assertEquals(0L, probeJournal.length())

        B18AttestationVariant.seedControl(app, damaged = false)
        val main = File(app.noBackupFilesDir, "campaign_control_v1.db")
        val original = main.readBytes()
        B18StorageVariant.seedLegacyManifest(app, moveControl = true)

        val quarantine = File(app.noBackupFilesDir, "transfer-quarantine")
        val saved = File(quarantine.listFiles()!!.single(), "files/no_backup/${main.name}")
        assertArrayEquals(original, saved.readBytes())
        assertFalse(main.exists())
        assertFalse(File(main.path + "-journal").exists())
        assertTrue(B18StorageVariant.genesisPermitted(app))
    }
}
