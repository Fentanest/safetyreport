package com.fentanest.community_attestation

import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Native cases 48/55/57 (D221 K2): actual recovery-host OS processes driven by
 * test/native/android_campaign_host/recovery_native_cases_actor.py through the product's channel entry points.
 * Like case 51 the JUnit side only forwards the contract action and args; no expected value enters the actor. */
internal class RecoveryNativeCasesGoldenDriver(private val caseId:Long):AutoCloseable {
    private val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"test/native/android_campaign_host/recovery_native_cases_actor.py").isFile}
    private val log=File.createTempFile("actual-recovery-case$caseId-",".log")
    private val reader=Executors.newSingleThreadExecutor()
    private val process:Process
    private val output:java.io.BufferedReader
    init {
        CampaignHostArtifact.requireCurrent(root,File(root,".agent-runs/control-recovery-host"))
        process=ProcessBuilder("python3",File(root,"test/native/android_campaign_host/recovery_native_cases_actor.py").path).directory(root).redirectError(log).start()
        output=process.inputStream.bufferedReader()
    }
    fun act(action:String,args:JSONObject):JSONObject {
        process.outputStream.write((obj("action" to action,"args" to args).toString()+"\n").toByteArray());process.outputStream.flush()
        // Case 48's first step is the whole kill matrix: 17 cuts, each an actual killed host plus an actual restarted
        // host (about 10 minutes on this PC under load ~30). This wait sizes the harness to that work; it does not
        // decide any result (a cut that is never reached fails inside the actor).
        val line=reader.submit<String?> {output.readLine()}.get(60,TimeUnit.MINUTES)
        check(line!=null){"actual case$caseId child failed: ${log.readText().takeLast(4000)}"}
        return JSONObject(line).also {result ->
            File(root,".agent-runs/native-case$caseId-observations.jsonl").appendText(obj("action" to action,"observed" to result).toString()+"\n")
        }
    }
    override fun close() {
        process.outputStream.close()
        if(!process.waitFor(5,TimeUnit.MINUTES))process.destroyForcibly()
        reader.shutdownNow();output.close()
        check(process.waitFor(10,TimeUnit.SECONDS) && process.exitValue()==0){"actual case$caseId executor failed: ${log.readText().takeLast(4000)}"}
        log.delete()
    }
}
