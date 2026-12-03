package com.fentanest.community_attestation

import com.fentanest.app_file_storage.SharedHistoryCandidate
import com.fentanest.app_file_storage.TransferQuarantine
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SharedHistoryRestartSafetyTest {
    @Test fun onlyRetentionIsAcceptedAsAnOrdinaryUnreadableGapException() =
        RestartControlPortTest.World().use { world ->
            val logs = File(world.root, "work_logs").apply { mkdir() }
            val inventoryFile = File(logs, "state.json")
            val gap = obj("from_seq" to 2, "to_seq" to 2, "reason" to "retention")
            val gaps = JSONArray(listOf(obj("from_seq" to 1, "to_seq" to 1, "reason" to "retention"), gap))
            val state = obj(
                "format_version" to 2, "install_id" to UUID.randomUUID().toString(),
                "store_generation" to UUID.randomUUID().toString(),
                "execution_high_water" to 0, "active" to obj(), "current" to obj(),
                "streams" to obj(UUID.randomUUID().toString() to obj(
                    "owner" to "unbound", "ack_seq" to 0, "last_seq" to 2, "gaps" to gaps,
                )),
            )
            val io = ControlRecoveryIo(world.app, world.root) {}
            fun inspect() = ControlRecoveryInventory(world.app, io, ControlRecoveryProbe(io).inspect())
                .captureSharedHistory()
            inventoryFile.writeText(state.toString())
            assertTrue(inspect().validRetentionGap)
            for (reason in listOf("oversize", "schema_invalid")) {
                gap.put("reason", reason)
                inventoryFile.writeText(state.toString())
                assertFalse(inspect().validRetentionGap)
            }
        }

    @Test fun pendingProducerBatchWithoutGapsCannotHideBesideASequence() =
        RestartControlPortTest.World().use { world ->
            AttestationRuntime.get(world.app).nextSequence("b".repeat(64))
            val codes = JSONObject(world.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
            val logs = NativeWorkLogStore(File(world.root, "work_logs"), codes, context = world.app)
            val owner = UUID.randomUUID().toString()
            val run = logs.begin(owner, "b".repeat(64), null, "sync", "prepare_raw", "2.7.14", "fixture")
            logs.finish(run["execution_id"] as String, "completed", obj("succeeded" to 1))
            assertTrue(CampaignControl.withSharedHistoryRead(world.app, null) {
                it.candidate is SharedHistoryCandidate.AbsentFamily
            })
            assertNotNull(logs.nextBatch(owner))
            assertEquals(SharedHistoryCandidate.Unknown, CampaignControl.withSharedHistoryRead(world.app, null) {
                it.candidate
            })
        }

    @Test fun eitherRequestFormatWinsTheOneSlotAcrossIndependentEngines() {
        for (historyFirst in listOf(true, false)) RestartControlPortTest.World().use { world ->
            AttestationRuntime.get(world.app).nextSequence("b".repeat(64))
            val legacyEngine = Any()
            val historyEngine = Any()
            fun call(method: String, engine: Any, vararg fields: Pair<String, Any?>) =
                TransferQuarantine.call(world.app, method, fields.toMap(), engine)
            val capture = call("transferRestartInspectHistory", historyEngine) as Map<*, *>
            assertEquals("absent_family", capture["status"])
            val file = File(world.root, "sharing-restart/request.json")
            assertFalse(file.exists())
            val legacy = obj(
                "formatVersion" to 1, "restartId" to UUID.randomUUID().toString(),
                "state" to "requested", "eligibility" to "unbound_damage",
                "sourceReason" to JSONObject.NULL, "requestedAtSec" to 1, "failedStarts" to 0,
                "quarantineId" to JSONObject.NULL, "outcome" to JSONObject.NULL,
            ).toString()
            val history = obj(
                "formatVersion" to 2, "restartId" to UUID.randomUUID().toString(),
                "state" to "requested", "eligibility" to "shared_control_history_blocked",
                "sourceRef" to capture["sourceRef"], "requestedAtSec" to 1, "failedStarts" to 0,
                "quarantineId" to JSONObject.NULL, "outcome" to JSONObject.NULL,
            ).toString()
            fun installLegacy() = call("transferRestartConfirm", legacyEngine, "request" to legacy)
            fun installHistory() = call("transferRestartConfirmHistory", historyEngine,
                "captureId" to capture["captureId"], "request" to history)
            if (historyFirst) {
                assertEquals(true, installHistory())
                assertEquals("already_requested", installLegacy())
                assertEquals(history, file.readText())
            } else {
                assertEquals("installed", installLegacy())
                assertEquals(false, installHistory())
                assertEquals(legacy, file.readText())
            }
            call("transferRestartReleaseHistory", historyEngine, "captureId" to capture["captureId"])
        }
    }
}
