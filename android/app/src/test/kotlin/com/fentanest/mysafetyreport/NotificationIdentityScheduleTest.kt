package com.fentanest.mysafetyreport

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Fold 2026-11-09 (alpha 207): every successful community check rewrites the processing identity
 * (`last_success_at`). The application listener answered every rewrite with [NotificationWork.scheduleFresh],
 * which replaces a failed worker's waiting retry, so NotificationWork → community upload wake → community check →
 * NotificationWork ran every few seconds all night, each run with its own Flutter engine.
 */
class NotificationIdentityScheduleTest {
    private fun decide(changedBinding: Boolean, active: Boolean, pending: Boolean) =
        NotificationWork.identitySchedule(changedBinding, active, pending)

    @Test fun aRefreshOfTheSameScopeKeepsAFailedWorkersBackoff() {
        // The case that looped: nothing changed but last_success_at, no worker running, an item still pending.
        assertEquals(NotificationIdentitySchedule.KEEP, decide(changedBinding = false, active = false, pending = true))
    }

    @Test fun aNewScopeStillRunsAtOnce() {
        assertEquals(NotificationIdentitySchedule.FRESH, decide(changedBinding = true, active = false, pending = true))
        assertEquals(NotificationIdentitySchedule.FRESH, decide(changedBinding = true, active = true, pending = true))
    }

    @Test fun aRunningWorkersOwnRenewalAddsNothing() {
        assertEquals(NotificationIdentitySchedule.NONE, decide(changedBinding = false, active = true, pending = true))
        // Review notifbackoff-75526eb3: a new identity the running worker commits itself is not an outside change.
        assertEquals(NotificationIdentitySchedule.NONE,
            NotificationWork.identitySchedule(changedBinding = true, active = true, hasPending = true, ownCommit = true))
    }

    @Test fun nothingPendingSchedulesNothing() {
        for (changed in listOf(true, false)) for (active in listOf(true, false)) {
            assertEquals(NotificationIdentitySchedule.NONE, decide(changed, active, pending = false))
        }
    }
}
