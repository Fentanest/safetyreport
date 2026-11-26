package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
class D370AliasQualificationTest {
    private val work = "native.shared_work"
    private val logs = "native.shared_worklogs"
    private val history = "file.control_history"

    private fun audit(vararg reads: Pair<String, NativeHistoryRead>): NativeRecoveryAudit {
        val required = controlV2SourceEvidenceRules.getJSONObject("coverage")
            .getJSONObject("nativeReplyAggregation").getJSONObject("byReadKey")
        val ids = required.keys().asSequence().flatMap { key ->
            val entries = required.getJSONArray(key)
            (0 until entries.length()).asSequence().map { entries.getString(it) }
        }.toSet()
        return NativeRecoveryAudit.fromStatuses(ids.associateWith { NativeHistoryRead.ABSENT } + reads)
    }

    private fun historical(audit: NativeRecoveryAudit) = NativeRecoveryAudit(
        canonical(audit.json().put("catalogSha256", "b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee")),
    )

    @Test fun theOldAuditIsImmutableAndOnlyGroundedFailuresBecomePositive() {
        val old = historical(audit(work to NativeHistoryRead.MALFORMED, logs to NativeHistoryRead.MALFORMED))
        val before = old.encoded
        val capture = D370NativeInventory(
            audit(history to NativeHistoryRead.PRESENT, logs to NativeHistoryRead.MALFORMED),
            NativeHistoryRead.PRESENT,
            mapOf(work to setOf(D370AliasRole.DATABASES), logs to setOf(D370AliasRole.NO_BACKUP)),
        )
        val result = qualifyD370AliasSources(OriginAuditPin(old, "v275_never_bound"), capture)!!
        assertEquals(setOf(work, logs), result.reads.keys)
        assertEquals(NativeHistoryRead.ABSENT, result.reads.getValue(work).currentRead)
        assertEquals(NativeHistoryRead.PRESENT, result.reads.getValue(logs).currentRead)
        assertEquals(before, result.original.encoded)
        val raw = result.evaluation.json().getJSONObject("sources")
        assertEquals("present", raw.text(work))
        assertEquals("present", raw.text(logs))
        assertEquals("absent", raw.text(history))
        assertEquals("present", result.evaluation.intake().getJSONObject("reads").text("activationTrace"))
    }

    @Test fun rejectsEveryUnrelatedRoleOrUnresolvedRead() {
        val old = historical(audit(work to NativeHistoryRead.MALFORMED, logs to NativeHistoryRead.MALFORMED))
        val pin = OriginAuditPin(old, null)
        val capture = D370NativeInventory(
            audit(), NativeHistoryRead.ABSENT,
            mapOf(work to setOf(D370AliasRole.NO_BACKUP), logs to setOf(D370AliasRole.NO_BACKUP)),
        )
        assertNotNull(qualifyD370AliasSources(pin, capture))
        assertNull(qualifyD370AliasSources(pin, capture.copy(aliasWitnesses = mapOf(work to setOf(D370AliasRole.NO_BACKUP)))))
        assertNull(qualifyD370AliasSources(pin, capture.copy(aliasWitnesses = mapOf(
            work to setOf(D370AliasRole.NO_BACKUP), logs to setOf(D370AliasRole.FILES),
        ))))
        assertNull(qualifyD370AliasSources(pin, capture.copy(producerWorkLogs = NativeHistoryRead.MALFORMED)))
        assertNull(qualifyD370AliasSources(pin, capture.copy(ordinary = audit(history to NativeHistoryRead.UNREADABLE))))
        assertNull(qualifyD370AliasSources(OriginAuditPin(historical(audit(work to NativeHistoryRead.UNREADABLE)), null), capture))
        assertNull(qualifyD370AliasSources(OriginAuditPin(historical(audit("native.unclassified" to NativeHistoryRead.MALFORMED)), null), capture))
        assertNull(qualifyD370AliasSources(OriginAuditPin(old, null, NativeHistoryRead.PRESENT), capture))
        assertNull(qualifyD370AliasSources(OriginAuditPin(historical(audit()), null), capture))
    }

    @Test fun aNullableContinuityOnlyAdmitsASupportedEmptyProbe() {
        val empty = RecoveryFamilyPart.SUFFIXES.map { RecoveryFamilyPart(it, false, null, null) }
        val plan = RecoveryPlan.planned(empty, null, RecoveryOrigin.NONE)
        val fromRead = RecoveryProbeResult(
            RecoveryProbeKind.NEEDS_SOURCE, empty, null, RecoveryReason.UNKNOWN_METADATA,
            emptyShape = "absent", priorRowsStatus = "absent",
        )
        verifyD370HeldOriginal(plan, fromRead)
        for (kind in listOf(RecoveryProbeKind.HEALTHY, RecoveryProbeKind.CONTROL_ONLY, RecoveryProbeKind.FAULT)) {
            assertThrows(ControlError::class.java) { verifyD370HeldOriginal(plan, fromRead.copy(kind = kind)) }
        }
        assertThrows(ControlError::class.java) {
            verifyD370HeldOriginal(plan, fromRead.copy(emptyShape = "unproven"))
        }
        assertThrows(ControlError::class.java) {
            verifyD370HeldOriginal(plan, fromRead.copy(priorRowsStatus = "present"))
        }
    }

    @Test fun producerPinProjectionDoesNotChangeOrdinaryIntake() {
        val old = audit(logs to NativeHistoryRead.MALFORMED)
        val pin = OriginAuditPin(old, null, NativeHistoryRead.PRESENT)
        val loaded = OriginAuditPin.parse(JSONObject(pin.json().toString()))
        assertEquals(2L, loaded.format)
        assertEquals(old.encoded, loaded.audit.encoded)
        assertEquals("malformed", loaded.audit.intake().getJSONObject("reads").text("activationTrace"))
        assertEquals("present", loaded.producerIntake()!!.getJSONObject("reads").text("activationTrace"))
        assertThrows(Exception::class.java) { OriginAuditPin.parse(pin.json().put("readerRevision", 2)) }
        assertThrows(Exception::class.java) { OriginAuditPin.parse(pin.json().put("format", 1)) }
        assertThrows(Exception::class.java) {
            OriginAuditPin.parse(pin.json().put("producerEvidence", obj(logs to "present", work to "present")))
        }
    }
}
