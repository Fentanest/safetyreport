package com.fentanest.mysafetyreport

import android.app.Application
import android.app.NotificationManager
import android.content.Context
import android.os.Looper
import androidx.work.*
import androidx.work.impl.utils.taskexecutor.WorkManagerTaskExecutor
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import kotlin.coroutines.EmptyCoroutineContext
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class NotificationWorkTest {
    private val context get() = RuntimeEnvironment.getApplication()
    private val prefs get() = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private val notices get() = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private lateinit var store: ProcessingInboxStore

    @Before fun setup() {
        resetStore()
        context.deleteDatabase("processing_inbox.db")
        prefs.edit().clear().commit()
        context.getSharedPreferences("NotificationWork", Context.MODE_PRIVATE).edit().clear().commit()
        store = ProcessingInboxStore.get(context)
    }

    @After fun cleanup() { resetStore() }

    private fun resetStore() {
        ProcessingInboxStore::class.java.getDeclaredField("instance").apply {
            isAccessible = true
            (get(null) as? ProcessingInboxStore)?.close()
            set(null, null)
        }
    }

    private fun uncertain(id: String): String {
        val key = store.put(PrefsInbox.ENQUEUE, "SPP-2610-1234567",
            PrefsInbox.ENQUEUE + "native.notification.$id", store.scope(prefs, PrefsInbox.ENQUEUE))
        prefs.edit().putBoolean("flutter.crawl_legacy_enqueue_uncertain." + key.removePrefix("flutter."), true).commit()
        return key
    }

    private fun resolve(key: String) {
        store.writableDatabase.execSQL("UPDATE events SET terminal=1 WHERE event_key=?", arrayOf(key))
    }

    private fun worker(): NotificationWork {
        val direct = Executor { it.run() }
        return NotificationWork(context, WorkerParameters(UUID.randomUUID(), Data.EMPTY, emptyList(),
            WorkerParameters.RuntimeExtras(), 0, 0, direct, EmptyCoroutineContext,
            WorkManagerTaskExecutor(direct), object : WorkerFactory() {
                override fun createWorker(context: Context, name: String, params: WorkerParameters): ListenableWorker? = null
            }, ProgressUpdater { _, _, _ -> error("unexpected progress") },
            ForegroundUpdater { _, _, _ -> error("unexpected foreground") }))
    }

    private fun set(worker: NotificationWork, name: String, value: Any) {
        NotificationWork::class.java.getDeclaredField(name).apply { isAccessible = true; set(worker, value) }
    }

    private fun drain(worker: NotificationWork) {
        val io = NotificationWork::class.java.getDeclaredField("io").apply { isAccessible = true }.get(worker) as ExecutorService
        val deadline = System.nanoTime() + 5_000_000_000L
        while (!io.isTerminated && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(5)
        }
        assertTrue("worker completion timed out", io.isTerminated)
    }

    // Complete the real worker after its Dart processing boundary, without starting a Flutter engine.
    private fun finish(success: Boolean = true, admitted: Boolean = true) {
        val worker = worker()
        set(worker, "hadPending", true)
        set(worker, "admitted", admitted)
        set(worker, "stamp", ClientGateGuard.configStamp(prefs))
        NotificationWork::class.java.getDeclaredMethod("finish", Boolean::class.javaPrimitiveType).apply {
            isAccessible = true
            invoke(worker, success)
        }
        drain(worker)
    }

    private fun idleCycle() {
        val worker = worker()
        val future = worker.startWork()
        drain(worker)
        assertEquals(ListenableWorker.Result.success(), future.get())
    }

    private fun assertNoProcessingNotice() {
        assertTrue(notices.activeNotifications.isEmpty())
    }

    @Test fun retriesRemainQuietAfterRestart() {
        uncertain("a")
        finish()
        assertNoProcessingNotice()
        notices.cancelAll() // User dismisses the notice.
        resetStore()
        store = ProcessingInboxStore.get(context)
        repeat(3) { idleCycle(); assertTrue(notices.activeNotifications.isEmpty()) }
        assertTrue(store.hasUncertain(prefs))
        assertFalse(store.hasPending(prefs, PrefsInbox.ENQUEUE))
    }

    @Test fun idleAndCompletedWorkersNeverPostProcessingNotices() {
        uncertain("a")
        idleCycle()
        assertTrue(notices.activeNotifications.isEmpty())
        finish() // Finishing does not ACK the uncertain queue entry.
        assertNoProcessingNotice()
    }

    @Test fun sameSetDoesNotReturnAfterOtherWorkSucceedsOrFails() {
        uncertain("a")
        finish()
        assertNoProcessingNotice()
        notices.cancelAll()
        finish(success = false)
        assertTrue(notices.activeNotifications.isEmpty())
        finish()
        assertTrue(notices.activeNotifications.isEmpty())
    }

    @Test fun uncertainSetsStayDurableWithoutProcessingPushes() {
        val a = uncertain("a")
        finish()
        notices.cancelAll()
        val b = uncertain("b")
        finish(success = false)
        assertNoProcessingNotice()
        notices.cancelAll()
        resolve(a)
        uncertain("c") // Same count, different event identity.
        finish()
        assertNoProcessingNotice()
        notices.cancelAll()
        resolve(b)
        finish()
        assertNoProcessingNotice()
        notices.cancelAll()
        finish()
        assertTrue(notices.activeNotifications.isEmpty())
    }

    @Test fun successfulReceiptAndUncertaintyAreBothQuiet() {
        val a = uncertain("a")
        finish()
        notices.cancelAll()
        prefs.edit().putString("flutter.crawl_legacy_enqueue_sent_keys",
            io.flutter.plugins.sharedpreferences.JSON_LIST_PREFIX + org.json.JSONArray(listOf(a.removePrefix("flutter."))).toString()).commit()
        finish()
        assertTrue(notices.activeNotifications.isEmpty())
        notices.cancelAll()
        prefs.edit().remove("flutter.crawl_legacy_enqueue_sent_keys").commit()
        finish()
        assertNoProcessingNotice()
    }

    @Test fun scopeSwitchDoesNotForgetAlreadyNotifiedSet() {
        uncertain("a")
        finish()
        notices.cancelAll()
        prefs.edit().putString("flutter.baseUrl", "https://other.invalid").commit()
        idleCycle()
        uncertain("b")
        finish()
        assertNoProcessingNotice()
        notices.cancelAll()
        prefs.edit().remove("flutter.baseUrl").commit()
        finish()
        assertTrue(notices.activeNotifications.isEmpty())
    }

    @Test fun unadmittedWorkerDoesNotNotifyOrConsumeReceipt() {
        uncertain("a")
        finish(success = false, admitted = false)
        assertTrue(notices.activeNotifications.isEmpty())
        finish()
        assertNoProcessingNotice()
    }
    @Test fun oldNotificationWorkNoticeIsRemovedOnSafeWorkerStart() {
        NotificationWork.notice(context, "synthetic old notice", "synthetic")
        assertEquals(1, notices.activeNotifications.size)
        idleCycle()
        assertTrue(notices.activeNotifications.isEmpty())
    }

    @Test fun ordinaryFailureIsQuietAndKeepsPendingWork() {
        val key = store.put(PrefsInbox.ENQUEUE, "synthetic", scope = store.scope(prefs, PrefsInbox.ENQUEUE))
        finish(success = false)
        assertTrue(notices.activeNotifications.isEmpty())
        val row = store.readableDatabase.rawQuery("SELECT terminal FROM events WHERE event_key=?", arrayOf(key))
        row.use { assertTrue(it.moveToFirst()); assertEquals(0, it.getInt(0)) }
    }

    @Test fun rejectedSmsWorkReturnsRetryAndPendingOutlivesNineDayOldReceipt() {
        prefs.edit().putString("flutter.appMode", "standalone")
            .putString("flutter.standaloneUsername", "synthetic").putString(NotificationSources.KEY, "1:sms").commit()
        org.robolectric.shadows.ShadowTelephony.ShadowSms.setDefaultSmsPackage("fixture.sms")
        store.putNotification(prefs, PrefsInbox.QUEUE, "SPP-2026-0000001", "fixture.sms")
        for (reason in listOf("blocked", "needs_foreground", "scope_changed", "retry", "grace_expired", "official_login_required", "timeout")) {
            store.read(prefs, PrefsInbox.QUEUE, emptyList(), "synthetic-worker")
            val worker = worker()
            set(worker, "hadPending", true)
            set(worker, "completionReason", reason)
            @Suppress("UNCHECKED_CAST")
            (NotificationWork::class.java.getDeclaredField("owners").apply { isAccessible = true }.get(worker) as MutableSet<String>).add("synthetic-worker")
            val future = androidx.concurrent.futures.CallbackToFutureAdapter.getFuture<ListenableWorker.Result> { callback ->
                set(worker, "completion", callback)
                NotificationWork::class.java.getDeclaredMethod("finish", Boolean::class.javaPrimitiveType).apply {
                    isAccessible = true; invoke(worker, false)
                }
                "synthetic SMS denial"
            }
            drain(worker)
            assertEquals(reason, ListenableWorker.Result.retry(), future.get())
            assertEquals(1, store.pendingCount(prefs, PrefsInbox.QUEUE))
            store.readableDatabase.rawQuery("SELECT terminal,claim_owner FROM events", null).use {
                assertTrue(it.moveToFirst()); assertEquals(0, it.getInt(0)); assertTrue(it.isNull(1))
            }
        }
        // Persist every time-bearing receipt/claim as nine days old. Events themselves
        // have no expiry column: receipt cleanup must not delete pending obligations.
        val nineDaysAgo = System.currentTimeMillis() - java.time.Duration.ofDays(9).toMillis()
        store.writableDatabase.execSQL("UPDATE notification_receipts SET created_at=?", arrayOf(nineDaysAgo))
        store.writableDatabase.execSQL("UPDATE events SET claim_until=?", arrayOf(nineDaysAgo))
        resetStore()
        store = ProcessingInboxStore.get(context)
        assertEquals(1, store.pendingCount(prefs, PrefsInbox.QUEUE))
        store.putNotification(prefs, PrefsInbox.QUEUE, "SPP-2026-0000002", "fixture.sms")
        store.readableDatabase.rawQuery("SELECT COUNT(*) FROM notification_receipts WHERE created_at=?", arrayOf(nineDaysAgo.toString())).use {
            assertTrue(it.moveToFirst()); assertEquals(0, it.getInt(0))
        }
        @Suppress("UNCHECKED_CAST")
        val batch = store.read(prefs, PrefsInbox.QUEUE, emptyList(), "later-worker")["pending"] as List<Map<String, String>>
        assertEquals(setOf("SPP-2026-0000001", "SPP-2026-0000002"), batch.map { it["value"] }.toSet())
        store.acknowledge(batch.filter { it["value"] == "SPP-2026-0000001" }.map { "flutter." + it.getValue("key") }, "later-worker")
        assertEquals(1, store.pendingCount(prefs, PrefsInbox.QUEUE))
    }

}
