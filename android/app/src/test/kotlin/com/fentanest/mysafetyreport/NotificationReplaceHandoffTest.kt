package com.fentanest.mysafetyreport

import android.content.Context
import android.content.SharedPreferences
import android.os.Looper
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import androidx.work.impl.model.WorkName
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import com.google.common.util.concurrent.ListenableFuture
import java.time.Duration
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

/**
 * Review notifbackoff-75526eb3: an outside identity change while NotificationWork runs replaces the running worker
 * (the new run is not a dependent of the old run's retry). Two edges of that rule:
 * - the running worker committing a new identity itself is not an outside change and must not cancel itself;
 * - the run that follows a replaced worker waits for its teardown instead of taking a retry wait.
 * Real application listener, native inbox and WorkManager database; no Flutter engine.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = SafetyReportApplication::class, sdk = [28])
@LooperMode(LooperMode.Mode.PAUSED)
class NotificationReplaceHandoffTest {
    private val context get() = RuntimeEnvironment.getApplication()
    private val prefs get() = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private lateinit var app: SafetyReportApplication
    private lateinit var wm: WorkManagerImpl
    private lateinit var oldId: String
    private lateinit var identity: JSONObject

    private fun <T> field(name: String): T =
        @Suppress("UNCHECKED_CAST") (NotificationWork::class.java.getDeclaredField(name).apply { isAccessible = true }.get(null) as T)
    private val active get() = field<AtomicBoolean>("active")
    private val superseded get() = field<AtomicBoolean>("superseded")
    private val ownIdentity get() = field<AtomicReference<String?>>("ownIdentity")

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication() as SafetyReportApplication
        active.set(false); superseded.set(false); ownIdentity.set(null)
        ProcessingInboxStore::class.java.getDeclaredField("instance").apply { isAccessible = true; (get(null) as? ProcessingInboxStore)?.close(); set(null, null) }
        context.deleteDatabase("processing_inbox.db")
        prefs.edit().clear().putString("flutter.appMode", "standalone").putString("flutter.standaloneUsername", "synthetic").commit()
        identity = JSONObject(mapOf("version" to 1, "owner" to "synthetic-owner", "queue_owner" to "synthetic-owner:data",
            "identity" to "old-login", "native_generation" to 0, "last_success_at" to 1L))
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, identity.toString()).commit()
        ProcessingInboxStore.get(context).put(PrefsInbox.QUEUE, "synthetic", scope = ProcessingInboxStore.get(context).scope(prefs, PrefsInbox.QUEUE))
        WorkManagerTestInitHelper.initializeTestWorkManager(context, Configuration.Builder().setExecutor(SynchronousExecutor()).build())
        wm = WorkManagerImpl.getInstance(context)
        val request = OneTimeWorkRequest.Builder(NotificationWork::class.java)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build()
        oldId = request.id.toString()
        wm.workDatabase.workSpecDao().insertWorkSpec(request.workSpec)
        wm.workDatabase.workNameDao().insert(WorkName("notification-processing", oldId))
        wm.workDatabase.workSpecDao().setState(WorkInfo.State.RUNNING, oldId)
        settle()
    }

    @After fun cleanup() {
        active.set(false); superseded.set(false); ownIdentity.set(null)
        val l = SafetyReportApplication::class.java.getDeclaredField("userActionListener").apply { isAccessible = true }.get(app) as SharedPreferences.OnSharedPreferenceChangeListener
        prefs.unregisterOnSharedPreferenceChangeListener(l)
        await(wm.cancelAllWork().result); wm.closeDatabase(); WorkManagerImpl.setDelegate(null)
        ProcessingInboxStore::class.java.getDeclaredField("instance").apply { isAccessible = true; (get(null) as? ProcessingInboxStore)?.close(); set(null, null) }
    }

    private fun <T> await(f: ListenableFuture<T>): T {
        repeat(500) { shadowOf(Looper.getMainLooper()).idle(); if (f.isDone) return f.get(); Thread.sleep(5) }
        return f.get(1, TimeUnit.SECONDS)
    }
    private val main get() = shadowOf(Looper.getMainLooper())
    private fun settle() { repeat(100) { shadowOf(Looper.getMainLooper()).idle(); Thread.sleep(5) } }
    private fun unfinished() = await(wm.getWorkInfosForUniqueWork("notification-processing")).filter { !it.state.isFinished }

    @Test fun aRunningWorkersOwnNewIdentityDoesNotReplaceIt() {
        val oldStamp = ClientGateGuard.configStamp(prefs)
        active.set(true)
        identity.put("identity", "renewed-by-this-worker").put("last_success_at", 2L)
        // What notificationWorkCommitIdentity does: mark the identity as its own, then write it.
        ownIdentity.set(identity.toString())
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, identity.toString()).commit(); settle()
        assertNotEquals(oldStamp, ClientGateGuard.configStamp(prefs))
        val left = unfinished()
        assertEquals("the worker carrying the new identity keeps running", listOf(oldId), left.map { it.id.toString() })
        assertEquals(WorkInfo.State.RUNNING, left.single().state)
        assertFalse(superseded.get())
    }

    @Test fun anOutsideNewIdentityReplacesTheRunningWorker() {
        active.set(true)
        identity.put("identity", "outside-login").put("last_success_at", 2L)
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, identity.toString()).commit(); settle()
        val left = unfinished()
        assertEquals(1, left.size)
        assertNotEquals("the obsolete run is cancelled, not waited for", oldId, left.single().id.toString())
        assertEquals(WorkInfo.State.ENQUEUED, left.single().state)
        // REPLACE cancels the old work and deletes its row: its retry result has nowhere to land.
        assertNull(wm.workDatabase.workSpecDao().getWorkSpec(oldId))
        assertTrue(superseded.get())
    }

    private fun startNoPendingWorker(): ListenableFuture<ListenableWorker.Result> {
        // Nothing pending: an admitted worker finishes with success without starting a Flutter engine.
        ProcessingInboxStore.get(context).writableDatabase.delete("events", null, null)
        return TestListenableWorkerBuilder<NotificationWork>(context).build().startWork()
    }

    @Test fun theRunAfterAReplacedWorkerWaitsForItsTeardownInsteadOfRetrying() {
        active.set(true); superseded.set(true)
        val result = startNoPendingWorker()
        settle(); main.idleFor(Duration.ofSeconds(5))
        assertFalse("waits while the replaced worker tears down", result.isDone)
        active.set(false)
        main.idleFor(Duration.ofMillis(250))
        assertEquals(ListenableWorker.Result.success(), await(result))
        assertFalse(superseded.get())
    }

    @Test fun theWaitIsBounded() {
        active.set(true); superseded.set(true)
        val result = startNoPendingWorker()
        settle(); main.idleFor(Duration.ofSeconds(61))
        assertEquals(ListenableWorker.Result.retry(), await(result))
    }

    @Test fun aSecondWorkerBesideANormalRunStillRetries() {
        active.set(true)
        assertEquals(ListenableWorker.Result.retry(), await(startNoPendingWorker()))
    }
}
