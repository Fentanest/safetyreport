package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import org.json.JSONObject
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class ProcessingIdentityTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val prefs get() = app.getSharedPreferences("identity-test", Context.MODE_PRIVATE)
    private lateinit var store: ProcessingInboxStore
    private fun bind(owner: String = "account-a", queue: String = "account-a:db-1-login-1", generation: Long = 0) {
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, JSONObject(mapOf(
            "version" to 1, "owner" to owner, "queue_owner" to queue,
            "native_generation" to generation)).toString()).commit()
    }
    @Before fun setup() {
        app.deleteDatabase("processing_inbox.db")
        val ctor = ProcessingInboxStore::class.java.getDeclaredConstructor(Context::class.java)
        ctor.isAccessible = true
        store = ctor.newInstance(app)
        prefs.edit().clear().putString("flutter.appMode", "standalone")
            .putString("flutter.standaloneUsername", "official-a").commit()
        bind()
    }
    @After fun cleanup() { store.close() }
    @Suppress("UNCHECKED_CAST") private fun pending() = store.read(prefs, PrefsInbox.QUEUE, emptyList(), "reader")["pending"] as List<Map<String,String>>

    @Test fun cloudFailureCannotChangeQueueIdentityOrHidePendingWork() {
        val scope = store.scope(prefs, PrefsInbox.QUEUE)
        store.put(PrefsInbox.QUEUE, "synthetic", scope = scope)
        prefs.edit().putString("flutter.community_gate_cache_v1", "{\"state\":\"cloud_unavailable\",\"owner\":null}").commit()
        assertEquals(scope, store.scope(prefs, PrefsInbox.QUEUE))
        assertEquals("account-a", ClientGateGuard.authenticatedOwner(prefs))
        assertEquals(1, pending().size)
    }

    @Test fun accountOrRestoredDatabaseDoesNotReadOrAckOldQueue() {
        val key = store.put(PrefsInbox.QUEUE, "synthetic", scope = store.scope(prefs, PrefsInbox.QUEUE))
        for ((owner, queue) in listOf("account-b" to "account-b:db-1-login-1", "account-a" to "account-a:db-2-login-1")) {
            bind(owner, queue)
            assertTrue(pending().isEmpty())
            store.readableDatabase.rawQuery("SELECT terminal FROM events WHERE event_key=?", arrayOf(key)).use {
                assertTrue(it.moveToFirst()); assertEquals(0, it.getInt(0))
            }
        }
    }

    @Test fun configurationAndExplicitDenialFenceAnAlreadyRunningWorker() {
        val stamp = ClientGateGuard.configStamp(prefs)
        prefs.edit().putString("flutter.community_access_revision_v1", "1").commit()
        assertNotEquals(stamp, ClientGateGuard.configStamp(prefs))
        prefs.edit().putLong("flutter.native_config_generation", 1).commit()
        assertEquals("", ClientGateGuard.ownerScope(prefs))
        assertEquals("", ClientGateGuard.authenticatedOwner(prefs))
    }

    @Test fun firstProvenIdentityMayRetainExactlyTheSameLegacyAccountQueue() {
        prefs.edit().remove(ClientGateGuard.PROCESSING_IDENTITY)
            .putString("flutter.community_gate_cache_v1", "{\"state\":\"ok\",\"owner\":\"account-a\"}").commit()
        val legacy = store.scope(prefs, PrefsInbox.QUEUE)
        store.put(PrefsInbox.QUEUE, "synthetic", scope = legacy)
        bind(queue = "account-a") // Dart accepts this only with real same-member/dataset history.
        assertEquals(legacy, store.scope(prefs, PrefsInbox.QUEUE))
        assertEquals(1, pending().size)
    }
    @Test fun anUnboundLegacyQueueIsDiscoveredButNeverReadBeforeIdentityIsVerified() {
        prefs.edit().remove(ClientGateGuard.PROCESSING_IDENTITY)
            .putString("flutter.community_gate_cache_v1", "{\"state\":\"ok\",\"owner\":\"account-a\"}").commit()
        store.put(PrefsInbox.QUEUE, "synthetic", scope = store.scope(prefs, PrefsInbox.QUEUE))
        prefs.edit().putString("flutter.community_gate_cache_v1", "{\"state\":\"cloud_unavailable\",\"owner\":null}").commit()
        assertEquals("", ClientGateGuard.ownerScope(prefs))
        assertTrue(store.hasAnyPending(PrefsInbox.QUEUE))
        assertFalse(store.hasPending(prefs, PrefsInbox.QUEUE))
        assertTrue(pending().isEmpty())
    }

    @Test fun verifiedSameDataReloginFencesOldExecutionWithoutLosingQueueObligations() {
        val row = JSONObject(prefs.getString(ClientGateGuard.PROCESSING_IDENTITY, "")!!)
        row.put("identity", "old-login-identity")
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, row.toString()).commit()
        val scope = store.scope(prefs, PrefsInbox.QUEUE)
        store.put(PrefsInbox.QUEUE, "synthetic", scope = scope)
        val oldExecution = ClientGateGuard.configStamp(prefs)
        row.put("identity", "new-login-identity") // only a real normal same-data check may preserve queue_owner.
        prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, row.toString()).commit()
        assertEquals(scope, store.scope(prefs, PrefsInbox.QUEUE))
        assertNotEquals(oldExecution, ClientGateGuard.configStamp(prefs))
        assertEquals(1, pending().size)
    }

}
