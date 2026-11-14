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
            assertEquals(app, policy.reports(official, parts).isNotEmpty())
            assertEquals(message == "kakao", policy.reports(kakao, parts).isNotEmpty())
            assertEquals(message == "sms", policy.acceptsPackage(sms, sms))
            assertTrue(policy.reports(sms, parts).isEmpty())
            assertFalse(policy.acceptsPackage("other.app", sms))
            assertTrue(policy.reports("other.app", parts).isEmpty())
        }
    }

    @Test fun officialAndKakaoKeepExpandedAndInboxExtraction() {
        val policy = NotificationSources(true, "kakao")
        for (pkg in listOf(official, kakao)) {
            assertEquals(setOf(number), policy.reports(pkg, listOf(null, null, "답변 $number", null)))
            assertEquals(setOf(number), policy.reports(pkg, listOf(null, null, null, "답변 $number")))
        }
    }

    @Test fun defaultSmsAppIsCurrentAndNullDoesNotAcceptAnyPackage() {
        val policy = NotificationSources(true, "sms")
        assertTrue(policy.acceptsPackage(sms, sms))
        assertFalse(policy.acceptsPackage(sms, "new.sms"))
        assertTrue(policy.acceptsPackage("new.sms", "new.sms"))
        assertFalse(policy.acceptsPackage(sms, null))
        assertFalse(policy.acceptsPackage(sms, ""))
        assertTrue(policy.reports(sms, parts).isEmpty())
    }

    @Test fun invalidValuesCannotEnableBothMessageSources() {
        for (raw in listOf("1:kakao:sms", "1:both", "2:sms", "", "1:official")) {
            try { NotificationSources.decode(raw); fail("must reject $raw") }
            catch (_: IllegalArgumentException) { }
        }
    }

}
