package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import com.fentanest.app_file_storage.AppFileStoragePlugin
import com.fentanest.app_file_storage.OwnerTransfer
import com.fentanest.app_file_storage.PrivateFiles
import com.fentanest.app_file_storage.RestartVerdict
import com.fentanest.app_file_storage.SharedHistoryCandidate
import com.fentanest.app_file_storage.TransferQuarantine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SharedHistoryRestartCandidateTest {
    private fun RestartControlPortTest.World.candidate() =
        CampaignControl.withSharedHistoryRead(app, null) { it }

    private fun RestartControlPortTest.World.counter() =
        AttestationRuntime.get(app).nextSequence("b".repeat(64))

    @Test fun theCase61CounterOriginalQualifiesOnlyOnTheNewRead() = RestartControlPortTest.World().use { world ->
        world.boundLedger()
        world.counter()
        world.deleteFamily()
        val before = world.dataFiles()
        val answer = world.candidate()
        assertEquals(RestartVerdict.NOT_ELIGIBLE, answer.original.verdict)
        assertEquals("control_family_lost", answer.original.reason)
        val absent = answer.candidate as SharedHistoryCandidate.AbsentFamily
        assertEquals(SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN, absent.kind)
        assertTrue(absent.lineage.isEmpty())
        assertEquals(before.keys, world.dataFiles().keys)
        before.forEach { (name, bytes) -> assertArrayEquals(name, bytes, world.dataFiles()[name]) }
        assertEquals(absent.nativeRef, (world.candidate().candidate as SharedHistoryCandidate.AbsentFamily).nativeRef)
        assertEquals("control_family_lost", world.eligibility().getString("reason"))
    }

    @Test fun untypedWorkPrefCannotBeUsedAndCannotHideBesideTheCounter() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.history()
        assertEquals(SharedHistoryCandidate.Unknown, world.candidate().candidate)
    }

    @Test fun verifiedPreLossPinIsPartOfTheConsentIdentity() = RestartControlPortTest.World().use { world ->
        world.boundLedger()
        world.counter()
        world.get()
        world.restart()
        world.deleteFamily()
        val pinned = world.candidate().candidate as SharedHistoryCandidate.AbsentFamily
        assertTrue(world.pin().delete())
        val unpinned = world.candidate().candidate as SharedHistoryCandidate.AbsentFamily
        assertNotEquals(pinned.nativeRef, unpinned.nativeRef)
    }

    @Test fun corruptPinAndSidecarOnlyDoNotQualify() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.pin().writeText("{}")
        assertEquals(SharedHistoryCandidate.Unknown, world.candidate().candidate)
        world.pin().delete()
        File(world.root, "campaign_control_v1.db-wal").writeText("unclassified")
        assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
    }

    @Test fun retainedNonePlanWithStrictPinCanQualify() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.observe()
        val plan = checkNotNull(world.journal())
        assertEquals(RecoveryOrigin.NONE, plan.origin)
        assertEquals(RecoveryJournalPhase.PLANNED, plan.phase)
        world.restart()
        val answer = world.candidate()
        assertEquals("legacy_adoption_in_progress", answer.original.reason)
        assertEquals(
            SharedHistoryCandidate.AbsentFamily.Kind.PLANNED_NONE,
            (answer.candidate as SharedHistoryCandidate.AbsentFamily).kind,
        )
    }

    @Test fun unpinnedRetentionGapKeepsOrdinaryD370OpeningAheadOfRestart() =
        RestartControlPortTest.World().use { world ->
            val logs = File(world.root, "work_logs").apply { mkdir() }
            File(logs, "state.json").writeText(obj(
                "format_version" to 2, "install_id" to UUID.randomUUID().toString(),
                "store_generation" to UUID.randomUUID().toString(),
                "execution_high_water" to 0, "active" to obj(), "current" to obj(),
                "streams" to obj(UUID.randomUUID().toString() to obj(
                    "owner" to "unbound", "ack_seq" to 0, "last_seq" to 1,
                    "gaps" to JSONArray(listOf(obj("from_seq" to 1, "to_seq" to 1, "reason" to "retention"))),
                )),
            ).toString())
            assertFalse(world.pin().exists())
            val read = world.candidate()
            assertEquals("control_family_lost", read.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, read.candidate)
            assertFalse(world.control.exists())
            world.get()
            assertTrue(world.control.exists())
        }

    private fun RestartControlPortTest.World.fromFilesWithCallback(
        onSharedHistory: (SharedHistoryCandidate) -> Unit,
    ): com.fentanest.app_file_storage.RestartEligibility {
        val lock = CampaignOwnerLock(File(root, "campaign_owner.lock")) { f ->
            android.system.Os.stat(f.path).let { "${it.st_dev}:${it.st_ino}" }
        }
        try {
            val io = ControlRecoveryIo(app, root) {}
            val copies = RestartControlPortImpl.cacheCopies(app)
            val archive = ControlRecoveryArchive(app, lock, io, ControlRecoveryJournal(io)) { null }
            return RestartControlPortImpl.fromFiles(app, io, copies, archive, onSharedHistory)
        } finally {
            closeOwnerForTest(lock)
        }
    }

    // D507 / Issue #56: Type (2) (v2.7.5 adoption-refused installations) are strictly excluded.
    // (a) 0-byte control DB (NEEDS_SOURCE with present inventory) stops before classifySharedHistory:
    //     sharedHistory callback is never invoked and candidate stays NotApplicable.
    @Test fun type2ZeroByteControlDbNeverInvokesSharedHistoryCallback() =
        RestartControlPortTest.World().use { world ->
            world.counter()
            world.control.writeBytes(ByteArray(0))
            var callbackCalls = 0
            val verdict = world.fromFilesWithCallback { callbackCalls++ }
            assertEquals(RestartVerdict.NOT_ELIGIBLE, verdict.verdict)
            assertEquals("legacy_adoption_in_progress", verdict.reason)
            assertEquals(0, callbackCalls)
            val answer = world.candidate()
            assertEquals("legacy_adoption_in_progress", answer.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, answer.candidate)
        }

    // (b) HEALTHY v275_never_bound stops at HEALTHY branch before classifySharedHistory:
    //     sharedHistory callback is never invoked and candidate stays NotApplicable.
    @Test fun type2HealthyV275NeverBoundNeverInvokesSharedHistoryCallback() =
        RestartControlPortTest.World().use { world ->
            world.control.parentFile!!.mkdirs()
            android.database.sqlite.SQLiteDatabase.openOrCreateDatabase(world.control, null).use { db ->
                db.disableWriteAheadLogging()
                db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                val v1Row = obj(
                    "schemaVersion" to 1L,
                    "ledgerEpoch" to uuid(),
                    "nextSeq" to 1L,
                    "barrierGeneration" to 0L,
                    "evaluationReqSeq" to 0L,
                    "evaluationDoneSeq" to 0L,
                    "controlRetryCount" to 0L,
                    "resetState" to "Ready",
                    "processEpoch" to uuid(),
                    "health" to "Ready",
                    "lastRecovery" to obj("participants" to 0L, "permits" to 0L, "barriers" to 0L),
                )
                db.execSQL("INSERT INTO control(id,body) VALUES(?,?)", arrayOf("1", v1Row.toString()))
                CampaignLedger(db, uuid(), { 1000L }, { 1000L })
            }
            var callbackCalls = 0
            val verdict = world.fromFilesWithCallback { callbackCalls++ }
            assertEquals(RestartVerdict.NOT_ELIGIBLE, verdict.verdict)
            assertEquals("legacy_adoption_in_progress", verdict.reason)
            assertEquals(0, callbackCalls)
            val answer = world.candidate()
            assertEquals("legacy_adoption_in_progress", answer.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, answer.candidate)
        }

    // (c) LEGACY_EXCEPTION plan reaches classifySharedHistory and is rejected by plan.origin != NONE.
    @Test fun type2LegacyExceptionPlanIsRejectedByOriginGuard() =
        RestartControlPortTest.World().use { world ->
            world.counter()
            val io = ControlRecoveryIo(world.app, world.root) {}
            val probe = ControlRecoveryProbe(io).inspect()
            val audit = ControlRecoveryInventory(world.app, io, probe).capture()
            val pin = ControlRecoveryOriginAudit(io).store(OriginAuditPin(audit, null))
            val plan = RecoveryPlan(
                recoveryId = uuid(),
                candidateEpoch = uuid(),
                stageBasename = RecoveryPlan.PUBLISH_STAGE,
                archiveOperation = uuid(),
                inventory = probe.inventory,
                continuity = null,
                origin = RecoveryOrigin.LEGACY_EXCEPTION,
                phase = RecoveryJournalPhase.PLANNED,
                nativeAudit = pin.audit.encoded,
            )
            ControlRecoveryJournal(io).commit(plan)
            var callbackResult: SharedHistoryCandidate? = null
            val verdict = world.fromFilesWithCallback { callbackResult = it }
            assertEquals(RestartVerdict.NOT_ELIGIBLE, verdict.verdict)
            assertEquals("legacy_adoption_in_progress", verdict.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, callbackResult)
            val answer = world.candidate()
            assertEquals(SharedHistoryCandidate.NotApplicable, answer.candidate)
        }

    private class StoragePluginHarness(private val world: RestartControlPortTest.World) : AutoCloseable {
        var handler: BinaryMessenger.BinaryMessageHandler? = null
        val messenger = object : BinaryMessenger {
            override fun send(channel: String, message: ByteBuffer?) = Unit
            override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
            override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                if (channel == "com.fentanest.app_file_storage/files") this@StoragePluginHarness.handler = handler
            }
        }
        val plugin = AppFileStoragePlugin()
        private val binding: FlutterPlugin.FlutterPluginBinding

        init {
            val ctor = FlutterPlugin.FlutterPluginBinding::class.java.constructors.single { it.parameterCount == 7 }
            binding = ctor.newInstance(world.app, null, messenger, null, null, null, null) as FlutterPlugin.FlutterPluginBinding
            plugin.onAttachedToEngine(binding)
        }

        fun invoke(method: String, args: Any? = null): Any? {
            var reply: ByteBuffer? = null
            var replied = false
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args)).apply { flip() }
            checkNotNull(handler).onMessage(message) { reply = it; replied = true }
            val deadline = System.currentTimeMillis() + 10_000
            while (!replied && System.currentTimeMillis() < deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(5)
            }
            assertTrue("$method replied", replied)
            return StandardMethodCodec.INSTANCE.decodeEnvelope(reply!!.apply { rewind() })
        }

        override fun close() {
            plugin.onDetachedFromEngine(binding)
            shadowOf(Looper.getMainLooper()).idle()
            OwnerTransfer.reader = null
        }
    }

    private fun createCommunityDbAt(file: File, dbIncarnation: String?) {
        file.parentFile!!.mkdirs()
        SQLiteDatabase.openDatabase(
            file.path, null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
        ).use { sql ->
            sql.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            if (dbIncarnation != null) {
                sql.execSQL("INSERT INTO meta VALUES ('db_incarnation', ?)", arrayOf(dbIncarnation))
            } else {
                sql.execSQL("INSERT INTO meta VALUES ('schema_version', '5')")
            }
        }
    }

    private fun unboundRequestJson(
        restartId: String,
        sourceRef: String,
        reason: String = "permanent_authority_instance_lost",
        state: String = "requested",
        quarantineId: String? = null,
        outcome: String? = null,
    ): String = JSONObject()
        .put("formatVersion", 2)
        .put("restartId", restartId)
        .put("state", state)
        .put("eligibility", "unbound_legacy_store_blocked")
        .put("sourceReason", reason)
        .put("sourceRef", sourceRef)
        .put("requestedAtSec", 10)
        .put("failedStarts", 0)
        .put("quarantineId", quarantineId ?: JSONObject.NULL)
        .put("outcome", outcome ?: JSONObject.NULL)
        .toString()

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    // Positive: Branch B (before get()), Branch A (fromOpenLedger & fromFiles:155-162),
    // Opus N4(d) transition (Branch B capture invalidated by get() -> Branch A re-inspect succeeds),
    // and full quarantine lifecycle moving campaign_control_v1.db* + PIN + community.db while keeping standalone_reports.db untouched.
    @Test fun unboundFreshBranchBAndBranchAEndToEndAndTransitionFromBranchBToBranchA() {
        for (runBranchA in listOf(false, true)) RestartControlPortTest.World().use { world ->
            StoragePluginHarness(world).use { harness ->
                val lease = UUID.randomUUID().toString()
                val session = CampaignControl.sessionFor(harness.messenger)
                try {
                    val db = File(world.data, "databases/community.db")
                    val personal = File(world.data, "databases/standalone_reports.db").apply {
                        parentFile!!.mkdirs()
                        writeText("standalone personal data")
                    }
                    val personalBytes = personal.readBytes()
                    val restartId = UUID.randomUUID().toString()
                    createCommunityDbAt(db, if (runBranchA) UUID.randomUUID().toString() else null)
                    val dbBytes = db.readBytes()

                    // Step 1: Branch B (before get(), fromFiles:149)
                    val beforeGet = world.candidate()
                    assertEquals(RestartVerdict.NOT_ELIGIBLE, beforeGet.original.verdict)
                    assertEquals("healthy", beforeGet.original.reason)
                    val branchBCandidate = beforeGet.candidate as SharedHistoryCandidate.UnboundFreshFamily
                    assertTrue(branchBCandidate.lineage.isEmpty())

                    val captureB = harness.invoke("transferRestartInspectHistory") as Map<*, *>
                    assertEquals("unbound_fresh", captureB["status"])
                    assertEquals("unbound_fresh", captureB["kind"])
                    assertTrue(File(captureB["snapshotPath"] as String).isFile)
                    val sourceRefB = captureB["sourceRef"] as String

                    val activeCapture: Map<*, *>
                    val activeSourceRef: String
                    val reason: String
                    if (runBranchA) {
                        reason = "permanent_authority_instance_lost"
                        // Step 2: get() creates campaign_control_v1.db + PIN (fromOpenLedger)
                        world.get()
                        val openRead = world.candidate()
                        assertEquals(RestartVerdict.NOT_ELIGIBLE, openRead.original.verdict)
                        assertEquals("healthy", openRead.original.reason)
                        val openCandidate = openRead.candidate as SharedHistoryCandidate.UnboundFreshFamily
                        assertTrue(openCandidate.lineage.contains("no_backup/campaign_control_v1.db"))
                        assertNotEquals(branchBCandidate.nativeRef, openCandidate.nativeRef)

                        // Opus N4(d): stale Branch B captureId must be rejected after get() created ledger+pin
                        assertEquals(false, harness.invoke(
                            "transferRestartConfirmHistory",
                            mapOf("captureId" to captureB["captureId"], "request" to unboundRequestJson(restartId, sourceRefB, reason)),
                        ))
                        assertFalse(File(world.root, "sharing-restart/request.json").exists())
                        harness.invoke("transferRestartReleaseHistory", mapOf("captureId" to captureB["captureId"]))

                        // Re-inspect under Branch A (fromOpenLedger) -> confirm succeeds
                        val captureA = harness.invoke("transferRestartInspectHistory") as Map<*, *>
                        assertEquals("unbound_fresh", captureA["status"])
                        assertNotEquals(sourceRefB, captureA["sourceRef"])
                        val sourceRefA = captureA["sourceRef"] as String
                        assertEquals(true, harness.invoke(
                            "transferRestartConfirmHistory",
                            mapOf("captureId" to captureA["captureId"], "request" to unboundRequestJson(restartId, sourceRefA, reason)),
                        ))
                        harness.invoke("transferRestartReleaseHistory", mapOf("captureId" to captureA["captureId"]))

                        // Cold restart -> fromFiles:155-162 must produce identical nativeRef & sourceRef
                        world.restart()
                        val coldRead = world.candidate()
                        assertEquals("healthy", coldRead.original.reason)
                        val coldCandidate = coldRead.candidate as SharedHistoryCandidate.UnboundFreshFamily
                        assertEquals(openCandidate.nativeRef, coldCandidate.nativeRef)
                        world.restart()

                        activeCapture = harness.invoke("transferRestartInspectHistory") as Map<*, *>
                        assertEquals(sourceRefA, activeCapture["sourceRef"])
                        activeSourceRef = sourceRefA
                    } else {
                        reason = "permanent_pre_authority_trace_unadoptable"
                        assertEquals(true, harness.invoke(
                            "transferRestartConfirmHistory",
                            mapOf("captureId" to captureB["captureId"], "request" to unboundRequestJson(restartId, sourceRefB, reason)),
                        ))
                        harness.invoke("transferRestartReleaseHistory", mapOf("captureId" to captureB["captureId"]))
                        world.restart()
                        activeCapture = harness.invoke("transferRestartInspectHistory") as Map<*, *>
                        assertEquals(sourceRefB, activeCapture["sourceRef"])
                        activeSourceRef = sourceRefB
                    }

                    // Cold-start fenced quarantine apply
                    world.restart()
                    val coldSession = CampaignControl.sessionFor(harness.messenger)
                    assertTrue(SessionOperationFence.acquire(world.root, lease, coldSession.engineId))
                    harness.invoke("transferFenceCommunity")
                    val drain = harness.invoke("dbDrain", mapOf("path" to personal.path))
                    val exchange = harness.invoke("dbExchange", mapOf("token" to drain))
                    val communityKey = sha256Hex(File(File(world.data, "databases").canonicalPath, "community.db").path.toByteArray())
                    val scopeDir = File(world.root, "creation-scope").apply { mkdirs() }
                    val hold = PrivateFiles.holdExclusive(world.app, File(scopeDir, "$communityKey.creation-record.json.lock").path, harness.messenger)
                    val controlBytesBefore = if (runBranchA) world.control.readBytes() else null
                    val pinBytesBefore = if (runBranchA) world.pin().readBytes() else null
                    val qDir = File(world.root, "${TransferQuarantine.NAMESPACE}/$restartId")
                    try {
                        harness.invoke("transferRestartClaim")
                        assertEquals("started", harness.invoke(
                            "transferRestartBeginHistory",
                            mapOf("id" to restartId, "captureId" to activeCapture["captureId"]),
                        ))
                        val manifest = JSONObject(File(qDir, "manifest.json").readText())
                        assertEquals(TransferQuarantine.UNBOUND_LEGACY_RESTART, manifest.getString("reason"))
                        harness.invoke("transferQuarantineMove", mapOf("id" to restartId))
                        val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
                        harness.invoke("transferQuarantineRecordKeys", mapOf("id" to restartId, "keys" to keys))
                        harness.invoke("transferQuarantineComplete", mapOf("id" to restartId))
                        harness.invoke(
                            "transferRestartUpdateHistory",
                            mapOf("request" to unboundRequestJson(restartId, activeSourceRef, reason, state = "applied", quarantineId = restartId, outcome = "applied")),
                        )
                    } finally {
                        PrivateFiles.releaseHold(hold)
                        harness.invoke("dbRelease", mapOf("token" to exchange))
                        harness.invoke("dbRelease", mapOf("token" to drain))
                        harness.invoke("transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
                        SessionOperationFence.release(world.root, lease)
                    }

                    assertFalse(db.exists())
                    assertArrayEquals(dbBytes, File(qDir, "files/databases/community.db").readBytes())
                    if (runBranchA) {
                        assertFalse(world.control.exists())
                        assertFalse(world.pin().exists())
                        assertArrayEquals(controlBytesBefore, File(qDir, "files/no_backup/campaign_control_v1.db").readBytes())
                        assertArrayEquals(pinBytesBefore, File(qDir, "files/no_backup/native_origin_audit_v1.json").readBytes())
                    }
                    assertArrayEquals(personalBytes, personal.readBytes())
                    assertEquals(restartId, TransferQuarantine.restartGenesisTarget(world.app))
                } finally {
                    session.serial.shutdownNow()
                }
            }
        }
    }

    @Test fun unboundFreshRejectsBoundLedgerAndActiveResetTarget() =
        RestartControlPortTest.World().use { world ->
            // 1) boundDbUuid != null -> NotApplicable (both fromOpenLedger and fromFiles)
            val ledger = world.get()
            assertTrue(world.candidate().candidate is SharedHistoryCandidate.UnboundFreshFamily)
            val attachment = ledger.v2.attach(uuid())
            try {
                val boot = ledger.v2.nativeRequest(attachment, "beginBootstrap", JSONObject())
                ledger.v2.nativeRequest(attachment, "bootstrapDbVerified", obj("capability" to boot.text("capability"), "dbUuid" to uuid()))
            } finally {
                attachment.completionSession.serial.shutdownNow()
            }
            assertEquals("healthy", world.candidate().original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.restart()
            assertEquals("healthy", world.candidate().original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)

            // 2) Unbound ledger with resetState == "InProgress" and resetTargetUuid != null -> ne("healthy") + NotApplicable.
            // Note (R2/K1): InProgress without a target is already stopped by resetVerdict returning
            // "reset_without_workflow" (sharedHistory callback is never invoked); InProgress with a target
            // is blocked by resetTargetUuid != null together with the defensive redundant resetState != "Ready" guard.
            world.controlBody {
                remove("boundDbUuid")
                put("resetState", "InProgress")
                put("resetTargetUuid", uuid())
            }
            // fromFiles:155-162
            val filesRead = world.candidate()
            assertEquals("healthy", filesRead.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, filesRead.candidate)
            // fromOpenLedger
            world.restart()
            world.get()
            val openRead = world.candidate()
            assertEquals("healthy", openRead.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, openRead.candidate)
        }

    @Test fun unboundFreshRejectsNonCleanPinAuditProducerWorkLogsFormat1LegacyRowAndMissingPin() =
        RestartControlPortTest.World().use { world ->
            world.get()
            assertTrue(world.candidate().candidate is SharedHistoryCandidate.UnboundFreshFamily)
            val originalPin = world.pin().readText()

            // 1) pin.audit non-absent (e.g. native.sequence_inventory == "present")
            val nonAbsentPin = JSONObject(originalPin).apply {
                getJSONObject("audit").getJSONObject("sources").put("native.sequence_inventory", "present")
            }
            world.pin().writeText(canonical(nonAbsentPin))
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.restart()
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)

            // 2) pin.producerWorkLogs == PRESENT
            val presentWorkLogsPin = JSONObject(originalPin).apply {
                getJSONObject("producerEvidence").put("native.shared_worklogs", "present")
            }
            world.pin().writeText(canonical(presentWorkLogsPin))
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.get()
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.restart()

            // 3) format-1 pin (producerWorkLogs == null)
            val format1Pin = JSONObject(originalPin).apply {
                put("format", 1)
                remove("readerRevision")
                remove("producerEvidence")
            }
            world.pin().writeText(canonical(format1Pin))
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)

            // 4) pin.legacyRow == "v275_never_bound"
            val legacyRowPin = JSONObject(originalPin).apply {
                put("legacyRow", "v275_never_bound")
            }
            world.pin().writeText(canonical(legacyRowPin))
            val legacyRead = world.candidate()
            assertEquals("legacy_adoption_in_progress", legacyRead.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, legacyRead.candidate)

            // 5) Missing pin with existing control DB
            assertTrue(world.pin().delete())
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
        }

    @Test fun unboundFreshRejectsD370AliasReceiptAndPriorUserRestartHistory() =
        RestartControlPortTest.World().use { world ->
            world.get()
            assertTrue(world.candidate().candidate is SharedHistoryCandidate.UnboundFreshFamily)

            // 1) D370AliasReceipt file present -> historyNamePresent (which includes
            //    D370AliasReceipt.FILE_NAME) blocks first at RestartControlPortImpl.kt:263;
            //    controlFamilyPattern (:269) is the defensive redundant guard (R2/K5).
            val receipt = File(world.root, D370AliasReceipt.FILE_NAME).apply { writeText("{}") }
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.restart()
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            assertTrue(receipt.delete())

            // 2) After a completed user restart -> blocked by noRestartOrTransferHistory
            //    (together with the defensive redundant hasUserRestartHistory guard, R2/K5).
            world.restartApplied()
            world.get()
            assertEquals("healthy", world.candidate().original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
            world.restart()
            assertEquals("healthy", world.candidate().original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
        }

    @Test fun fromOpenLedgerRejectsUnfinishedUserRestartWithQuarantineUnfinished() =
        RestartControlPortTest.World().use { world ->
            // Open ordinary ledger (instance != null && !recoveryInstance)
            world.get()
            assertEquals("healthy", world.candidate().original.reason)
            assertTrue(world.candidate().candidate is SharedHistoryCandidate.UnboundFreshFamily)

            // Place an unfinished userRestart manifest on disk -> controlOpenAllowed(app) == false
            val qId = UUID.randomUUID().toString()
            val qDir = File(world.root, "${TransferQuarantine.NAMESPACE}/$qId").apply { mkdirs() }
            val manifest = JSONObject()
                .put("formatVersion", 1)
                .put("quarantineId", qId)
                .put("route", TransferQuarantine.ROUTE_USER_RESTART)
                .put("content", "sharedFiles")
                .put("reason", "user_confirmed_restart")
                .put("state", "moving")
                .put("files", JSONArray())
                .put("sharedDbIncarnation", JSONObject())
                .put("keys", JSONObject.NULL)
                .put("createdAtMs", 1L)
            File(qDir, "manifest.json").writeText(manifest.toString())

            val read = world.candidate()
            assertEquals(RestartVerdict.NOT_ELIGIBLE, read.original.verdict)
            assertEquals("quarantine_unfinished", read.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, read.candidate)
            assertEquals("quarantine_unfinished", world.eligibility().getString("reason"))
        }
}
