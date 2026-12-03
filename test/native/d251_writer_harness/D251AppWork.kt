package com.fentanest.mysafetyreport

import android.app.Application
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import com.fentanest.community_attestation.CommunityBackgroundWorker
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.JUnitCore
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.util.ReflectionHelpers
import java.io.File
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.PrintStream
import java.util.concurrent.TimeUnit
import kotlin.system.exitProcess

object D251AppWorkMain {
    @JvmStatic fun main(args: Array<String>) {
        System.setProperty("d251.root", args.single())
        System.setOut(System.err)
        val result = JUnitCore.runClasses(D251AppWork::class.java)
        result.failures.forEach { System.err.println(it.trace) }
        exitProcess(if (result.wasSuccessful()) 0 else 1)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE, application = Application::class)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class D251AppWork {
    @Test fun register() {
        val install = File(checkNotNull(System.getProperty("d251.root"))).absoluteFile
        val app = RuntimeEnvironment.getApplication()
        val loaded = ReflectionHelpers.getField<Any>(app.baseContext, "mPackageInfo")
        for (field in listOf("mDataDirFile", "mCredentialProtectedDataDirFile", "mDeviceProtectedDataDirFile")) {
            ReflectionHelpers.setField(loaded, field, install)
        }
        ReflectionHelpers.setField(loaded, "mDataDir", install.path)
        app.applicationInfo.dataDir = install.path
        check(app.noBackupFilesDir.parentFile == install)
        WorkManager.initialize(app, Configuration.Builder().setClock { 1_767_225_600_000L }.build())
        val manager = WorkManager.getInstance(app) as WorkManagerImpl
        try {
            val login = CommunityBackgroundWorker.schedule(
                app, "standalone-daily-login-check", "standaloneDailyLoginCheck",
                86_400_000L, 21_600_000L, "keep", true,
            )
            check(login["registered"] == true)
            NotificationWork.schedule(app)
            val jobs = listOf("standalone-daily-login-check", "notification-processing",
                "notification-processing-recovery").associateWith { name ->
                manager.getWorkInfosForUniqueWork(name).get(20, TimeUnit.SECONDS).single().id.toString()
            }
            PrintStream(FileOutputStream(FileDescriptor.out), true, "UTF-8").println(JSONObject(jobs))
        } finally {
            manager.workDatabase.close()
        }
    }
}
