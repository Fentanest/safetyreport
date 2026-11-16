package com.fentanest.community_attestation

import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Native case51 runs three actual Android-channel host JVMs, never a kernel restart flag. */
internal class RecoveryColdOwnerGoldenDriver:AutoCloseable {
    private val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"test/native/android_campaign_host/recovery_cold_owner_actor.py").isFile}
    private val log=File.createTempFile("actual-cold-owner-",".log")
    private val reader=Executors.newSingleThreadExecutor()
    private val process:Process
    private val output:java.io.BufferedReader
    init {
        CampaignHostArtifact.requireCurrent(root,File(root,".agent-runs/control-recovery-host"))
        process=ProcessBuilder("python3",File(root,"test/native/android_campaign_host/recovery_cold_owner_actor.py").path).directory(root).redirectError(log).start()
        output=process.inputStream.bufferedReader()
    }
    fun act(action:String,args:JSONObject):JSONObject {
        process.outputStream.write((obj("action" to action,"args" to args).toString()+"\n").toByteArray());process.outputStream.flush()
        val line=reader.submit<String?> {output.readLine()}.get(55,TimeUnit.SECONDS)
        check(line!=null){"actual case51 child failed: ${log.readText().takeLast(4000)}"}
        return JSONObject(line).also {result ->
            File(root,".agent-runs/native-case51-observations.jsonl").appendText(obj("action" to action,"observed" to result).toString()+"\n")
        }
    }
    override fun close() {
        process.outputStream.close()
        if(!process.waitFor(30,TimeUnit.SECONDS))process.destroyForcibly()
        reader.shutdownNow();output.close()
        check(process.waitFor(10,TimeUnit.SECONDS) && process.exitValue()==0){"actual case51 executor failed: ${log.readText().takeLast(4000)}"}
        log.delete()
    }
}
