package com.fentanest.mysafetyreport

import android.app.Activity
import android.os.Bundle
import android.util.Log
import android.util.AtomicFile
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.PrivateFiles
import com.fentanest.community_attestation.NativeInstallation
import java.io.File

/** Injected ONLY into the isolated probe APK by prepare.py, never a shipping source set. */
class FileStorageC5ProbeActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        check(packageName == "com.fentanest.mysafetyreport.v3stagingprobe")
        val action = intent.getStringExtra("case") ?: "roundtrip"
        Thread {
            try {
                val root = NativeStorage.attestationDirectory(this)
                val file = File(root,"sequence-${"c".repeat(64)}")
                NativeFileLocks.acquire(root,"runtime.lock").use { lock ->
                    check(NativeStorage.systemCallsForTest == null && NativeFileLocks.identityForTest == null)
                    val state = NativeStorage.checkedState(this,file.path,lock.stateProof())
                    fun validate(bytes:ByteArray) { check(bytes.toString(Charsets.UTF_8).toLong() > 0) }
                    when(action) {
                        "public" -> {
                            val uri=android.net.Uri.parse(intent.getStringExtra("uri") ?: error("uri required"))
                            check(uri.authority=="$packageName.exports")
                            val bytes=contentResolver.openInputStream(uri)!!.use{it.readBytes()}
                            check(org.json.JSONObject(bytes.toString(Charsets.UTF_8)).getBoolean("synthetic"))
                            Log.i("FS_C5","PASS public FileProvider canonical path real content read")
                        }
                        "roundtrip" -> {
                            val app=applicationContext
                            val installation=NativeInstallation.id(app)
                            PrivateFiles.write(app,File(app.filesDir,"c5-install.txt").path,installation.toByteArray(),false)
                            check(!file.exists()) { "fresh synthetic package required" }
                            val legacy = AtomicFile(file)
                            val output = legacy.startWrite()
                            output.write("41".toByteArray()); legacy.finishWrite(output)
                            check(state.read(::validate)!!.toString(Charsets.UTF_8) == "41")
                            NativeStorage.commitState(state,"42".toByteArray(),::validate)
                            check(legacy.openRead().use{it.readBytes()}.toString(Charsets.UTF_8)=="42")
                            check(NativeFileLocks.tryAcquire(root,"runtime.lock")==null)
                            Log.i("FS_C5","PASS roundtrip old41/new42 legacy reader + real lstat/fstat + overlap")
                        }
                        "cut" -> {
                            check(state.read(::validate)!!.toString(Charsets.UTF_8)=="42")
                            NativeStorage.withIoFaultForTest({point,target ->
                                if(point=="write_half" && target.path==file.path+".new") {
                                    Log.i("FS_C5","KILL_READY sequence half-write base42 FD held pid=${android.os.Process.myPid()}")
                                    while(true)Thread.sleep(1000)
                                }
                            }) { NativeStorage.commitState(state,"43".toByteArray(),::validate) }
                            error("cut cannot return")
                        }
                        "recover" -> {
                            val app=applicationContext
                            check(NativeInstallation.id(app)==File(app.filesDir,"c5-install.txt").readText())
                            check(state.read(::validate)!!.toString(Charsets.UTF_8)=="42")
                            check(!File(file.path+".new").exists())
                            NativeStorage.commitState(state,"43".toByteArray(),::validate)
                            check(state.read(::validate)!!.toString(Charsets.UTF_8)=="43")
                            Log.i("FS_C5","PASS kill recovery base42 -> strict next43, new cleaned, lock reacquired, installation preserved")
                        }
                        else -> error("unknown probe action")
                    }
                    lock.check()
                }
                runOnUiThread { finish() }
            } catch(e:Throwable) { Log.e("FS_C5","FAIL $action",e) }
        }.start()
    }
}
