package com.fentanest.mysafetyreport

import org.junit.Assert.*
import org.junit.Test

class NotificationReportsTest {
    @Test fun expandedAndGroupedTextIsReadAndDeduplicated() {
        assertEquals(setOf("SPP-2610-1234567", "SPP-2610-7654321"), NotificationReports.extract(listOf(
            "안전신문고", "답변 도착", "답변 SPP-2610-1234567", "SPP-2610-1234567\nSPP-2610-7654321")))
    }
    @Test fun truncatedLongNumberDoesNotBecomeAnotherReport() {
        assertTrue(NotificationReports.extract(listOf(null, "SPP-2610-123456789", "SPP-2610-12345")).isEmpty())
    }
    @Test fun observedLetterFormatIsReadButOtherVariantsAreNot() {
        assertEquals(setOf("SPP-2511-05F3608"), NotificationReports.extract(listOf("답변 SPP-2511-05F3608")))
        assertTrue(NotificationReports.extract(listOf("SPP-2611-12a4567", "SPP-2611-A234567", "SPP-2611-12AB567", "SPP-2611-12A456", "SPP-2611-12A45678")).isEmpty())
    }
    @Test fun letterOrDigitAfterNumberIsNeverTruncatedToAShorterValidNumber() {
        for (tail in listOf("B", "b", "9", "BC", "0B")) {
            assertTrue("SPP-2611-12A4567$tail", NotificationReports.extract(listOf("SPP-2611-12A4567$tail")).isEmpty())
            if (tail.all { it.isLetter() }) assertTrue("SPP-2610-1234567$tail", NotificationReports.extract(listOf("SPP-2610-1234567$tail")).isEmpty())
        }
    }
    @Test fun numberNextToPunctuationLineBreakOrKoreanTextIsRead() {
        assertEquals(setOf("SPP-2511-05F3608"), NotificationReports.extract(listOf("[SPP-2511-05F3608]", "SPP-2511-05F3608.", "SPP-2511-05F3608\n답변", "SPP-2511-05F3608에 대한 답변")))
        assertEquals(setOf("SPP-2610-1234567"), NotificationReports.extract(listOf("(SPP-2610-1234567),")))
    }
    @Test fun onlyKnownSenderPackagesAreAccepted() {
        assertTrue(NotificationReports.accepts("kr.go.safepeople"))
        assertTrue(NotificationReports.accepts("com.kakao.talk"))
        assertFalse(NotificationReports.accepts("com.fentanest.mysafetyreport"))
        assertFalse(NotificationReports.accepts("unknown.package"))
    }
}
