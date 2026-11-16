package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import com.fentanest.app_file_storage.ContextFileStorage

@RunWith(RobolectricTestRunner::class)
@Config(application=Application::class,sdk=[28])
class StagingStorageContextTest {
    // StagingStorageContext creates its directories through ContextFileStorage.ensureDirectory (f4a1b93f moved the
    // former ensureStagingDirectory there). The check-then-mkdirs race itself is exercised for real by
    // freshDirectoriesAreSafeAcrossConcurrentEngines below (12 engines x 80 rounds on fresh directories).
    private fun stagingRoot(app:Application)=File(File(app.applicationInfo.dataDir),"app_staging_runtime")
    @Test fun directoryAnotherEngineAlreadyCreatedIsAccepted() {
        val app=RuntimeEnvironment.getApplication()
        val path=File(stagingRoot(app),"race-${java.util.UUID.randomUUID()}")
        check(path.mkdirs())
        val created=ContextFileStorage.ensureDirectory(app,path)
        assertEquals(path.canonicalPath,created.canonicalPath)
        assertTrue(created.isDirectory)
    }
    @Test fun regularFileCannotMasqueradeAsDirectory() {
        val app=RuntimeEnvironment.getApplication()
        val path=File(stagingRoot(app),"collision-${java.util.UUID.randomUUID()}")
        path.parentFile!!.mkdirs()
        path.writeText("synthetic")
        val error=assertThrows(IllegalStateException::class.java){ContextFileStorage.ensureDirectory(app,path)}
        assertEquals("staging_directory_unavailable",error.message)
        assertEquals("synthetic",path.readText())
    }
    @Test fun freshDirectoriesAreSafeAcrossConcurrentEngines() {
        val production=RuntimeEnvironment.getApplication()
        val root=File(production.applicationInfo.dataDir,"app_staging_runtime")
        val pool=java.util.concurrent.Executors.newFixedThreadPool(12)
        try {
            repeat(80) {
                root.deleteRecursively()
                val start=java.util.concurrent.CountDownLatch(1)
                val futures=(0 until 12).map { n->pool.submit<java.io.File> {
                    start.await()
                    val stage=StagingStorageContext(production)
                    when(n%3) {0->stage.getDatabasePath("androidx.work.workdb").parentFile!!;1->stage.filesDir;else->stage.noBackupFilesDir}
                }}
                start.countDown()
                futures.forEach {assertTrue(it.get(10,java.util.concurrent.TimeUnit.SECONDS).isDirectory)}
            }
        } finally {pool.shutdownNow()}
    }
    @Test fun stagingCannotReadOrModifyProductionPreferencesFilesOrDatabase() {
        val production=RuntimeEnvironment.getApplication()
        production.getSharedPreferences("FlutterSharedPreferences",Context.MODE_PRIVATE).edit().putString("flutter.owner","production-marker").commit()
        production.getSharedPreferences("FlutterSecureStorage",Context.MODE_PRIVATE).edit().putString("cipher","production-token-marker").commit()
        val original=File(production.filesDir,"raw.json").apply {writeText("production-raw-marker")}
        production.openOrCreateDatabase("scope.db",0,null).use {it.execSQL("CREATE TABLE IF NOT EXISTS reports(value TEXT)");it.execSQL("INSERT INTO reports VALUES('production-row')")}
        val before=production.getDatabasePath("scope.db").readBytes()
        val stage=StagingStorageContext(production)
        assertFalse(stage.getSharedPreferences("FlutterSharedPreferences",0).contains("flutter.owner"))
        assertFalse(stage.getSharedPreferences("FlutterSecureStorage",0).contains("cipher"))
        assertFalse(File(stage.filesDir,"raw.json").exists())
        assertNotEquals(production.getDatabasePath("scope.db").canonicalPath,stage.getDatabasePath("scope.db").canonicalPath)
        stage.openOrCreateDatabase("scope.db",0,null).use {it.execSQL("CREATE TABLE reports(value TEXT)");it.execSQL("INSERT INTO reports VALUES('synthetic-row')")}
        stage.getSharedPreferences("FlutterSharedPreferences",0).edit().putString("flutter.owner","staging-owner").commit()
        File(stage.filesDir,"raw.json").writeText("synthetic-raw")
        assertEquals("production-marker",production.getSharedPreferences("FlutterSharedPreferences",0).getString("flutter.owner",null))
        assertEquals("production-token-marker",production.getSharedPreferences("FlutterSecureStorage",0).getString("cipher",null))
        assertEquals("production-raw-marker",original.readText())
        assertArrayEquals(before,production.getDatabasePath("scope.db").readBytes())
        assertThrows(IllegalArgumentException::class.java){stage.getDatabasePath(production.getDatabasePath("scope.db").path)}
    }
    @Test fun scopedSecureRecoveryNeverClearsProductionCipherStorage() {
        val production=RuntimeEnvironment.getApplication()
        production.getSharedPreferences("FlutterSecureStorage",0).edit().putString("cipher","keep-production").commit()
        val stage=StagingStorageContext(production)
        stage.getSharedPreferences("staging",0).edit().putString("cipher","remove-staging").commit()
        // The staging build's secure-storage namespace (lib/services/app_storage_scope.dart appSecureStorageNamespace).
        assertTrue(SecureStorageRecovery.reset(stage,"staging"))
        assertFalse(stage.getSharedPreferences("staging",0).contains("cipher"))
        assertEquals("keep-production",production.getSharedPreferences("FlutterSecureStorage",0).getString("cipher",null))
    }
}
