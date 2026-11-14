package com.fentanest.mysafetyreport

import org.junit.Assert.*
import org.junit.Test

class NotificationSourcesTest {
    private val official = "kr.go.safepeople"
    private val kakao = "com.kakao.talk"
    private val sms = "fixture.sms"
    private val number = "SPP-2609-0335587"
    private val parts = listOf("1600-7395", "[Web발신] 안전신문고 신고($number) 보완 요청입니다.")

    @Test fun defaultsPreserveExistingSenders() {
        val policy = NotificationSources.decode(null)
        assertTrue(policy.acceptsPackage(official, sms))
        assertTrue(policy.acceptsPackage(kakao, sms))
        assertFalse(policy.acceptsPackage(sms, sms))
    }

    @Test fun everyValidSwitchCombinationFiltersAtAdmission() {
        for (app in listOf(false, true)) for (message in listOf("none", "kakao", "sms")) {
            val policy = NotificationSources.decode("${if (app) 1 else 0}:$message")
            assertEquals(app, policy.reports(official, sms, parts).isNotEmpty())
            assertEquals(message == "kakao", policy.reports(kakao, sms, parts).isNotEmpty())
            assertEquals(message == "sms", policy.reports(sms, sms, parts).isNotEmpty())
            assertFalse(policy.acceptsPackage("other.app", sms))
            assertTrue(policy.reports("other.app", sms, parts).isEmpty())
        }
    }

    @Test fun smsRequiresVerifiedSenderAndReportNumber() {
        val policy = NotificationSources(true, "sms")
        for (sender in listOf("안전신문고", "1600-7395", "16007395", "안전신문고 (1600 7395)")) {
            assertEquals(setOf(number), policy.reports(sms, sms, listOf(sender, parts[1])))
        }
        for (sender in listOf("친구", "010-1234-5678", "11600-7395", "1600-73950", "", null)) {
            assertTrue(policy.reports(sms, sms, listOf(sender, parts[1])).isEmpty())
        }
        assertEquals(setOf(number), policy.reports(sms, sms, listOf("1600-7395", "처리결과 $number")))
        assertTrue(policy.reports(sms, sms, listOf("1600-7395", "안전신문고 일반 안내")).isEmpty())
        // A body mention cannot stand in for the sender field.
        assertTrue(policy.reports(sms, sms, listOf("친구", "1600-7395 안전신문고 $number")).isEmpty())
    }

    @Test fun expandedAndInboxTextUseExistingExtractor() {
        val policy = NotificationSources(true, "sms")
        assertEquals(setOf(number), policy.reports(sms, sms, listOf("안전신문고", null, "안전신문고 신고($number) 보완 요청입니다.", null)))
        assertEquals(setOf("SPP-2611-1005989"), policy.reports(sms, sms, listOf("1600-7395", null, null, "안전신문고에 접수된 신고(SPP-2611-1005989)의 처리결과가 등록되었습니다.")))
    }

    @Test fun defaultSmsAppIsCurrentAndNullDoesNotAcceptAnyPackage() {
        val policy = NotificationSources(true, "sms")
        assertEquals(setOf(number), policy.reports(sms, sms, parts))
        assertTrue(policy.reports(sms, "new.sms", parts).isEmpty())
        assertEquals(setOf(number), policy.reports("new.sms", "new.sms", parts))
        assertTrue(policy.reports(sms, null, parts).isEmpty())
        assertTrue(policy.reports(sms, "", parts).isEmpty())
    }

    @Test fun invalidValuesCannotEnableBothMessageSources() {
        for (raw in listOf("1:kakao:sms", "1:both", "2:sms", "", "1:official")) {
            try { NotificationSources.decode(raw); fail("must reject $raw") }
            catch (_: IllegalArgumentException) { }
        }
    }
    @Test fun sameSenderContractRemovesOnlyInvisibleFormatting() {
        val policy = NotificationSources(true, "sms")
        assertEquals(setOf(number), policy.reports(sms, sms, listOf("\u2068안전신문고\u2069", parts[1])))
        assertTrue(policy.reports(sms, sms, listOf("\u2068안전신문고 고객센터\u2069", parts[1])).isEmpty())
        assertTrue(policy.reports(sms, sms, listOf("\u2068홍길동\u2069", parts[1])).isEmpty())
    }

}
