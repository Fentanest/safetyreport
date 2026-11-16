package com.fentanest.mysafetyreport

import android.app.Application
import android.app.Notification
import android.app.Person
import android.os.Bundle
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28, 35])
class SmsNotificationTest {
    private val report = "SPP-2026-1234567"
    private val body = "[Web발신] 안전신문고 신고($report) 처리결과 안내"
    private val sender = Person.Builder().setName("안전신문고").setUri("tel:1600-7395").build()
    private fun notification(title: String = "1600-7395", text: CharSequence? = body) = Notification().apply {
        extras = Bundle().apply { putCharSequence(Notification.EXTRA_TITLE, title); putCharSequence(Notification.EXTRA_TEXT, text) }
    }
    private fun reports(n: Notification) = SmsNotification.read(n).reports

    @Test fun phonePresentationVariantsKeepDigitBoundaries() {
        for (title in listOf("1600-7395", "16007395", "1600 7395", "+82 1600-7395", "+82-1600 - 7395", "안전신문고", "안전신문고 (1600-7395)", "010-1600-7395 홍길동", "홍길동 +82-1600-7395")) {
            assertEquals(title, setOf(report), reports(notification(title)))
        }
        for (title in listOf("11600-7395", "1600-73950", "8216007395", "친구", "안전신문고 친구", "[스팸의심] 안전신문고")) {
            assertTrue(title, reports(notification(title)).isEmpty())
        }
    }
    @Test fun telephoneEvidenceCannotAuthorizeConflictingCompanyName() {
        val n = notification("행정안전부")
        assertFalse(SmsNotification.read(n).accepted)
        n.extras.putParcelableArrayList(Notification.EXTRA_PEOPLE_LIST, arrayListOf(sender))
        assertFalse(SmsNotification.read(n).accepted)
        n.extras.putCharSequence(Notification.EXTRA_TITLE, "안전신문고")
        assertEquals(setOf(report), reports(n))
    }
    @Test fun nonTelephoneUriCannotSupplyPhoneEvidence() {
        val n = notification("업체")
        n.extras.putParcelableArrayList(Notification.EXTRA_PEOPLE_LIST, arrayListOf(Person.Builder().setName("업체").setUri("https://fixture/1600-7395").build()))
        assertFalse(SmsNotification.read(n).accepted)
    }
    @Test fun realMessagingStyleOnlyBodyUsesPersonIdentity() {
        val n = Notification.Builder(RuntimeEnvironment.getApplication(), "fixture")
            .setStyle(Notification.MessagingStyle(Person.Builder().setName("나").build())
                .addMessage(body, 1L, sender)).build()
        // Subject text is not sender evidence; only verified Message bodies are read.
        n.extras.putCharSequence(Notification.EXTRA_TITLE, "안전신문고")
        n.extras.putCharSequence(Notification.EXTRA_TEXT, "신고 보완 요청")
        assertEquals(setOf(report), reports(n))
        assertTrue(SmsNotification.read(n).nonemptyFields and (1 shl 8) != 0)
    }
    @Test fun historicalMessageAndLegacySenderAreRead() {
        val n = Notification.Builder(RuntimeEnvironment.getApplication(), "fixture")
            .setStyle(Notification.MessagingStyle(Person.Builder().setName("나").build())
                .addHistoricMessage(Notification.MessagingStyle.Message(body, 1L, sender))).build()
        assertEquals(setOf(report), reports(n))
        val legacy = notification("안전신문고", null)
        legacy.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
            putCharSequence("sender", "1600-7395"); putCharSequence("text", body)
        }))
        assertEquals(setOf(report), reports(legacy))
    }
    @Test fun expandedBodyFieldsFindReportWithoutRequiringBodyKeyword() {
        for (key in listOf(Notification.EXTRA_TITLE_BIG, Notification.EXTRA_SUB_TEXT, Notification.EXTRA_SUMMARY_TEXT, Notification.EXTRA_BIG_TEXT)) {
            val n = notification(text = null)
            n.extras.putCharSequence(key, "처리결과 $report")
            assertEquals(key, setOf(report), reports(n))
        }
        assertEquals(setOf(report), reports(notification("1600-7395 $report", null)))
        val n = notification(text = null)
        n.extras.putCharSequenceArray(Notification.EXTRA_TEXT_LINES, arrayOf("처리결과 $report", body))
        assertEquals(setOf(report), reports(n))
    }
    @Test fun conversationTitleAndLegacyPeopleAreSenderEvidenceOnly() {
        val n = notification("안전신문고")
        n.extras.putCharSequence(Notification.EXTRA_CONVERSATION_TITLE, "안전신문고")
        assertEquals(setOf(report), reports(n))
        n.extras.remove(Notification.EXTRA_CONVERSATION_TITLE)
        n.extras.putStringArray(Notification.EXTRA_PEOPLE, arrayOf("tel:+82 1600-7395"))
        assertEquals(setOf(report), reports(n))
    }
    @Test fun redactionIsAMarkerAndNeverCreatesReportOrGuessesSender() {
        for (text in listOf("민감한 알림 콘텐츠 숨김", "Sensitive notification content hidden")) {
            val trusted = SmsNotification.read(notification(text = text))
            assertTrue(trusted.accepted); assertTrue(trusted.redactionMarker); assertTrue(trusted.reports.isEmpty())
            val unknown = SmsNotification.read(notification("메시지", text))
            assertFalse(unknown.accepted); assertFalse(unknown.redactionMarker)
        }
        assertFalse(SmsNotification.read(notification(text = "내용이 숨겨져 있어요")).redactionMarker)
    }
    @Test fun shapeDistinguishesMissingAndEmptyFields() {
        val n = notification(text = "")
        val result = SmsNotification.read(n)
        assertTrue(result.presentFields and (1 shl 3) != 0)
        assertEquals(0, result.nonemptyFields and (1 shl 3))
        assertEquals(0, result.presentFields and (1 shl 4))
    }
    @Test fun privateConversationDoesNotReadBodyEvenWithNumberMentions() {
        val n = notification("친구", PoisonText())
        assertFalse(SmsNotification.read(n).accepted)
    }
    @Test fun privateMixedMessagesCannotBorrowTrustedParticipantIdentity() {
        val n = notification("친구", PoisonText())
        n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
            putCharSequence("sender", "친구"); putCharSequence("text", PoisonText())
        }, Bundle().apply { putParcelable("sender_person", sender); putCharSequence("text", body) }))
        assertEquals(setOf(report), reports(n))
        n.extras.putBoolean("android.isGroupConversation", true)
        assertEquals(setOf(report), reports(n))
    }
    @Test fun truncatedLongerReportIsNotAccepted() {
        assertTrue(reports(notification(text = "SPP-2026-123456789")).isEmpty())
        assertTrue(reports(notification(text = "SPP-2026-1234…")).isEmpty())
    }
    @Test fun mixedSummaryPeopleCannotAuthorizePrivateAggregateText() {
        val n = notification("메시지", PoisonText())
        n.extras.putParcelableArrayList(Notification.EXTRA_PEOPLE_LIST,
            arrayListOf(sender, Person.Builder().setName("친구").setUri("tel:01000000000").build()))
        assertFalse(SmsNotification.read(n).accepted)
    }
    @Test fun oldRedactionMarkerDoesNotHideVisibleCurrentReport() {
        val n = notification()
        n.extras.putParcelableArray(Notification.EXTRA_HISTORIC_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", sender); putCharSequence("text", "민감한 알림 콘텐츠 숨김")
        }))
        assertEquals(setOf(report), reports(n))
        assertTrue(SmsNotification.read(n).redactionMarker)
    }
    @Test fun historicalSenderDoesNotAuthorizeCurrentPrivateBody() {
        val n = notification("친구", PoisonText())
        n.extras.putParcelableArray(Notification.EXTRA_HISTORIC_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", sender); putCharSequence("text", body)
        }))
        assertEquals(setOf(report), reports(n)) // Only that trusted historical message; current body stays unread.
    }
    @Test fun sharedDifferentPhoneDoesNotOverrideKnownTitle() {
        val n = notification("안전신문고")
        n.extras.putParcelableArrayList(Notification.EXTRA_PEOPLE_LIST,
            arrayListOf(Person.Builder().setName("안전신문고").setUri("tel:01000000000").build()))
        assertEquals(setOf(report), reports(n))
    }
    @Test fun redactedCurrentMessageDoesNotReplayHistoricalReport() {
        val n = notification(text = "민감한 알림 콘텐츠 숨김")
        n.extras.putParcelableArray(Notification.EXTRA_HISTORIC_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", sender); putCharSequence("text", body)
        }))
        assertTrue(SmsNotification.read(n).redactionMarker)
        assertTrue(reports(n).isEmpty())
    }
    @Test fun invisibleSenderFormattingIsRemovedBeforeExactNameAndNumberComparison() {
        for (control in listOf('\u061c','\u200b','\u200e','\u200f','\u202a','\u202b','\u202c','\u202d','\u202e','\u2060','\u2066','\u2067','\u2068','\u2069','\ufeff')) {
            for (label in listOf("${control}안전신문고", "안전신문고${control}", "안전${control}신문고", "${control}안전신문고${control}", "1600${control}-7395")) {
                val result = SmsNotification.read(notification(label))
                assertEquals(setOf(report), result.reports)
                assertTrue(result.senderFormattingRemoved)
            }
        }
        assertEquals(SmsNotification.Sender.EXACT_NAME, SmsNotification.sender(listOf("\u2068안전신문고\u2069")))
    }
    @Test fun formattedNamesRemainExactAndOtherCfArePreserved() {
        for (label in listOf("\u2068홍길동\u2069", "\u2068안전신문고 고객센터\u2069", "안전\u200c신문고", "안전\u200d신문고", "안전\u00ad신문고", "안전\u180e신문고", "안전\u2061신문고")) {
            assertFalse(label, SmsNotification.read(notification(label, PoisonText())).accepted)
        }
        assertEquals(SmsNotification.Sender.PARTIAL_NAME, SmsNotification.sender(listOf("\u2068안전신문고 고객센터\u2069")))
        assertEquals(SmsNotification.Sender.OTHER, SmsNotification.sender(listOf("1\u20681600-7395")))
        assertEquals(SmsNotification.Sender.OTHER, SmsNotification.sender(listOf("1600-7395\u20690")))
    }
    @Test fun formattedPersonNameAndPhoneUriUseTheSameRules() {
        val n = notification("업체", PoisonText())
        for (peer in listOf(Person.Builder().setName("\u2068안전신문고\u2069").build(),
            Person.Builder().setName("업체").setUri("\u200etel:1600\u2068-7395\u2069").build())) {
            n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
                putParcelable("sender_person", peer); putCharSequence("text", body)
            }))
            assertEquals(setOf(report), reports(n))
            assertTrue(SmsNotification.read(n).senderFormattingRemoved)
        }
    }
    @Test fun reviewerPersonalTitleCannotBorrowPeopleIdentity() {
        val n = notification("친구", "SPP-2026-7654321")
        n.extras.putParcelableArrayList(Notification.EXTRA_PEOPLE_LIST,
            arrayListOf(Person.Builder().setName("안전신문고").build()))
        assertFalse(SmsNotification.read(n).accepted)
        assertTrue(reports(n).isEmpty())
        n.extras.putCharSequence(Notification.EXTRA_TEXT, PoisonText())
        assertFalse(SmsNotification.read(n).accepted)
    }
    @Test fun reviewerPersonalTitleCannotBorrowMessageIdentity() {
        val n = notification("친구", "SPP-2026-7654321")
        n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", Person.Builder().setName("안전신문고").build())
            putCharSequence("text", "안전신문고 SPP-2026-0000001")
        }))
        assertEquals(setOf("SPP-2026-0000001"), reports(n))
        n.extras.putCharSequence(Notification.EXTRA_TEXT, PoisonText())
        assertEquals(setOf("SPP-2026-0000001"), reports(n))
        assertEquals(0, SmsNotification.read(n).presentFields and 255)
    }
    @Test fun separateConversationAndSelfDisplayDoNotRejectMeasuredSender() {
        val n = notification("\u2068안전신문고\u2069")
        n.extras.putCharSequence(Notification.EXTRA_CONVERSATION_TITLE, "별도 대화 제목")
        n.extras.putCharSequence("android.selfDisplayName", "나")
        n.extras.putParcelable("android.messagingUser", Person.Builder().setName("나").build())
        n.extras.putParcelable("android.messagingStyleUser", Person.Builder().setName("나").build())
        n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", Person.Builder().setName("1600-7395").build())
            putCharSequence("text", body)
        }))
        assertEquals(setOf(report), reports(n))
        assertTrue(SmsNotification.read(n).senderFormattingRemoved)
    }
    @Test fun messageScopeNeverBorrowsTitleForAnonymousOrPrivateBodies() {
        val n = notification("안전신문고", "처리결과 $report")
        n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
            putParcelable("sender_person", sender); putCharSequence("text", body)
        }, Bundle().apply { putCharSequence("text", PoisonText()) }, Bundle().apply {
            putCharSequence("sender", "친구"); putCharSequence("text", PoisonText())
        }))
        assertEquals(setOf(report), reports(n))
        assertTrue(SmsNotification.read(n).accepted)
    }
    @Test fun namePlusNumberPreservesAdmissionForTitleAndMessageSender() {
        for (display in listOf("고객센터 1600-7395", "안전신문고 (1600 7395)", "문의 +82-1600-7395")) {
            assertEquals(display, setOf(report), reports(notification(display)))
            val n = notification("다른 표시", PoisonText())
            n.extras.putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
                putParcelable("sender_person", Person.Builder().setName(display).build())
                putCharSequence("text", body)
            }))
            assertEquals(display, setOf(report), reports(n))
        }
    }
    class PoisonText : CharSequence {
        override val length: Int get() = error("private text read")
        override fun get(index: Int): Char = error("private text read")
        override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = error("private text read")
        override fun toString(): String = error("private text read")
    }
}
