package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

// User reproduction: official app answer, followed by KakaoTalk for the same report.
// Real native SQLite queue contract; Android OS notification delivery is not simulated.
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class NotificationSenderQueueTest {
    private lateinit var store: ProcessingInboxStore
    private val prefs get() = RuntimeEnvironment.getApplication().getSharedPreferences("sender-fixture", Context.MODE_PRIVATE)
    private val prefix = PrefsInbox.QUEUE
    private val number = "SPP-2610-0000020"

    @Before fun setup() {
        val context = RuntimeEnvironment.getApplication()
        context.deleteDatabase("processing_inbox.db")
        val constructor = ProcessingInboxStore::class.java.getDeclaredConstructor(Context::class.java)
        constructor.isAccessible = true
        store = constructor.newInstance(context)
        prefs.edit().clear().putString("flutter.appMode", "standalone")
            .putString("flutter.standaloneUsername", "fixture").commit()
    }
    @After fun close() { store.close() }

    private fun post(sender: String) {
        assertTrue(NotificationReports.accepts(sender))
        for (report in NotificationReports.extract(listOf("답변 $number"))) {
            store.putNotification(prefs, prefix, report, packageName = sender)
        }
    }
    @Suppress("UNCHECKED_CAST")
    private fun read() = store.read(prefs, prefix, emptyList(), "worker")["pending"] as List<Map<String, String>>
    private fun ack(batch: List<Map<String, String>>) =
        store.acknowledge(batch.map { "flutter." + it.getValue("key") }, "worker")
    private fun count(table: String) = store.readableDatabase.rawQuery("SELECT COUNT(*) FROM $table", null).use {
        assertTrue(it.moveToFirst()); it.getInt(0)
    }

    @Test fun bothSendersBeforeClaimCoalesceToOneLookup() {
        post("kr.go.safepeople")
        post("com.kakao.talk")
        assertEquals(2, count("notification_receipts"))
        assertEquals(1, count("events"))
        val batch = read()
        assertEquals(listOf(number), batch.map { it["value"] })
        ack(batch)
        assertFalse(store.hasPending(prefs, prefix))
    }

    @Test fun kakaoAfterOfficialCompletionIsNewWorkEvenWithinTwoMinutes() {
        post("kr.go.safepeople")
        val official = read()
        ack(official)
        assertFalse(store.hasPending(prefs, prefix))
        post("com.kakao.talk")
        val kakao = read()
        assertEquals(listOf(number), kakao.map { it["value"] })
        assertNotEquals(official.single()["key"], kakao.single()["key"])
        assertEquals(2, count("notification_receipts"))
        assertEquals(2, count("events"))
        ack(kakao)
        assertFalse(store.hasPending(prefs, prefix))
    }

    @Test fun kakaoWhileOfficialIsClaimedSurvivesFirstAck() {
        post("kr.go.safepeople")
        val official = read()
        post("com.kakao.talk")
        ack(official)
        val kakao = read()
        assertEquals(listOf(number), kakao.map { it["value"] })
        assertNotEquals(official.single()["key"], kakao.single()["key"])
        ack(kakao)
        assertFalse(store.hasPending(prefs, prefix))
    }
}
