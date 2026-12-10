package com.fentanest.app_file_storage

import android.app.Application
import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull

/**
 * S20 device defect (DEVICE-S20-PREVIEW-E2E): `transferFenceCommunity` sent with no arguments made the plugin cast null
 * to Map and the catch replaced the cause with a bare FILE_STORAGE, so the community store never opened. These calls
 * go through the REAL plugin handler and the Flutter standard codec (no fake channel): attach the plugin to a
 * messenger that records the handler, encode a MethodCall exactly as Dart does and decode the reply envelope.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [29])
class PluginTransferDispatchTest {
    private lateinit var app: Application
    private lateinit var plugin: AppFileStoragePlugin
    private var handler: BinaryMessenger.BinaryMessageHandler? = null

    private val messenger = object : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) = Unit
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (channel == "com.fentanest.app_file_storage/files") this@PluginTransferDispatchTest.handler = handler
        }
    }

    @Before fun attach() {
        app = RuntimeEnvironment.getApplication()
        TransferQuarantine.processFence = false
        plugin = AppFileStoragePlugin()
        val binding = FlutterPlugin.FlutterPluginBinding::class.java.constructors.single()
            .newInstance(app, null, messenger, null, null, null, null) as FlutterPlugin.FlutterPluginBinding
        plugin.onAttachedToEngine(binding)
    }

    @After fun reset() { TransferQuarantine.processFence = false; RestartControl.port = null }

    /** Sends one call through the plugin handler; returns the success value or throws the decoded FlutterException. */
    private fun send(method: String, arguments: Any?): CompletableFuture<ByteBuffer?> {
        val reply = CompletableFuture<ByteBuffer?>()
        // The codec leaves the position at the end; the engine delivers messages from position 0.
        val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, arguments)).apply { flip() }
        handler!!.onMessage(message) { reply.complete(it) }
        return reply
    }

    private fun receive(reply: CompletableFuture<ByteBuffer?>): Any? {
        val deadline = System.currentTimeMillis() + 10_000
        while (!reply.isDone && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(5)
        }
        assertTrue("channel replied", reply.isDone)
        return StandardMethodCodec.INSTANCE.decodeEnvelope(reply.get()!!.apply { rewind() })
    }

    private fun invoke(method: String, arguments: Any?): Any? = receive(send(method, arguments))

    @Test fun foregroundWaitDoesNotOccupyFileQueueOrFinishBeforeActualIo() {
        val admission = checkNotNull(TransferQuarantine.tryAdmitWorker())
        val joined = admission.constructEngine { checkNotNull(TransferQuarantine.trackConstructingWorkerDrain()) }
        val release = CountDownLatch(1)
        val opened = CountDownLatch(1)
        val io = Executors.newSingleThreadExecutor()
        val file = java.io.File(app.cacheDir, "worker-transfer-drain")
        val work = io.submit {
            try {
                java.io.RandomAccessFile(file, "rw").use {
                    it.writeByte(1)
                    opened.countDown()
                    check(release.await(10, TimeUnit.SECONDS))
                    it.writeByte(2)
                    it.fd.sync()
                }
            } finally { joined() }
        }
        try {
            assertTrue(opened.await(10, TimeUnit.SECONDS))
            val ticket = invoke("transferFenceCommunity", null) as Map<*, *>
            val waiting = send("transferAwaitCommunityFence", ticket)
            admission.close() // The terminal request cannot settle the open writer.
            assertNotNull(invoke("dbOwner", emptyMap<String, Any>()))
            assertFalse(waiting.isDone)
            assertEquals(false, invoke("transferCommunityOpenAllowed", null))
            assertEquals(null, TransferQuarantine.tryAdmitWorker())
            release.countDown()
            work.get(10, TimeUnit.SECONDS)
            assertEquals("ready", receive(waiting))
            assertEquals(null, invoke("transferFenceCommunity", null))
            assertEquals(null, TransferQuarantine.tryAdmitWorker())
            invoke("transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
            checkNotNull(TransferQuarantine.tryAdmitWorker()).close()
        } finally {
            release.countDown()
            work.get(10, TimeUnit.SECONDS)
            admission.close()
            io.shutdown()
            file.delete()
        }
    }

    @Test fun waitingPriorityAndWakeStayWithTheCurrentEngineGeneration() {
        val firstWorker = checkNotNull(TransferQuarantine.tryAdmitWorker())
        val secondWorker = checkNotNull(TransferQuarantine.tryAdmitWorker())
        val old = Any()
        val foreground = Any()
        val competing = Any()
        fun fence(engine: Any) = TransferQuarantine.call(app, "transferFenceCommunity", null, engine)
        val oldTicket = fence(old)
        val obsolete = mutableListOf<String>()
        TransferQuarantine.awaitCommunityFence(foreground, oldTicket, obsolete::add)
        assertEquals(listOf("detached"), obsolete)
        obsolete.clear()
        TransferQuarantine.awaitCommunityFence(old, oldTicket, obsolete::add)
        secondWorker.close()
        assertTrue(obsolete.isEmpty())
        TransferQuarantine.detachForeground(old, fileQueueDrained = true)
        assertEquals(listOf("detached"), obsolete)
        val newTicket = fence(foreground)
        val wake = mutableListOf<String>()
        TransferQuarantine.awaitCommunityFence(foreground, oldTicket, obsolete::add)
        TransferQuarantine.awaitCommunityFence(foreground, newTicket, wake::add)
        assertTrue(wake.isEmpty())
        firstWorker.close()
        firstWorker.close()
        assertEquals(listOf("ready"), wake)
        assertEquals(listOf("detached", "detached"), obsolete)
        assertEquals(null, TransferQuarantine.tryAdmitWorker())
        assertTrue(fence(competing) is Map<*, *>)
        assertEquals(null, fence(foreground))
        TransferQuarantine.detachForeground(old, fileQueueDrained = true)
        assertTrue(TransferQuarantine.processFence)
        TransferQuarantine.call(app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to false), foreground)
        TransferQuarantine.detachForeground(competing, fileQueueDrained = true)
        checkNotNull(TransferQuarantine.tryAdmitWorker()).close()
    }

    @Test fun lastWorkerCanReleaseBetweenTicketAndAwait() {
        val admission = checkNotNull(TransferQuarantine.tryAdmitWorker())
        try {
            val ticket = invoke("transferFenceCommunity", null) as Map<*, *>
            admission.close()
            assertEquals("ready", invoke("transferAwaitCommunityFence", ticket))
        } finally {
            admission.close()
            assertEquals(null, invoke("transferFenceCommunity", null))
            invoke("transferReleaseCommunityFence", mapOf("allowSharedWork" to false))
        }
    }

    @Test fun lateDetachDoesNotCancelTheReplacementEnginesWaitingTicket() {
        val admission = checkNotNull(TransferQuarantine.tryAdmitWorker())
        val old = Any()
        val replacement = Any()
        fun fence(engine: Any) = TransferQuarantine.call(app, "transferFenceCommunity", null, engine)
        try {
            val oldWake = mutableListOf<String>()
            TransferQuarantine.awaitCommunityFence(old, fence(old), oldWake::add)
            TransferQuarantine.detachForeground(old)
            assertEquals(listOf("detached"), oldWake)

            val newWake = mutableListOf<String>()
            TransferQuarantine.awaitCommunityFence(replacement, fence(replacement), newWake::add)
            TransferQuarantine.detachForeground(old, fileQueueDrained = true)
            assertTrue("the old engine's file-queue callback must leave the new waiter alone", newWake.isEmpty())
            admission.close()
            assertEquals(listOf("ready"), newWake)
        } finally {
            admission.close()
            TransferQuarantine.detachForeground(old, fileQueueDrained = true)
            TransferQuarantine.detachForeground(replacement, fileQueueDrained = true)
        }
    }

    @Test fun detachedWorkersDatabaseHandleMustBeClosedBeforeForegroundCanRead() {
        val workerOwner = "transfer-drain-worker"
        val claimant = "transfer-drain-foreground"
        val host = "abcdef01"
        val handle = 41
        val database = app.getDatabasePath("community.db").canonicalFile
        check(database.parentFile!!.isDirectory || database.parentFile!!.mkdirs())
        val admission = checkNotNull(TransferQuarantine.tryAdmitWorker())
        admission.constructEngine {
            DatabaseBridge.attach(workerOwner, workerDrained = checkNotNull(TransferQuarantine.trackConstructingWorkerDrain()))
        }
        DatabaseBridge.attach(claimant)
        val token = DatabaseBridge.call(app, "dbConnect", mapOf(
            "path" to database.path, "role" to "pending", "hostId" to host, "reservation" to 1,
        ), workerOwner) as String
        val sql = SQLiteDatabase.openOrCreateDatabase(database, null)
        val foreground = Any()
        fun fence() = TransferQuarantine.call(app, "transferFenceCommunity", null, foreground)
        val claim = DatabaseBridge.claim(database, claimant).getValue("claimId") as String
        try {
            DatabaseBridge.call(app, "dbTag", mapOf("token" to token, "hostId" to host, "sqliteId" to handle), workerOwner)
            val ticket = fence() as Map<*, *>
            val wake = mutableListOf<String>()
            TransferQuarantine.awaitCommunityFence(foreground, ticket, wake::add)
            assertEquals(1, DatabaseBridge.detach(workerOwner))
            admission.close()
            assertEquals("detached DB is eligible only for reclaim", listOf("reclaim"), wake)
            assertEquals("the detached handle still fences the snapshot", ticket, fence())

            TransferQuarantine.awaitCommunityFence(foreground, ticket, wake::add)
            assertEquals(0, DatabaseBridge.finish(claim, workerOwner, database, host, listOf(handle + 1)))
            assertEquals(listOf("reclaim"), wake)
            assertTrue(sql.isOpen)

            sql.close()
            assertEquals(1, DatabaseBridge.finish(claim, workerOwner, database, host, listOf(handle)))
            assertEquals(listOf("reclaim", "ready"), wake)
            assertEquals(null, fence())
        } finally {
            sql.close()
            DatabaseBridge.detach(workerOwner)
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to token), workerOwner)
            DatabaseBridge.claimDone(claim, -1)
            DatabaseBridge.detach(claimant)
            admission.close()
            TransferQuarantine.detachForeground(foreground, fileQueueDrained = true)
            SQLiteDatabase.deleteDatabase(database)
        }
    }

    @Test fun argumentFreeTransferMethodsAcceptNoArguments() {
        assertEquals(null, invoke("transferFenceCommunity", null))
        assertTrue(TransferQuarantine.processFence)
        assertEquals(false, invoke("transferCommunityOpenAllowed", null))
        assertEquals(null, invoke("transferReleaseCommunityFence", mapOf("allowSharedWork" to false)))
        assertEquals(true, invoke("transferCommunityOpenAllowed", null))
        // An empty map is the same "no arguments".
        assertEquals(null, invoke("transferFenceCommunity", emptyMap<String, Any>()))
        assertEquals(null, invoke("transferReleaseCommunityFence", mapOf("allowSharedWork" to false)))
    }

    @Test fun manifestIncarnationsDispatchReadsWithoutArguments() {
        // No quarantine on this device: an empty list through the real plugin + codec.
        assertTrue((invoke("transferManifestIncarnations", null) as List<*>).isEmpty())
        assertTrue((invoke("transferManifestIncarnations", emptyMap<String, Any>()) as List<*>).isEmpty())
    }

    @Test fun aWrongArgumentShapeIsATypedErrorThatKeepsItsCause() {
        for ((method, arguments) in listOf(
            "transferQuarantineMove" to null,
            "transferQuarantineMove" to mapOf("id" to 7),
            "transferEvidence" to mapOf("sharedFiles" to "not-a-list"),
            "transferFenceCommunity" to mapOf("unexpected" to true),
            // The same contract for every method that requires a map: the DB bridge methods too.
            "dbOwner" to null,
        )) {
            try {
                invoke(method, arguments)
                fail("$method $arguments must fail")
            } catch (e: FlutterException) {
                assertEquals("$method $arguments", "CHANNEL_ARGUMENTS", e.code)
                val details = e.details as Map<*, *>
                assertEquals(method, details["method"])
                assertEquals("com.fentanest.app_file_storage.ChannelArgumentsInvalid", details["error"])
            }
        }
    }

    /** D274 I0-4: the restart methods through the real handler and codec. */
    @Test fun restartEligibilityAndClaimAreTypedThroughTheRealChannel() {
        RestartControl.port = null
        assertEquals(mapOf("verdict" to "unreadable", "reason" to "port_missing", "planPhase" to null, "planBound" to null),
            invoke("transferRestartEligibility", null))
        var refuse = true
        RestartControl.port = object : RestartControlPort {
            override fun eligibility(context: android.content.Context) =
                RestartEligibility(RestartVerdict.NOT_ELIGIBLE, "recovery_in_progress", "awaiting_source", "8c2f1a3e-1b2c-4d5e-8f90-a1b2c3d4e5f6")
            override fun controlLineage(context: android.content.Context) = emptyList<String>()
            override fun claimColdOwner(context: android.content.Context) { if (refuse) throw RestartClaimRefused("control_already_open") }
        }
        assertEquals(mapOf("verdict" to "not_eligible", "reason" to "recovery_in_progress", "planPhase" to "awaiting_source", "planBound" to "8c2f1a3e-1b2c-4d5e-8f90-a1b2c3d4e5f6"),
            invoke("transferRestartEligibility", emptyMap<String, Any>()))
        try {
            invoke("transferRestartClaim", null)
            fail("a refused claim must fail")
        } catch (e: FlutterException) {
            assertEquals("RESTART_CLAIM_REFUSED", e.code)
            assertEquals("control_already_open", e.details)
        }
        refuse = false
        assertEquals(null, invoke("transferRestartClaim", null))
        // transferRestartBegin has its own exact key set; the T2 begin keys are refused.
        for (arguments in listOf(null, mapOf("id" to "11111111-1111-4111-8111-111111111111", "route" to "userRestart", "content" to "sharedFiles", "sharedFiles" to emptyList<String>()))) {
            try {
                invoke("transferRestartBegin", arguments)
                fail("transferRestartBegin $arguments must fail")
            } catch (e: FlutterException) {
                assertEquals("CHANNEL_ARGUMENTS", e.code)
            }
        }
    }

    @Test fun transferQuarantineBeginIsRefusedThroughRealChannel() {
        for (route in listOf("decisiveAbsent", "cRowNeverBound")) {
            val id = "11111111-1111-4111-8111-111111111111"
            try {
                invoke(
                    "transferQuarantineBegin",
                    mapOf("id" to id, "route" to route, "content" to "sharedFiles", "sharedFiles" to emptyList<String>()),
                )
                fail("transferQuarantineBegin ($route) must fail")
            } catch (e: FlutterException) {
                assertEquals("FILE_STORAGE", e.code)
                val details = e.details as Map<*, *>
                assertEquals("transferQuarantineBegin", details["method"])
                assertEquals("java.lang.IllegalArgumentException", details["error"])
            }
            assertFalse(java.io.File(TransferQuarantine.namespace(app), id).exists())
        }
        try {
            invoke("transferQuarantineBegin", mapOf("id" to "11111111-1111-4111-8111-111111111111"))
            fail("missing keys must still fail argument validation")
        } catch (e: FlutterException) {
            assertEquals("CHANNEL_ARGUMENTS", e.code)
        }
    }

    @Test fun anyOtherFailureNamesItsOriginalKindInsteadOfABareFileStorage() {
        try {
            invoke("transferQuarantineMove", mapOf("id" to "11111111-1111-4111-8111-111111111111"))
            fail("moving a quarantine that does not exist must fail")
        } catch (e: FlutterException) {
            assertEquals("FILE_STORAGE", e.code)
            val details = e.details as Map<*, *>
            assertEquals("transferQuarantineMove", details["method"])
            assertTrue("original kind kept: ${details["error"]}", (details["error"] as String).startsWith("java."))
        }
    }
}
