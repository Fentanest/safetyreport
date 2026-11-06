package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Intent
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class SyncForegroundServiceTest {
    @After fun cleanup() { SyncForegroundService.stoppedListener = null }

    @Test fun externalDestroyReportsActiveOwner() {
        val stopped = mutableListOf<Pair<String, String>>()
        SyncForegroundService.stoppedListener = { owner, reason -> stopped.add(owner to reason) }
        val service = Robolectric.buildService(SyncForegroundService::class.java).create()
        service.get().onStartCommand(Intent(RuntimeEnvironment.getApplication(), SyncForegroundService::class.java)
            .setAction(SyncForegroundService.ACTION_START)
            .putExtra(SyncForegroundService.EXTRA_OWNER, "external-owner"), 0, 1)
        assertEquals("external-owner", SyncForegroundService.activeOwner)
        service.destroy()
        assertEquals(listOf("external-owner" to "destroyed"), stopped)
        assertNull(SyncForegroundService.activeOwner)
    }

    @Test fun timeoutThenDestroyReportsSameOwnerAndTimeoutFirst() {
        val stopped = mutableListOf<Pair<String, String>>()
        SyncForegroundService.stoppedListener = { owner, reason -> stopped.add(owner to reason) }
        val service = Robolectric.buildService(SyncForegroundService::class.java).create()
        service.get().onStartCommand(Intent(RuntimeEnvironment.getApplication(), SyncForegroundService::class.java)
            .setAction(SyncForegroundService.ACTION_START)
            .putExtra(SyncForegroundService.EXTRA_OWNER, "timeout-owner"), 0, 1)
        service.get().onTimeout(1, 1)
        service.destroy()
        // Dart consumes the first active-owner signal; the follow-up is ignored.
        assertEquals(listOf("timeout-owner" to "timeout", "timeout-owner" to "destroyed"), stopped)
        assertNull(SyncForegroundService.activeOwner)
    }
}
