package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import androidx.work.*
import androidx.work.testing.TestListenableWorkerBuilder
import com.fentanest.app_file_storage.PersonalLoginWork
import com.fentanest.app_file_storage.TransferQuarantine
import io.flutter.plugin.common.*
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.nio.ByteBuffer
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Real Worker routing/serial/identity/ACK ordering with an injected engine transport, not a fabricated Worker result. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class OwnedCommunityWorkerTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var created:Engine
    private val engines = mutableListOf<Engine>()
    private var opens=0
    private var actualGets=0
    private var throwOnEntry = false
    private var previousGet:(()->Unit)?=null
    @Before fun setup() {
        CommunityBackgroundWorker.admissionExecutorForTest = java.util.concurrent.Executor { it.run() }
        previousGet=CampaignControl.beforeGetForTest;CampaignControl.beforeGetForTest={actualGets++;previousGet?.invoke()}
        app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit().clear().commit()
        db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        CommunityBackgroundWorker.engineFactoryForTest={context ->Engine(context).also {created=it; engines.add(it)}}
    }
    @After fun cleanup() {
        CommunityBackgroundWorker.engineFactoryForTest=null
        CommunityBackgroundWorker.admissionExecutorForTest = null
        CommunityBackgroundWorker.nativeTailForTest = null
        CommunityBackgroundWorker.nativeTailQueuedForTest = null
        CommunityAttestationPlugin.beforeFailureCommitForTest = null
        CampaignControl.beforeGetForTest=previousGet
        for (engine in engines) {
            engine.control.detach()
            if (!engine.session.serial.awaitTermination(5, TimeUnit.SECONDS)) {
                engine.session.serial.shutdownNow()
                fail("original test engine did not drain")
            }
            CampaignControl.runningWorkers.remove(engine.session.engineId)
        }
        db.close()
    }
    private fun start(task:String="community-upload-wake-v3"):Pair<CommunityBackgroundWorker,com.google.common.util.concurrent.ListenableFuture<ListenableWorker.Result>> {
        val worker=TestListenableWorkerBuilder.from(app,CommunityBackgroundWorker::class.java).setInputData(Data.Builder().putString("task",task).build()).build()
        val result=worker.startWork();shadowOf(Looper.getMainLooper()).idle()
        assertTrue(::created.isInitialized);assertTrue(created.started)
        return worker to result
    }
    private fun completion(ready:Map<String,Any?>,id:String=uuid(),revision:Long=0L,control:String="unused"):Map<String,Any?> {
        val session=ready["completionSession"] as Map<*,*>
        return mapOf("outcome" to "not_eligible","completion" to mapOf("sessionId" to session["sessionId"],"engineId" to session["engineId"],"runId" to session["runId"],"completionId" to id,"ownerRevision" to revision,"control" to control))
    }

    private fun retryWithoutEngine(task: String) {
        val before = engines.size
        val worker = TestListenableWorkerBuilder.from(app, CommunityBackgroundWorker::class.java)
            .setInputData(Data.Builder().putString("task", task).build()).build()
        val result = worker.startWork()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(before, engines.size)
        assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
    }

    private fun writeLegacyMovingManifest(
        id: String,
        content: String,
        files: List<Pair<String, File>> = emptyList(),
    ) {
        val directory = File(app.noBackupFilesDir, "transfer-quarantine/$id").apply { mkdirs() }
        val entries = org.json.JSONArray()
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        for ((rel, file) in files) {
            val sha = digest.digest(file.readBytes()).joinToString("") { "%02x".format(it) }
            entries.put(
                JSONObject().put("path", rel).put("bytes", file.length()).put("sha256", sha).put("moveAs", rel),
            )
        }
        File(directory, "manifest.json").writeText(
            JSONObject()
                .put("formatVersion", 1).put("quarantineId", id)
                .put("route", "decisiveAbsent").put("content", content)
                .put("reason", "transferred_in_T2").put("state", "moving")
                .put("files", entries)
                .put("sharedDbIncarnation", JSONObject().put("state", "absent").put("value", JSONObject.NULL).put("reason", "noSharedDb"))
                .put("keys", JSONObject.NULL).put("createdAtMs", 1L).toString(),
        )
    }

    @Test fun coldSharedWorkersCannotRecreateXmlWhileTheSameQuarantineIsMoving() {
        val path = PersonalLoginWork.LEGACY_PATH
        val active = File(app.applicationInfo.dataDir, path)
        val prefs = app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE)
        assertTrue(prefs.edit().putString("old-shared-definition", "preserved").commit())
        val original = active.readBytes()
        val id = uuid()
        writeLegacyMovingManifest(id, "sharedFiles", listOf(path to active))
        TransferQuarantine.move(app, id)
        val directory = File(app.noBackupFilesDir, "transfer-quarantine/$id")
        val manifest = File(directory, "manifest.json")
        val archived = File(directory, "files/$path")
        val moving = manifest.readBytes()
        val afterMove = active.takeIf(File::isFile)?.readBytes()
        for (task in listOf(CommunityBackgroundWorker.STATUS_TASK, CommunityBackgroundWorker.DIAGNOSTICS_TASK, "community-upload-periodic")) {
            retryWithoutEngine(task)
            assertFalse(prefs.contains("last:$task"))
            assertArrayEquals(original, archived.readBytes())
            assertArrayEquals(moving, manifest.readBytes())
            assertArrayEquals(afterMove, active.takeIf(File::isFile)?.readBytes())
        }

        // Loss of the inventory is also a refusal, with the original in place.
        manifest.writeText("{")
        retryWithoutEngine(CommunityBackgroundWorker.STATUS_TASK)
        assertEquals("{", manifest.readText())
        assertArrayEquals(original, archived.readBytes())
        manifest.writeBytes(moving)

        TransferQuarantine.move(app, id)
        val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
        TransferQuarantine.recordKeys(app, id, keys)
        TransferQuarantine.complete(app, id)
        assertEquals("complete", JSONObject(manifest.readText()).getString("state"))
        assertArrayEquals(original, archived.readBytes())
    }

    @Test fun foregroundEvidenceWaitsForAdmittedChildFailureCommitAndNativeTail() {
        initializeWorkManager()
        val (_, work) = start("community-upload-periodic")
        val ready = created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
        val foreground = Any()
        fun fence() = TransferQuarantine.call(app, "transferFenceCommunity", null, foreground)
        val pending = fence() as Map<*, *>
        val beforeCommit = CountDownLatch(1)
        val commit = CountDownLatch(1)
        val tailQueued = CountDownLatch(1)
        val tail = LinkedBlockingQueue<() -> Unit>()
        CommunityAttestationPlugin.beforeFailureCommitForTest = {
            beforeCommit.countDown()
            check(commit.await(10, TimeUnit.SECONDS))
        }
        CommunityBackgroundWorker.nativeTailForTest = { tail.add(it) }
        CommunityBackgroundWorker.nativeTailQueuedForTest = { tailQueued.countDown() }
        try {
            val successor = invokePlugin("scheduleWork", mapOf(
                "unique" to "community-cloud-recovery-v1", "task" to "community-cloud-recovery",
                "delay_ms" to 60_000,
            ), created.control)
            assertNull(successor.first)
            assertEquals(true, (successor.second as Map<*, *>)["registered"])
            val child = dispatchPlugin("scheduleWork", mapOf(
                "unique" to "community-cloud-recovery-v1", "task" to "community-cloud-recovery",
                "delay_ms" to -1,
            ), created.control)
            assertTrue("child may enter while a foreground waiter is queued", beforeCommit.await(10, TimeUnit.SECONDS))
            created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
            assertTrue(work.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Success)
            assertEquals(1, created.destroyed)
            assertEquals("native tail must wait for the accepted child", 1L, tailQueued.count)
            assertEquals(pending, fence())
            val fallback = app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            assertFalse(fallback.contains("flutter.community_schedule_failure"))

            commit.countDown()
            assertEquals("schedule_failure_recorded", awaitPlugin(child).first)
            assertTrue(fallback.contains("flutter.community_schedule_failure"))
            val releaseTail = checkNotNull(tail.poll(10, TimeUnit.SECONDS))
            assertEquals(pending, fence())
            releaseTail()
            assertNull(fence())
            val evidence = TransferQuarantine.call(app, "transferEvidence",
                mapOf("sharedFiles" to listOf(PersonalLoginWork.LEGACY_PATH)), foreground)
            assertNotNull(evidence)
            TransferQuarantine.call(app, "transferReleaseCommunityFence",
                mapOf("allowSharedWork" to true), foreground)
        } finally {
            commit.countDown()
            tail.poll()?.invoke()
            if (fence() == null) TransferQuarantine.call(app, "transferReleaseCommunityFence",
                mapOf("allowSharedWork" to false), foreground)
        }
    }

    @Test fun lateIndependentWritersAndChangedEvidenceCannotPublishOrOpenSharing() {
        initializeWorkManager()
        val task = CommunityBackgroundWorker.STATUS_TASK
        val request = mapOf("unique" to task, "task" to task)
        val fallback = app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val active = File(app.applicationInfo.dataDir, PersonalLoginWork.LEGACY_PATH).apply {
            parentFile!!.mkdirs()
            if (!exists()) writeText("<map/>")
        }
        val foreground = Any()
        fun transfer(method: String, vararg args: Pair<String, Any?>) =
            TransferQuarantine.call(app, method, args.toMap(), foreground)
        fun evidence() = transfer("transferEvidence", "sharedFiles" to listOf(PersonalLoginWork.LEGACY_PATH))
        fun assertClosed() {
            assertEquals("shared_work_fenced", invokePlugin("scheduleWork", request, null).first)
            assertEquals("shared_work_fenced", invokePlugin("recordSharedScheduleFailure", mapOf("task" to task), null).first)
            assertEquals("shared_work_fenced", invokePlugin("cancelWork", mapOf("unique" to task), null).first)
            retryWithoutEngine(task)
            assertFalse(fallback.contains("flutter.community_schedule_failure"))
            assertTrue(WorkManager.getInstance(app).getWorkInfosForUniqueWork(task).get().isEmpty())
        }
        assertNull(transfer("transferFenceCommunity"))
        try {
            assertNotNull(evidence())
            assertClosed()
            val id = uuid()
            fun begin() = transfer("transferQuarantineBegin", "id" to id, "route" to "decisiveAbsent",
                "content" to "sharedPrefsKeysOnly", "sharedFiles" to listOf(PersonalLoginWork.LEGACY_PATH))

            // An external byte change is independent of the denied product writer.
            val original = active.readBytes()
            active.writeText("""<map><string name="since-evidence">changed</string></map>""")
            val open = assertThrows(com.fentanest.app_file_storage.RecoverySourceFailure::class.java) {
                transfer("transferReleaseCommunityFence", "allowSharedWork" to true)
            }
            assertEquals("changedFamily", open.kind.name)
            val removed = assertThrows(IllegalArgumentException::class.java) { begin() }
            assertEquals("transfer_quarantine_removed", removed.message)
            assertFalse(File(app.noBackupFilesDir, "transfer-quarantine/$id").exists())

            // Resuming an existing in-progress legacy T2 quarantine keeps shared work fenced until completion
            // and still rejects a stale observation before mutating.
            active.writeBytes(original)
            writeLegacyMovingManifest(id, "sharedPrefsKeysOnly")
            assertNotNull(evidence())
            active.writeText("""<map><string name="since-evidence">changed</string></map>""")
            val staleMove = assertThrows(com.fentanest.app_file_storage.RecoverySourceFailure::class.java) {
                transfer("transferQuarantineMove", "id" to id)
            }
            assertEquals("changedFamily", staleMove.kind.name)

            active.writeBytes(original)
            assertNotNull(evidence())
            transfer("transferQuarantineMove", "id" to id)
            assertClosed()
            val keys = """{"formatVersion":2,"prefs":{},"secure":{}}""".toByteArray()
            transfer("transferQuarantineRecordKeys", "id" to id, "keys" to keys)
            transfer("transferQuarantineComplete", "id" to id)
            transfer("transferReleaseCommunityFence", "allowSharedWork" to true)
            assertNull(invokePlugin("scheduleWork", request, null).first)
            assertTrue(WorkManager.getInstance(app).getWorkInfosForUniqueWork(task).get().isNotEmpty())
        } finally {
            if (TransferQuarantine.call(app, "transferFenceCommunity", null, foreground) == null) {
                transfer("transferReleaseCommunityFence", "allowSharedWork" to false)
            }
        }
    }
    @Test fun workerRetriesWithoutOpeningEngineOrWritingTransferInputsWhileForegroundInspects() {
        TransferQuarantine.call(app, "transferFenceCommunity", null)
        try {
            val worker = TestListenableWorkerBuilder.from(app, CommunityBackgroundWorker::class.java)
                .setInputData(Data.Builder().putString("task", "community-upload-periodic").build()).build()
            val result = worker.startWork()
            shadowOf(Looper.getMainLooper()).idle()
            assertFalse(::created.isInitialized)
            assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
            assertTrue(app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE).all.isEmpty())
        } finally {
            TransferQuarantine.call(app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
        }
        val (_, result) = start()
        val ready = created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
        assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Success)
    }
    @Test fun deadlineRetiresAnEngineThatNeverBecameReady() {
        val (_, result) = start()
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMinutes(8))
        assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
        assertEquals(1, created.destroyed)
        checkNotNull(TransferQuarantine.tryAdmitWorker()).close()
    }

    @Test fun deadlineAndStopKeepForegroundFencedUntilTheEnteredWorkerFinishes() {
        val (worker, result) = start()
        val ready = created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
        val sessionId = (ready["completionSession"] as Map<*, *>)["sessionId"]
        assertEquals(true, created.messenger.call(CommunityBackgroundWorker.CONTROL, "begin", mapOf("sessionId" to sessionId)))
        val foreground = Any()
        fun fence() = TransferQuarantine.call(app, "transferFenceCommunity", null, foreground)
        val ticket = fence() as Map<*, *>
        try {
            shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMinutes(8))
            assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
            assertEquals(0, created.destroyed)
            assertEquals("work result does not authorize a snapshot", ticket, fence())

            worker.onStopped()
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(0, created.destroyed)
            assertEquals("WorkManager stop does not authorize a snapshot", ticket, fence())
        } finally {
            created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
            assertEquals(1, created.destroyed)
            val limit = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
            var awaiting = fence()
            while (awaiting != null && System.nanoTime() < limit) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(5)
                awaiting = fence()
            }
            assertNull("original finish and native drain release the foreground", awaiting)
            TransferQuarantine.call(app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to false), foreground)
        }
    }

    @Test fun rejectedReadyRetiresWithoutInventingFinish() {
        val (_, result) = start()
        try {
            created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", mapOf("foreign" to true))
            fail("ready should refuse a foreign envelope")
        } catch (error: FlutterException) {
            assertEquals("Invalid", error.code)
        }
        assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
        assertEquals(1, created.destroyed)
        assertFalse(created.session.rootWasEverAttached)
        checkNotNull(TransferQuarantine.tryAdmitWorker()).close()
    }

    @Test fun entryExceptionAndWorkManagerStopBeforeReadyBothRetireTheirOriginalEngines() {
        throwOnEntry = true
        val (_, failed) = start()
        assertTrue(failed.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Retry)
        assertEquals(1, created.destroyed)
        throwOnEntry = false
        val (worker, _) = start()
        worker.onStopped()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.destroyed)
        checkNotNull(TransferQuarantine.tryAdmitWorker()).close()
    }

    @Test fun secondColdWorkerIsAdmittedWithNoForeground() {
        val (_, firstResult) = start()
        val first = created
        val (_, secondResult) = start()
        val second = created
        assertNotSame(first, second)
        for ((engine, result) in listOf(second to secondResult, first to firstResult)) {
            val ready = engine.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
            engine.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
            assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Success)
            assertEquals(1, engine.destroyed)
        }
    }
    @Test fun existingPersonalWorkerRecordsStartFinishAndStopBeforeAnyRegistration() {
        installStorageHostIo()
        try {
            val prefs = app.getSharedPreferences("community_native_work", Context.MODE_PRIVATE)
            val (worker, result) = start(PersonalLoginWork.TASK)
            val started = PersonalLoginWork.read(app)
            assertFalse(started.registered)
            assertEquals("started", started.last?.outcome)
            assertEquals(worker.id.toString(), started.last?.runId)

            val ready = created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
            created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
            assertTrue(result.get(10, TimeUnit.SECONDS) is ListenableWorker.Result.Success)
            assertEquals("not_eligible", PersonalLoginWork.read(app).last?.outcome)

            val (interrupted, _) = start(PersonalLoginWork.TASK)
            interrupted.onStopped()
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals("interrupted", PersonalLoginWork.read(app).last?.outcome)
            assertEquals(interrupted.id.toString(), PersonalLoginWork.read(app).last?.runId)
            assertTrue(prefs.all.isEmpty())
        } finally {
            clearStorageHostIo()
        }
    }
    @Test fun neverAttachedWorkerReadyAndFinishUseOneNativeSessionWithZeroControlGet() {
        val (worker,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val descriptor=ready["completionSession"] as Map<*,*>
        assertEquals(worker.id.toString(),descriptor["runId"]);assertEquals("worker",descriptor["kind"]);assertNull(ready["controlBinding"])
        assertSame(created.session,created.control.completionSession);assertEquals(0,opens);assertEquals(0,actualGets);assertEquals(0,ledger.v2Count("request_stream"))
        val reply=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready))
        assertEquals("unused",reply["control"]);assertTrue(result.get(10,TimeUnit.SECONDS) is ListenableWorker.Result.Success)
        assertEquals(1,created.destroyed);assertTrue(created.messenger.lastReplyPrecededDestroy);assertEquals(0,opens);assertEquals(0,actualGets)
    }
    @Test fun legacyFinishAndStoppedWorkerNeverDestroyUntilOriginalUnusedCompletionArrives() {
        val (worker,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val sessionId = (ready["completionSession"] as Map<*, *>)["sessionId"]
        created.messenger.call(CommunityBackgroundWorker.CONTROL, "begin", mapOf("sessionId" to sessionId))
        try {created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",mapOf("outcome" to "executed","resourcesEnded" to true));fail()}catch(e:FlutterException){assertEquals("CompletionRequired",e.code);assertNull((e.details as Map<*,*>)["accepted"])}
        assertFalse(result.isDone);assertEquals(0,created.destroyed)
        worker.onStopped();shadowOf(Looper.getMainLooper()).idle();assertEquals(0,created.destroyed)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready))
        assertEquals(1,created.destroyed);result.cancel(true)
    }
    @Test fun injectedWorkerIdentityMatchesControlStatusAndOnlyCachedClosedCompletionCanFinish() {
        val (_,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val status=created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","status",mapOf("protocol" to 2))
        assertEquals(ready["completionSession"],status["completionSession"])
        val observed=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        assertNotNull(observed["controlBinding"]);val getCount=opens
        val binding=observed["controlBinding"] as Map<*,*>;val id=uuid();val revision=5L
        val notice=mapOf("protocol" to 2,"ledgerEpoch" to binding["ledgerEpoch"],"processEpoch" to binding["processEpoch"],"rootId" to binding["rootId"],"generation" to binding["generation"],
            "producer" to "dartRoot","producerCapability" to binding["producerCapability"],"sessionId" to created.session.sessionId,"completionId" to id,"ownerRevision" to revision)
        val ack=created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","finishOwnedScope",notice)
        assertEquals("OwnedScopeClosed",ack["disposition"]);assertEquals(getCount,opens);assertEquals(0,ledger.v2Count("request_stream"))
        assertEquals(ack,created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","finishOwnedScope",notice))
        assertEquals(getCount,opens)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready,id,revision,"closed"))
        assertTrue(result.get(10,TimeUnit.SECONDS) is ListenableWorker.Result.Success);assertEquals(1,created.destroyed)
    }
    @Test fun actualEightMinuteDeadlineKeepsOriginalEngineForUnassignedCancelAck()=stoppedUnassigned(false)
    @Test fun actualOnStoppedKeepsOriginalEngineForUnassignedCancelAck()=stoppedUnassigned(true)
    @Suppress("UNCHECKED_CAST") private fun stoppedUnassigned(onStopped:Boolean) {
        val (worker,result)=start();val channel="com.fentanest.mysafetyreport/campaign_control_v2"
        fun invoke(method:String,args:JSONObject)=JSONObject(created.messenger.invoke(channel,method,codec(args) as Map<String,Any?>))
        val status=invoke("status",obj("protocol" to 2));val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val issue=obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to status.text("processEpoch"),"rootId" to status.text("rootId"),
            "producer" to "dartRoot","producerCapability" to status.get("producerCapability"),"intentOrdinal" to 1L,"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work")
        val ticket=invoke("issueIntentTicket",issue).getJSONObject("ticket")
        if(onStopped)worker.onStopped() else shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMinutes(8))
        val stopped=java.util.concurrent.CompletableFuture<Boolean>();created.session.submit {stopped.complete(created.session.closing)}
        assertTrue(stopped.get(10,TimeUnit.SECONDS));assertTrue(created.session.root!!.admissionClosed);assertFalse(created.session.detached);assertEquals(0,created.destroyed)
        // The issue reply may have been lost before the native stop callback.
        assertEquals(canonical(ticket),canonical(invoke("issueIntentTicket",issue).getJSONObject("ticket")))
        try {invoke("stageRequest",obj("ticket" to ticket,"expectedNext" to 1L,"command" to obj("businessMethod" to "beginBootstrap","payload" to JSONObject())));fail()}catch(e:FlutterException){assertEquals("CompletionPending",e.code)}
        val cancelled=invoke("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to "cancel"))
        assertEquals("Cancelled",cancelled.text("disposition"));assertFalse(cancelled.flag("grant"));assertEquals(0,created.destroyed)
        assertTrue(created.session.nativeControlSnapshot().getJSONObject("producers").getJSONObject("dartRoot").getJSONObject("work").flag("pendingCancel"))
        invoke("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to "ack"))
        val binding=ready["controlBinding"] as Map<*,*>;val id=uuid();val revision=8L
        val notice=obj("protocol" to 2,"ledgerEpoch" to binding["ledgerEpoch"],"processEpoch" to binding["processEpoch"],"rootId" to binding["rootId"],"generation" to binding["generation"],
            "producer" to "dartRoot","producerCapability" to binding["producerCapability"],"sessionId" to created.session.sessionId,"completionId" to id,"ownerRevision" to revision)
        assertEquals("OwnedScopeClosed",invoke("finishOwnedScope",notice).text("disposition"))
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready,id,revision,"closed"))
        assertEquals(1,created.destroyed);assertTrue(created.messenger.lastReplyPrecededDestroy);assertEquals(0,ledger.v2Count("request_stream"));assertEquals(0,ledger.v2Count("request_producer"))
        result.cancel(true) // WM result itself was never treated as a join/teardown proof.
    }
    private fun initializeWorkManager() {
        androidx.work.testing.WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(androidx.work.testing.SynchronousExecutor()).setTaskExecutor(androidx.work.testing.SynchronousExecutor()).build())
    }
    private fun workCount()=WorkManager.getInstance(app).getWorkInfos(WorkQuery.Builder.fromStates(WorkInfo.State.values().toList()).build()).get().size
    @Test fun diagnosticWakeDoesNotAdmitOrScheduleBeforeDartPolicyAndInactiveFinishLeavesNoControl() {
        initializeWorkManager()
        val prefs=app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
        val last=System.currentTimeMillis();prefs.edit().putLong("diagnostics_last_engine",last).commit()
        val before=workCount();val (_,result)=start(CommunityBackgroundWorker.DIAGNOSTICS_TASK)
        val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        assertEquals(before,workCount());assertEquals(last,prefs.getLong("diagnostics_last_engine",0));assertEquals(0,opens);assertEquals(0,actualGets)
        // An inactive Dart dispatcher does not invoke the budget route.
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready))
        assertTrue(result.get(10,TimeUnit.SECONDS) is ListenableWorker.Result.Success)
        assertEquals(before,workCount());assertEquals(0,opens);assertEquals(0,actualGets);assertEquals(0,ledger.v2Count("request_stream"))
    }
    @Test fun postPolicyDiagnosticBudgetPreservesExistingCadenceKeepAndLegacyChainRetirement() {
        initializeWorkManager()
        val manager=WorkManager.getInstance(app)
        val legacy=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).setInitialDelay(1,TimeUnit.HOURS).build()
        manager.enqueueUniqueWork("community-diagnostics-retry-v1",ExistingWorkPolicy.KEEP,legacy).result.get()
        val (_,result)=start(CommunityBackgroundWorker.DIAGNOSTICS_TASK)
        val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        assertEquals(true,created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"admitDiagnostics",null)["admitted"])
        val last=app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).getLong("diagnostics_last_engine",0)
        assertTrue(last>0)
        assertEquals(false,created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"admitDiagnostics",emptyMap())["admitted"])
        assertEquals(false,created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"admitDiagnostics",null)["admitted"])
        assertEquals(last,app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).getLong("diagnostics_last_engine",0))
        val next=manager.getWorkInfosForUniqueWork("community-diagnostics-next-v2:$last").get()
        assertEquals(1,next.size);assertFalse(next.single().state.isFinished)
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(legacy.id).get()!!.state)
        assertEquals(899999L,CommunityBackgroundWorker.diagnosticsRemaining(1000L,1001L))
        assertEquals(0L,CommunityBackgroundWorker.diagnosticsRemaining(1000L,901000L))
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready));result.get(10,TimeUnit.SECONDS)
        assertEquals(0,opens);assertEquals(0,actualGets)
    }
    private fun invokePlugin(
        method: String,
        args: Map<String, Any?>?,
        control: CampaignControlChannel? = created.control,
    ): Pair<String?, Any?> = awaitPlugin(dispatchPlugin(method, args, control))

    private fun dispatchPlugin(
        method: String, args: Map<String, Any?>?, control: CampaignControlChannel?,
    ): LinkedBlockingQueue<Pair<String?, Any?>> {
        val plugin=CommunityAttestationPlugin()
        for((field,value) in listOf("app" to app,"campaignChannel" to control)) {
            val declared=CommunityAttestationPlugin::class.java.getDeclaredField(field);declared.isAccessible=true;declared.set(plugin,value)
        }
        val response=java.util.concurrent.LinkedBlockingQueue<Pair<String?,Any?>>()
        plugin.onMethodCall(MethodCall(method,args),object:MethodChannel.Result {
            override fun success(result:Any?){response.add(null to result)}
            override fun error(code:String,message:String?,details:Any?){response.add(code to details)}
            override fun notImplemented(){response.add("Unsupported" to null)}
        })
        return response
    }

    private fun awaitPlugin(response: LinkedBlockingQueue<Pair<String?, Any?>>): Pair<String?, Any?> {
        val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
        while(System.nanoTime()<deadline) {shadowOf(Looper.getMainLooper()).idle();response.poll(5,TimeUnit.MILLISECONDS)?.let {return it}}
        throw AssertionError("plugin reply timeout")
    }
    private fun invokePluginBudget(args: Map<String, Any?>?) = invokePlugin("admitDiagnostics", args)

    @Test fun uploadWakeIgnoresItsOwnEngineAndKeepsOneSuccessorForOtherEngines() {
        initializeWorkManager()
        val manager = WorkManager.getInstance(app)
        val driver = checkNotNull(androidx.work.testing.WorkManagerTestInitHelper.getTestDriver(app))
        val unique = "community-upload-wake-v3"
        val task = "community-upload-periodic"
        fun outstanding() = manager.getWorkInfosForUniqueWork(unique).get().filterNot { it.state.isFinished }
        fun request(control: CampaignControlChannel?) {
            val (error, reply) = invokePlugin("scheduleWork", mapOf(
                "unique" to unique, "task" to task, "delay_ms" to 30_000, "policy" to "keep",
            ), control)
            assertNull(error)
            assertEquals(true, (reply as Map<*, *>)["registered"])
        }

        val opening = Any()
        TransferQuarantine.call(app, "transferFenceCommunity", null, opening)
        TransferQuarantine.call(app, "transferEvidence", mapOf("sharedFiles" to emptyList<String>()), opening)
        TransferQuarantine.call(app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to true), opening)
        for (externalWake in listOf(false, true)) {
            request(null)
            val first = outstanding().single()
            driver.setInitialDelayMet(first.id)
            driver.setAllConstraintsMet(first.id)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(WorkInfo.State.RUNNING, manager.getWorkInfoById(first.id).get()!!.state)
            assertEquals(first.id.toString(), created.session.runId)
            val ready = created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "ready", null)
            val sessionId = (ready["completionSession"] as Map<*, *>)["sessionId"]
            assertEquals(true, created.messenger.call(
                CommunityBackgroundWorker.CONTROL, "begin", mapOf("sessionId" to sessionId),
            ))

            if (externalWake) repeat(3) { request(null) }
            request(created.control)
            val successors = outstanding().filter { it.id != first.id }
            assertEquals(if (externalWake) 1 else 0, successors.size)
            created.messenger.invoke(CommunityBackgroundWorker.CONTROL, "finish", completion(ready))
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(WorkInfo.State.SUCCEEDED, manager.getWorkInfoById(first.id).get()!!.state)
            assertEquals(successors.map { it.id }, outstanding().map { it.id })
        }
    }
    @Test fun standardPluginBudgetUsesOriginalSerialAndRejectsPolicyFlagsAndOtherWorkerTasks() {
        initializeWorkManager()
        val (_,result)=start(CommunityBackgroundWorker.DIAGNOSTICS_TASK)
        val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        assertEquals("Invalid",invokePluginBudget(mapOf("isSharingActive" to true)).first)
        val admitted=invokePluginBudget(null);assertNull(admitted.first);assertEquals(true,(admitted.second as Map<*,*>)["admitted"])
        assertEquals(0,opens);assertEquals(0,actualGets)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready));result.get(10,TimeUnit.SECONDS)
    }
    @Test fun standardPluginBudgetCannotBeUsedFromANonDiagnosticWorker() {
        initializeWorkManager()
        val (_,result)=start()
        val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val before=workCount();assertEquals("Unsupported",invokePluginBudget(null).first);assertEquals(before,workCount());assertEquals(0,opens);assertEquals(0,actualGets)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready));result.get(10,TimeUnit.SECONDS)
    }
    private inner class Engine(context:Context):OwnedWorkerEngine {
        override val messenger=Messenger()
        val session=CampaignControl.completionContext.get() ?: throw AssertionError("worker identity was not injected")
        val control=CampaignControlChannel(context,messenger).also {it.ledgerForTest={opens++;ledger}}
        var started=false;var destroyed=0
        var bodyEntered=false
        override fun start(){started=true; if (throwOnEntry) error("fixture_entry_failed")}
        override fun beginInputs() { bodyEntered = true }
        override fun onEngineLoss(action: () -> Unit) { lost = action }
        lateinit var lost: () -> Unit
        override fun sealInputs(onlyUnused: Boolean, drained: () -> Unit): Boolean {
            if (onlyUnused && bodyEntered) return false
            drained()
            return true
        }
        override fun destroy(){messenger.lastReplyPrecededDestroy=messenger.replied;destroyed++;control.detach()}
    }
    private class Messenger:BinaryMessenger {
        val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        private val progress=TestCompletionReceiver()
        var replied=false;var lastReplyPrecededDestroy=false
        override fun send(channel:String,message:ByteBuffer?){fail()}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?){progress.receive(message,callback)}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        @Suppress("UNCHECKED_CAST") fun invoke(channel:String,method:String,args:Map<String,Any?>?):Map<String,Any?> = call(channel, method, args) as Map<String,Any?>
        fun call(channel:String,method:String,args:Map<String,Any?>?):Any? {
            progress.remember(method,args)
            val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip();val responses=LinkedBlockingQueue<ByteBuffer>();replied=false
            handlers.getValue(channel).onMessage(input) {reply ->reply!!.flip();replied=true;responses.add(reply)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline) {shadowOf(Looper.getMainLooper()).idle();responses.poll(5,TimeUnit.MILLISECONDS)?.let {return StandardMethodCodec.INSTANCE.decodeEnvelope(it)}}
            throw AssertionError("native Worker reply timed out")
        }
    }
}
