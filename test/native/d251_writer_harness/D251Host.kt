package com.fentanest.community_attestation

import android.os.Looper
import androidx.work.Configuration
import androidx.work.Data
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import androidx.work.testing.TestListenableWorkerBuilder
import org.json.JSONObject
import io.flutter.plugin.common.MethodCall
import org.junit.Test
import org.junit.runner.JUnitCore
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import org.robolectric.util.ReflectionHelpers
import java.io.File
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.PrintStream
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.system.exitProcess

object D251Main {
    @JvmStatic fun main(args: Array<String>) {
        require(args.size == 4)
        listOf("root", "mode", "version", "versionCode").zip(args).forEach { (key, value) ->
            System.setProperty("d251.$key", value)
        }
        System.setOut(System.err)
        val result = JUnitCore.runClasses(D251Host::class.java)
        result.failures.forEach { System.err.println(it.trace) }
        exitProcess(if (result.wasSuccessful()) 0 else 1)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class D251Host {
    private val install = File(System.getProperty("d251.root")).absoluteFile
    private val version = System.getProperty("d251.version")
    private val versionCode = System.getProperty("d251.versionCode").toInt()
    private val app get() = RuntimeEnvironment.getApplication()
    private val root get() = app.noBackupFilesDir
    private val out = PrintStream(FileOutputStream(FileDescriptor.out), true, "UTF-8")

    @Test fun run() {
        val mode = System.getProperty("d251.mode") ?: return
        configureApp()
        installStorageHostIo()
        if (mode !in setOf("bridge", "register", "login-after", "login-exception", "age13",
                "age14")) {
            val reader = AttestationRuntime.Companion.javaClass.methods.single {
                it.name.substringBefore('$') == "forRecoveryInventory"
            }
            val runtime = reader.invoke(AttestationRuntime.Companion, app) as AttestationRuntime
            runtime.inspectionKeyStoreForTest = {
                java.security.KeyStore.getInstance("JKS").apply { load(null, null) }
            }
        }
        val response = when (mode) {
            "register" -> register()
            "login-exception" -> workerEngineFailure()
            "login-after" -> JSONObject().also {
                CommunityBackgroundWorker.record(app, task, RUN, "executed")
            }
            "observe", "get-observe", "lose-unbound" -> {
                val first = if (mode != "observe") get() else null
                if (mode == "lose-unbound") {
                    check(first?.optString("code") == "HEALTHY")
                    val opened = checkNotNull(ledger())
                    check(!opened.v2Transaction { checkNotNull(opened.v2Read("control", "1")).has("boundDbUuid") })
                }
                JSONObject().put("firstGet", first ?: JSONObject.NULL)
                    .put("observation", if (mode == "lose-unbound") JSONObject.NULL else observe())
            }
            "get" -> get()
            "bridge" -> bridge()
            "crash-before-pin" -> crashBeforePin()
            "inventory", "product-bridge" -> targetOnly(mode)
            "age13" -> cleanup(13)
            "age14" -> cleanup(14)
            "port-first", "get-first", "observe-first", "restart" -> target(mode)
            else -> error("Unknown mode $mode")
        }
        ledger()?.db?.close()
        out.println(response)
    }

    private fun configureApp() {
        // Use Android's own ContextImpl and SharedPreferencesImpl against the same private
        // directory across JVMs. Merely overriding ContextWrapper.getNoBackupFilesDir
        // would leave Room and Android's preferences behind in Robolectric's cache.
        check(install.isDirectory || install.mkdirs())
        val base = app.baseContext
        val loaded = ReflectionHelpers.getField<Any>(base, "mPackageInfo")
        for (field in listOf("mDataDirFile", "mCredentialProtectedDataDirFile", "mDeviceProtectedDataDirFile")) {
            ReflectionHelpers.setField(loaded, field, install)
        }
        ReflectionHelpers.setField(loaded, "mDataDir", install.path)
        app.applicationInfo.dataDir = install.path
        ShadowApplication.setProcessName(app.packageName)
        val pkg = app.packageManager.getPackageInfo(app.packageName, 0)
        pkg.versionName = version
        pkg.setLongVersionCode(versionCode.toLong())
        shadowOf(app.packageManager).installPackage(pkg)
        check(root.parentFile == install && app.getDatabasePath("community.db").parentFile.parentFile == install)
        check(app.packageManager.getPackageInfo(app.packageName, 0).longVersionCode == versionCode.toLong())
    }

    private val task = "standaloneDailyLoginCheck"
    private val unique = "standalone-daily-login-check"

    private fun register(): JSONObject {
        val config = Configuration.Builder().setClock { START }.build()
        WorkManager.initialize(app, config)
        val manager = WorkManager.getInstance(app) as WorkManagerImpl
        try {
            val result = CommunityBackgroundWorker.schedule(app, unique, task, 86_400_000L, 21_600_000L, "keep", true)
            check(result["registered"] == true)
            check(File(root, "androidx.work.workdb").isFile)
            check(File(install, "shared_prefs/community_native_work.xml").isFile)
            return JSONObject(result)
        } finally {
            manager.workDatabase.close()
        }
    }

    private fun workerEngineFailure(): JSONObject {
        // Failure at the worker's existing Flutter engine factory seam, before Dart's body.
        CommunityBackgroundWorker.engineFactoryForTest = { throw IllegalStateException("host pre-body exception") }
        val worker = TestListenableWorkerBuilder<CommunityBackgroundWorker>(app)
            .setId(UUID.fromString(RUN))
            .setInputData(Data.Builder().putString("task", task).build())
            .build()
        val result = worker.startWork()
        val looper = shadowOf(Looper.getMainLooper())
        repeat(100) {
            if (!result.isDone) {
                looper.idle()
                Thread.sleep(10)
            }
        }
        return JSONObject().put("workerResult", result.get(10, TimeUnit.SECONDS).javaClass.simpleName)
            .put("prefsStatus", JSONObject(CommunityBackgroundWorker.status(app)))
    }

    private fun store(time: Long): NativeWorkLogStore =
        NativeWorkLogStore(File(root, "work_logs"),
            JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() }),
            now = { time }, installId = NativeInstallation.id(app), context = app)

    private fun cleanup(days: Int): JSONObject {
        val dates = store(START + days * 86_400_000L).dates(RUN)
        return JSONObject().put("dates", dates)
    }

    private fun bridge(): JSONObject {
        val writer by lazy { store(START) }
        var calls = 0
        System.`in`.bufferedReader().useLines { lines ->
            lines.forEach { line ->
                val call = JSONObject(line)
                val args = call.getJSONObject("args")
                val result: Any? = when (call.getString("method")) {
                    "ensureInstallationForAdoption" -> JSONObject(
                        NativeInstallation.channelReply(NativeInstallation.ensureForAdoption(app)))
                    "recordLogin" -> CommunityBackgroundWorker.record(app, task, RUN, args.getString("outcome"))
                    "workLogBegin", "workLogFinish" -> CommunityAttestationPlugin.dispatchWorkLog(
                        MethodCall(call.getString("method"), codec(args)), writer, version, RUN)
                    "workLogDates" -> writer.dates(args.optString("owner_user_id"))
                    "workLogMetadata" -> JSONObject(writer.metadata(args.optString("owner_user_id")))
                    else -> error("Unknown work log bridge call")
                }
                calls++
                out.println(JSONObject().put("result", if (result == Unit) JSONObject.NULL else JSONObject.wrap(result)))
            }
        }
        return JSONObject().put("calls", calls)
    }

    private fun targetOnly(mode: String): JSONObject =
        Class.forName("com.fentanest.community_attestation.D251Target")
            .getMethod("run", android.content.Context::class.java, String::class.java, PrintStream::class.java)
            .invoke(null, app, mode, out) as JSONObject

    private fun crashBeforePin(): JSONObject {
        val setter = ControlRecoveryIo.Companion.javaClass.methods.single {
            it.name.substringBefore('$') == "setProcessCutForTest"
        }
        val cut: (String) -> Unit = { point ->
            if (point == "pin_written") {
                out.println(JSONObject().put("cut", point))
                Runtime.getRuntime().halt(86)
            }
        }
        setter.invoke(ControlRecoveryIo.Companion, cut)
        return get()
    }

    private fun observe(): JSONObject = controlResult {
        CampaignControl.recover(app, NativeCompletionSession.engine(),
            JSONObject().put("protocol", 2).put("action", "observe"))
    }

    private fun ledger(): CampaignLedger? = ReflectionHelpers.getStaticField(CampaignControl::class.java, "instance")

    private fun get(): JSONObject = controlResult {
        val ledger = CampaignControl.get(app)
        val row = ledger.v2Transaction { checkNotNull(ledger.v2Read("control", "1")) }
        JSONObject().put("code", "HEALTHY").put("health", row.opt("health"))
            .put("ledgerEpoch", row.opt("ledgerEpoch")).put("boundDbUuid", row.opt("boundDbUuid"))
    }

    private fun controlResult(block: () -> JSONObject): JSONObject =
        try { block() } catch (e: ControlError) { JSONObject().put("code", e.code) }

    private fun target(mode: String): JSONObject {
        val operations = when (mode) {
            "port-first" -> listOf("port", "observe", "get")
            "get-first" -> listOf("get")
            "observe-first" -> listOf("observe")
            "restart" -> listOf("get", "port")
            else -> error("Unknown target mode $mode")
        }
        val trace = org.json.JSONArray()
        for (operation in operations) {
            val result = when (operation) {
                "observe" -> observe()
                "get" -> get()
                "port" -> targetOnly("port")
                else -> error("Unknown operation $operation")
            }
            trace.put(JSONObject().put("operation", operation).put("result", result)
                .put("pinExists", File(root, "native_origin_audit_v1.json").isFile)
                .put("journalExists", File(root, "campaign_control_recovery_v1.json").isFile))
        }
        val binding = if (mode == "get-first" || mode == "port-first") bind() else JSONObject.NULL
        return JSONObject().put("steps", trace).put("bind", binding)
    }

    private fun bind(): JSONObject {
        val ledger = ledger() ?: return JSONObject().put("stage", "get")
        val d = "7b4b1bde-ddca-48b4-8098-6eb9719510b9"
        val attachment = ledger.v2.attach(UUID.randomUUID().toString())
        fun execute(method: String, payload: JSONObject) = controlResult {
            ledger.v2.nativeRequest(attachment, method, payload)
        }
        val row = ledger.v2Transaction { checkNotNull(ledger.v2Read("control", "1")) }
        if (row.has("boundDbUuid")) return JSONObject().put("stage", "reopened").put("D", row.getString("boundDbUuid"))
        val begin = execute("beginBootstrap", JSONObject())
        val cap = begin.optString("capability")
        if (cap.isEmpty()) return JSONObject().put("stage", "beginBootstrap").put("reply", begin)
        val verified = execute("bootstrapDbVerified", JSONObject().put("capability", cap).put("dbUuid", d))
        val epoch = ledger.v2Transaction { checkNotNull(ledger.v2Read("control", "1")).getString("ledgerEpoch") }
        return JSONObject().put("stage", "bootstrapDbVerified").put("reply", verified).put("ledgerEpoch", epoch)
    }

    private companion object {
        const val RUN = "361b208d-7cf3-42a0-b3fa-1868067943ad"
        const val START = 1_767_225_600_000L // 2026-01-01T00:00:00Z
    }
}
