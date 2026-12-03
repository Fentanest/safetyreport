package com.fentanest.community_attestation

import com.fentanest.app_file_storage.TransferQuarantine
import java.io.File
import java.io.FileOutputStream
import org.junit.Test
import org.junit.runner.JUnitCore
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/** Adds v2 write checkpoints to the original product-channel host. The stock host and tests use their original hooks. */
object SharingRestartV2ProcessMain {
    @JvmStatic fun main(args: Array<String>) {
        require(args.size == 2)
        System.setProperty("recovery.host.root", File(args[0]).absolutePath)
        System.setProperty("recovery.host.artifact", File(args[1]).absolutePath)
        System.setOut(System.err)
        val result = JUnitCore().run(SharingRestartV2ProcessHost::class.java)
        if (!result.wasSuccessful()) result.failures.forEach { System.err.println(it.trace) }
        kotlin.system.exitProcess(if (result.wasSuccessful()) 0 else 1)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SharingRestartV2ProcessHost {
    @Test fun serve() {
        val point = System.getenv("SR_V4_CUT")
        val request = Class.forName("com.fentanest.app_file_storage.RestartRequest")
            .getDeclaredField("writeStepForTest").apply { isAccessible = true }
        val history = TransferQuarantine::class.java.getDeclaredField("historyStepForTest")
            .apply { isAccessible = true }
        val marker = System.getenv("SR_V4_CUT_OUT")
        val checkpoint: (String) -> Unit = { reached ->
            if (reached == point) {
                val pid = File("/proc/self").canonicalFile.name
                FileOutputStream(checkNotNull(marker)).use { out ->
                    out.write("$reached\n$pid\n".toByteArray())
                    out.fd.sync()
                }
                Runtime.getRuntime().halt(82)
            }
        }
        request.set(null, checkpoint)
        history.set(null, checkpoint)
        try {
            ControlRecoveryNativeHostFixture().serve()
        } finally {
            request.set(null, null)
            history.set(null, null)
        }
    }
}
