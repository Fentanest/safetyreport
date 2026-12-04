package com.fentanest.mysafetyreport.b18

import android.content.Context
import android.system.Os
import android.system.OsConstants
import android.util.Log
import com.fentanest.app_file_storage.B18StorageVariant
import com.fentanest.app_file_storage.PersonalLoginWork
import com.fentanest.community_attestation.B18AttestationVariant
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONObject

internal class B18Harness(private val app: Context) {
    private val pid = Os.getpid()
    private val dir = File(app.cacheDir, "b18_harness")
    private val checkpoint = File(dir, "arm.json")
    private var active = read()?.let { arm ->
        if (arm.state == "armed") {
            if (arm.pid == 0) {
                check(arm.setupPid != pid)
                arm.copy(pid = pid).also(::persist)
            } else {
                check(arm.pid == pid) { "Previous B18 PID exited before its checkpoint fired" }
                arm
            }
        } else arm
    }

    init {
        B18AttestationVariant.observe(::onStep)
        B18StorageVariant.observe(::onStep)
    }

    fun coldCase(): String? = active?.takeIf {
        it.setupPid != pid &&
            ((it.caseId.startsWith("54-") && it.state != "prepared") ||
                (it.caseId.startsWith("105-") && it.state != "prepared") ||
                (it.caseId == "51-B" && it.state == "fired"))
    }?.caseId

    fun status(): Map<String, Any?> = mapOf(
        "caseId" to active?.caseId,
        "coldCase" to coldCase(),
        "armedHere" to (active?.let { it.state == "armed" && it.pid == pid } ?: false),
        "pid" to pid,
    )

    @Synchronized
    fun prepare(caseId: String) {
        require(caseId in cases)
        check(active == null && read() == null) { "Clear B18 between independent cases" }
        val arm = Arm(caseId, UUID.randomUUID().toString(), pid, pid, "prepared")
        persist(arm)
        active = arm
        if (caseId == "105-IO-PERSONAL") {
            check(app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).edit()
                .putString(PersonalLoginWork.DEFINITION_KEY, PersonalLoginWork.DEFINITION)
                .putInt(PersonalLoginWork.SCHEMA_KEY, 1).commit())
        } else if (caseId.startsWith("51-") || caseId == "105-JOURNAL") {
            B18AttestationVariant.seedControl(app, damaged = true)
        } else if (caseId.startsWith("54-") || caseId == "105-PIN") {
            B18AttestationVariant.seedSequence(app)
            when (caseId) {
                "54-B" -> {
                    B18AttestationVariant.seedControl(app, damaged = false)
                    B18StorageVariant.seedLegacyManifest(app, moveControl = true)
                }
                "54-C1" -> B18StorageVariant.seedLegacyManifest(app, moveControl = false)
            }
        }
    }

    @Synchronized
    fun corruptAndArm(secure: B18SecureFixture) {
        val prepared = checkNotNull(active)
        check(prepared.caseId == "105-V11" && prepared.setupPid == pid && prepared.state == "prepared" && read() == prepared)
        secure.corrupt()
        arm()
    }

    @Synchronized
    fun arm() {
        val arm = checkNotNull(active)
        check(arm.setupPid == pid && arm.state == "prepared" && read() == arm)
        val next = arm.copy(
            state = if (arm.step == null) "observing" else "armed",
            pid = if (arm.caseId.startsWith("54-") || arm.caseId in coldWriterCases) 0 else pid,
        )
        persist(next)
        active = next
        Log.i(TAG, "SR_B18_ARM case=${next.caseId} pid=$pid targetPid=${next.pid} round=${next.round} step=${next.step}")
    }

    @Synchronized
    private fun onStep(step: String) {
        val arm = active ?: return
        val observe = when (arm.caseId) {
            "105-PIN" -> step in genesisSteps
            "105-JOURNAL" -> step.startsWith("journal_") || step in publishSteps || step.startsWith("directory_")
            in transferCases -> step.startsWith("transfer_")
            else -> step in if (arm.caseId.startsWith("51-")) publishSteps else genesisSteps
        }
        if (!observe) return
        val label = "case=${arm.caseId} pid=$pid step=$step round=${arm.round}"
        Log.i(TAG, "SR_B18_STEP $label")
        if (step != arm.step || arm.state != "armed" || arm.pid != pid) return
        check(read() == arm) { "B18 arm changed before callback" }
        if (arm.caseId == "105-IO" || arm.caseId == "105-IO-PERSONAL") {
            val id = B18StorageVariant.blockTransferKeyWrite(app)
            Log.i(TAG, "SR_B18_IO_BLOCKER $label quarantineId=$id file=keys.json.tmp errno=EISDIR")
            arm.copy(state = "injected").also { persist(it); active = it }
            return
        }
        if (arm.caseId == "51-C") {
            val target = File(app.noBackupFilesDir, "campaign_control_v1.db")
            val stage = File(app.noBackupFilesDir, "${target.name}.publish-stage")
            val fd = Os.open(target.path, OsConstants.O_CREAT or OsConstants.O_EXCL or
                OsConstants.O_NOFOLLOW or OsConstants.O_WRONLY, 384)
            FileOutputStream(fd).use { out ->
                out.write("SR_B18_FOREIGN_TARGET_V1\n".toByteArray())
                out.fd.sync()
            }
            syncDirectory(target.parentFile!!)
            val stat = Os.stat(target.path)
            Log.i(TAG, "SR_B18_FOREIGN $label dev=${stat.st_dev} ino=${stat.st_ino} hash=${sha(target)} stageHash=${sha(stage)}")
            arm.copy(state = "injected").also { persist(it); active = it }
            return
        }
        Log.i(TAG, "SR_B18_CUT $label")
        arm.copy(state = "fired").also { persist(it); active = it }
        Os.kill(Os.getpid(), OsConstants.SIGKILL)
        error("Returned from B18 SIGKILL")
    }

    private fun read(): Arm? = if (!checkpoint.exists()) null else JSONObject(checkpoint.readText()).let {
        Arm(it.getString("caseId"), it.getString("round"), it.getInt("setupPid"),
            it.getInt("pid"), it.getString("state")).also { arm ->
            check(it.optString("step") == arm.step.orEmpty())
        }
    }

    private fun persist(arm: Arm) {
        if (!dir.isDirectory) {
            check(dir.mkdir())
            syncDirectory(app.cacheDir)
        }
        val temp = File(dir, "arm.json.tmp")
        FileOutputStream(temp).use {
            it.write(JSONObject().put("caseId", arm.caseId).put("round", arm.round)
                .put("setupPid", arm.setupPid).put("pid", arm.pid).put("state", arm.state)
                .put("step", arm.step.orEmpty()).toString().toByteArray())
            it.fd.sync()
        }
        Os.rename(temp.path, checkpoint.path)
        syncDirectory(dir)
    }

    private fun syncDirectory(file: File) {
        val fd = Os.open(file.path, OsConstants.O_RDONLY, 0)
        try {
            check(OsConstants.S_ISDIR(Os.fstat(fd).st_mode))
            Os.fsync(fd)
        } finally {
            Os.close(fd)
        }
    }

    private fun sha(file: File) = MessageDigest.getInstance("SHA-256").digest(file.readBytes())
        .joinToString("") { "%02x".format(it) }

    private data class Arm(val caseId: String, val round: String, val setupPid: Int, val pid: Int, val state: String) {
        val step: String? get() = when (caseId) {
            "51-B" -> "publish_rename"
            "51-C" -> "candidate_publication_pinned"
            "54-A" -> "creation_committed"
            "105-MOVE" -> "transfer_move_databases/community.db"
            "105-IO", "105-IO-PERSONAL" -> "transfer_begin_committed"
            "105-PIN" -> "pin_file_synced"
            "105-JOURNAL" -> "journal_after_rename"
            else -> null
        }
    }

    private companion object {
        const val TAG = "SR_B18"
        val transferCases = setOf("105-T2", "105-MOVE", "105-IO", "105-IO-PERSONAL")
        val coldWriterCases = transferCases + "105-PIN"
        val cases = setOf("51-A", "51-B", "51-C", "54-A", "54-B", "54-C1", "54-C2",
            "105-V11", "105-PIN", "105-JOURNAL") + transferCases
        val publishSteps = setOf("candidate_publication_pinned", "publish_rename", "publish_target_sync",
            "publish_commit_target_durable", "publish_commit_published", "candidate_published")
        val genesisSteps = setOf("creation_committed", "pin_written", "pin_file_synced", "pin_moved",
            "pin_directory_synced", "genesis_started", "genesis_consumed")
    }
}
