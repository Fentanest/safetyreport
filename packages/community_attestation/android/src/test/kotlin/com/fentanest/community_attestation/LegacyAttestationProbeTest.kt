package com.fentanest.community_attestation

import androidx.room.Room
import androidx.work.Data
import androidx.work.WorkInfo
import androidx.work.impl.WorkDatabase
import androidx.work.impl.model.WorkName
import androidx.work.impl.model.WorkSpec
import androidx.work.impl.model.WorkTag
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.SharedHistoryCandidate
import com.fentanest.community_attestation.LegacyAttestationProbe.State
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class LegacyAttestationProbeTest {
    private val attempt = "11111111-1111-4111-8111-111111111111"
    private val other = "22222222-2222-4222-8222-222222222222"
    private val owner = "33333333-3333-4333-8333-333333333333"
    private val install = "44444444-4444-4444-8444-444444444444"
    private val healthId = "55555555-5555-4555-8555-555555555555"
    private val batchId = "66666666-6666-4666-8666-666666666666"
    private val time = "2026-12-02T00:00:00.000Z"

    private fun RestartControlPortTest.World.slot(name: String) = File(app.filesDir, "attestation_spike.$name")

    private fun RestartControlPortTest.World.workId(id: String = attempt) {
        val dir = File(data, "shared_prefs").also { it.mkdirs() }
        File(dir, "attestation_spike.xml").writeText(
            "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n<string name=\"work_id\">$id</string>\n</map>\n",
        )
        // The legacy audit still reads SharedPreferences. The v2 proof uses the original bytes.
        app.getSharedPreferences("attestation_spike", 0).edit().putString("work_id", id).commit()
    }

    private fun output(code: String = "session_accepted", phase: String = "session", acked: Boolean = true) =
        mapOf("result_code" to code, "phase" to phase, "diagnostics_acked" to acked, "retryable" to false)

    private fun result(id: String = attempt, acked: Boolean = true) = obj(
        "attempt_id" to id, "phase" to "session", "result_code" to "session_accepted",
        "error_code" to "session_accepted", "session_accepted" to true, "retryable" to false, "diagnostics_acked" to acked,
    )

    private fun batch(
        id: String, healthAck: Boolean, workAck: Boolean, account: String = owner, accepted: Boolean = true,
    ): JSONObject {
        val common = mapOf("contract_version" to 1, "owner_user_id" to account, "install_id" to install)
        val code = if (accepted) "completed" else "request_failed"
        val health = JSONObject(common).apply {
            put("kind", "health"); put("report_id", healthId); put("stage", "attestation")
            put("result_code", code); put("attempt_id", id); put("app_version", "2.7.10")
            put("observed_at_client", time); put("last_work_at_client", time)
            put("next_work_at_client", JSONObject.NULL); put("battery_restricted", JSONObject.NULL)
            put("work_available_count", 1); put("app_standby_bucket", "unknown")
            put("client_reported_device", obj("manufacturer" to null, "model" to null,
                "android_version" to null, "sdk" to null, "security_patch_date" to null))
        }
        val log = JSONObject(common).apply {
            put("kind", "work_log"); put("batch_id", batchId); put("stream_epoch", id)
            put("expected_ack_seq", 0); put("gaps", JSONArray())
            put("rows", JSONArray().put(obj("seq" to 1, "run_id" to id, "category" to "attestation",
                "stage" to "attestation", "result_code" to code, "occurred_at_client" to time,
                "duration_ms" to 0, "app_version" to "2.7.10",
                "counts" to obj("attempted" to 1, "succeeded" to (if (accepted) 1 else 0),
                    "waiting" to (if (accepted) 0 else 1)))))
        }
        return obj("attempt_id" to id, "owner_user_id" to account, "health" to health, "work_log" to log,
            "health_acked" to healthAck, "work_log_acked" to workAck)
    }

    private fun RestartControlPortTest.World.outbox(vararg batches: JSONObject) =
        slot("outbox.json").writeText(obj("batches" to JSONArray(batches.toList())).toString())

    private fun RestartControlPortTest.World.configured() {
        workId()
        slot("config.json").writeText(obj(
            "nonce_url" to "http://127.0.0.1:54329/nonce", "session_url" to "http://127.0.0.1:54329/session",
            "diagnostics_url" to "http://127.0.0.1:54329/diagnostics", "account_id" to owner, "install_id" to install,
            "policy_version" to "fixture", "policy_sha256" to "b".repeat(64), "jwt" to "synthetic",
        ).toString())
        slot("result.json").writeText(result().toString())
        outbox(batch(attempt, true, true))
    }

    private fun RestartControlPortTest.World.read(vararg jobs: LegacyAttestationProbe.Work) =
        LegacyAttestationProbe.classify(LegacyAttestationProbe.Files.capture(RecoveryReadStorage(app)), jobs.toList())

    @Test fun theSameOutboxIsIdleOnlyAfterBothAcksAreDurable() = RestartControlPortTest.World().use { world ->
        assertEquals(State.IDLE, world.read().state)
        world.configured()
        val terminal = LegacyAttestationProbe.Work(attempt, 2, output())
        val before = world.dataFiles()
        val completed = world.read(terminal)
        assertEquals(State.IDLE, completed.state)
        assertTrue(completed.verifiedHistory)
        assertTrue(completed.fileDigests.containsKey("files/attestation_spike.outbox.json"))
        before.forEach { (name, bytes) -> assertArrayEquals(name, bytes, world.dataFiles()[name]) }

        world.outbox(batch(attempt, true, false))
        assertEquals(State.OUTSTANDING, world.read(terminal).state)
        world.outbox(batch(attempt, false, false))
        assertEquals(State.OUTSTANDING, world.read(terminal).state)
        world.outbox(batch(attempt, false, true))
        assertEquals(State.UNKNOWN, world.read(terminal).state)
        world.outbox(batch(attempt, true, true), batch(other, false, false, install))
        assertEquals(State.OUTSTANDING, world.read(terminal).state)
    }

    @Test fun staleResultAndActiveWorkCannotBeCombinedIntoACompletion() = RestartControlPortTest.World().use { world ->
        world.configured()
        val terminal = LegacyAttestationProbe.Work(attempt, 2, output())
        assertEquals(State.OUTSTANDING, world.read(terminal, LegacyAttestationProbe.Work(other, 1, emptyMap())).state)
        world.slot("result.json").writeText(result(other).toString())
        assertEquals(State.UNKNOWN, world.read(terminal).state)
        world.slot("result.json").writeText(result().toString())
        assertEquals(State.UNKNOWN, world.read().state)
    }

    @Test fun acknowledgedLocalFailureIsTerminalButAnUnconfirmedSessionSendIsUnknown() = RestartControlPortTest.World().use { world ->
        world.configured()
        world.outbox(batch(attempt, true, true, accepted = false))
        val rejected = result().put("session_accepted", false).put("phase", "token")
            .put("result_code", "integrity_-6").put("error_code", "integrity_-6")
        world.slot("result.json").writeText(rejected.toString())
        val terminal = LegacyAttestationProbe.Work(attempt, 3, output("integrity_-6", "token"))
        assertEquals(State.IDLE, world.read(terminal).state)
        world.slot("result.json").writeText(rejected.put("phase", "session").toString())
        assertEquals(State.UNKNOWN, world.read(terminal.copy(output = output("integrity_-6", "session"))).state)
    }

    @Test fun tokenOnlyModeRequiresBothOutputsAndTheWorkerAttemptHash() = RestartControlPortTest.World().use { world ->
        world.workId()
        world.slot("token").writeText("synthetic-token")
        val terminal = LegacyAttestationProbe.Work(attempt, 2, output("headless_token_obtained", "persist", false))
        assertEquals(State.UNKNOWN, world.read(terminal).state)
        world.slot("hash").writeText(digest("headless-spike:$other"))
        assertEquals(State.UNKNOWN, world.read(terminal).state)
        world.slot("hash").writeText(digest("headless-spike:$attempt"))
        assertEquals(State.IDLE, world.read(terminal).state)
        assertEquals(State.OUTSTANDING, world.read(terminal.copy(state = 0)).state)
    }

    @Test fun realWorkManagerRowsFeedTheV2PortWithoutChangingTheOldReply() = RestartControlPortTest.World().use { world ->
        world.configured()
        val db = Room.databaseBuilder(world.app, WorkDatabase::class.java, "androidx.work.workdb")
            .allowMainThreadQueries().build()
        try {
            db.workSpecDao().insertWorkSpec(WorkSpec(attempt, LegacyAttestationProbe.workerClass).apply {
                input = Data.Builder().putLong("cloud_project_number", 42).build()
                state = WorkInfo.State.SUCCEEDED
                output = Data.Builder().putString("result_code", "session_accepted").putString("phase", "session")
                    .putBoolean("diagnostics_acked", true).putBoolean("retryable", false).build()
            })
            db.workNameDao().insert(WorkName(LegacyAttestationProbe.workName, attempt))
            db.workTagDao().insert(WorkTag(LegacyAttestationProbe.workerClass, attempt))
        } finally {
            db.close()
        }
        val rawBefore = world.eligibility().toString()
        val completed = CampaignControl.withSharedHistoryRead(world.app, null) { it.candidate }
        assertTrue(completed is SharedHistoryCandidate.AbsentFamily)
        assertTrue((completed as SharedHistoryCandidate.AbsentFamily).verifiedProbeFiles.containsKey("files/attestation_spike.outbox.json"))
        world.outbox(batch(attempt, true, false))
        assertEquals(SharedHistoryCandidate.Outstanding, CampaignControl.withSharedHistoryRead(world.app, null) { it.candidate })
        assertEquals(rawBefore, world.eligibility().toString())
        world.slot("outbox.json.new").writeText("{}")
        assertEquals(SharedHistoryCandidate.Unknown, CampaignControl.withSharedHistoryRead(world.app, null) { it.candidate })
    }
}
