package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.UUID

/** D221-O1 fail-first: `controlRecoverySource` source lease port (§7.4, ENGINE-ORPHAN §7 R1).
 * Red before the DatabaseBridge implementation, green after. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [33])
class ControlRecoverySourceLeaseTest {
    private class RecordingGate : ControlRecoverySourceGate {
        data class Admit(val sourceCheckId: String, val storageOwner: String, val leaseId: String, val engineBinding: Any)
        val admits = mutableListOf<Admit>()
        val aborts = mutableListOf<Pair<String, String>>()
        val releases = mutableListOf<Pair<String, String>>()
        var refuse: IllegalStateException? = null
        override fun admit(sourceCheckId: String, storageOwner: String, leaseId: String, engineBinding: Any) {
            refuse?.let { throw it }
            admits.add(Admit(sourceCheckId, storageOwner, leaseId, engineBinding))
        }
        override fun abortAdmit(sourceCheckId: String, leaseId: String) { aborts.add(sourceCheckId to leaseId) }
        override fun released(sourceCheckId: String, leaseId: String) { releases.add(sourceCheckId to leaseId) }
    }

    private val hostId = "abcdef1234567890"
    private fun app(): Application = RuntimeEnvironment.getApplication()
    private fun communityDb() = app().let {
        it.getDatabasePath("community.db").apply { parentFile!!.mkdirs() }
    }
    private fun personalDb() = app().let {
        it.getDatabasePath("standalone_reports.db").apply { parentFile!!.mkdirs() }
    }
    private fun sourceArgs(path: String, checkId: String, role: String = "activity") =
        mapOf("path" to path, "role" to role, "hostId" to hostId, "scopeReservation" to 7,
            "controlRecoverySource" to checkId)

    private fun withGate(owner: String, gate: RecordingGate, body: (Application) -> Unit) {
        val application = app()
        val binding = Any()
        DatabaseBridge.attach(owner, binding)
        ControlBootstrapIo.recoverySourceGate = gate
        try {
            body(application)
        } finally {
            ControlBootstrapIo.recoverySourceGate = null
            DatabaseBridge.detach(owner)
        }
        assertSame(binding, gate.admits.firstOrNull()?.engineBinding ?: binding)
    }

    @Test fun admitAndReleaseNotifiesOnlyRecoveryGate() {
        val gate = RecordingGate()
        val bootstrapGateCalls = mutableListOf<String>()
        val bootstrapGate = object : ControlBootstrapGate {
            override fun admit(capability: String, storageOwner: String, leaseId: String, engineBinding: Any) {
                bootstrapGateCalls.add(capability)
            }
            override fun abortAdmit(capability: String, leaseId: String) {}
            override fun released(capability: String, leaseId: String) {}
        }
        ControlBootstrapIo.gate = bootstrapGate
        try {
            withGate("o1-engine", gate) { application ->
                val checkId = UUID.randomUUID().toString()
                val token = DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, checkId), "o1-engine") as String
                val admit = gate.admits.single()
                assertEquals(checkId, admit.sourceCheckId)
                assertEquals("o1-engine", admit.storageOwner)
                assertEquals(token, admit.leaseId)
                DatabaseBridge.call(application, "dbCheck", mapOf("token" to token), "o1-engine")
                DatabaseBridge.call(application, "dbRelease", mapOf("token" to token), "o1-engine")
                assertEquals(listOf(checkId to token), gate.releases)
                assertTrue(bootstrapGateCalls.isEmpty())
            }
        } finally {
            ControlBootstrapIo.gate = null
        }
    }

    @Test fun bootstrapAndRecoverySourceAreMutuallyExclusive() {
        val gate = RecordingGate()
        withGate("o1-excl", gate) { application ->
            val args = sourceArgs(communityDb().path, UUID.randomUUID().toString()) +
                mapOf("controlBootstrap" to UUID.randomUUID().toString())
            try {
                DatabaseBridge.call(application, "dbConnect", args, "o1-excl")
                fail("both lease arguments must be refused")
            } catch (e: IllegalStateException) {
                assertEquals("database_bootstrap_unprovable", e.message)
            }
            assertTrue(gate.admits.isEmpty())
            assertTrue(gate.aborts.isEmpty())
        }
    }

    @Test fun roleReservationHostIdAreRequired() {
        val gate = RecordingGate()
        withGate("o1-shape", gate) { application ->
            val checkId = UUID.randomUUID().toString()
            val base = mapOf("path" to communityDb().path, "controlRecoverySource" to checkId)
            val variants = listOf(
                base + mapOf("role" to "pending", "hostId" to hostId, "scopeReservation" to 7),
                base + mapOf("role" to "activity", "hostId" to hostId),
                base + mapOf("role" to "activity", "scopeReservation" to 7),
                base + mapOf("role" to "activity"),
            )
            for (args in variants) {
                try {
                    DatabaseBridge.call(application, "dbConnect", args, "o1-shape")
                    fail("unfenced source lease must be refused: $args")
                } catch (e: IllegalStateException) {
                    assertEquals("database_bootstrap_unprovable", e.message)
                }
            }
            assertTrue(gate.admits.isEmpty())
        }
    }

    @Test fun malformedCheckIdIsRefused() {
        val gate = RecordingGate()
        withGate("o1-malformed", gate) { application ->
            try {
                DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, "not-a-uuid"), "o1-malformed")
                fail("malformed checkId must be refused")
            } catch (e: IllegalArgumentException) {
                // Same shape as bootstrapRecord's UUID gate: require() rejects, same refusal code.
                assertEquals("database_bootstrap_unprovable", e.message)
            }
            assertTrue(gate.admits.isEmpty())
        }
    }

    @Test fun personalFamilyAllowedOtherFamiliesRefused() {
        val gate = RecordingGate()
        withGate("o1-family", gate) { application ->
            val personal = DatabaseBridge.call(
                application, "dbConnect",
                sourceArgs(personalDb().path, UUID.randomUUID().toString()), "o1-family") as String
            DatabaseBridge.call(application, "dbRelease", mapOf("token" to personal), "o1-family")
            assertEquals(1, gate.admits.size)
            val foreign = java.io.File(personalDb().parentFile, "foreign.db")
            try {
                DatabaseBridge.call(
                    application, "dbConnect",
                    sourceArgs(foreign.path, UUID.randomUUID().toString()), "o1-family")
                fail("non-managed family must be refused")
            } catch (e: IllegalStateException) {
                assertEquals("database_bootstrap_unprovable", e.message)
            }
            assertEquals(1, gate.admits.size)
        }
    }

    @Test fun borrowWithRecoverySourceIsRefused() {
        val gate = RecordingGate()
        withGate("o1-borrow", gate) { application ->
            val drain = DatabaseBridge.call(application, "dbDrain", mapOf("path" to personalDb().path), "o1-borrow") as String
            val exchange = DatabaseBridge.call(application, "dbExchange", mapOf("token" to drain), "o1-borrow") as String
            try {
                DatabaseBridge.call(
                    application, "dbBorrow",
                    mapOf("token" to exchange, "role" to "activity", "controlRecoverySource" to UUID.randomUUID().toString()),
                    "o1-borrow")
                fail("exchange-borrowed record cannot fence a source")
            } catch (e: IllegalStateException) {
                assertEquals("database_bootstrap_unprovable", e.message)
            } finally {
                DatabaseBridge.call(application, "dbRelease", mapOf("token" to exchange), "o1-borrow")
                DatabaseBridge.call(application, "dbRelease", mapOf("token" to drain), "o1-borrow")
            }
            assertTrue(gate.admits.isEmpty())
        }
    }

    @Test fun foreignOrSealedGateRefusesBeforeRecording() {
        // No gate installed: foreign.
        run {
            val application = app()
            DatabaseBridge.attach("o1-nogate", Any())
            try {
                DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, UUID.randomUUID().toString()), "o1-nogate")
                fail("missing gate must be foreign")
            } catch (e: IllegalStateException) {
                assertEquals("database_bootstrap_foreign", e.message)
            } finally {
                DatabaseBridge.detach("o1-nogate")
            }
        }
        // Sealed gate propagates; detached owner seals.
        val gate = RecordingGate().apply { refuse = IllegalStateException("database_bootstrap_sealed") }
        withGate("o1-sealed", gate) { application ->
            try {
                DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, UUID.randomUUID().toString()), "o1-sealed")
                fail("sealed gate must refuse")
            } catch (e: IllegalStateException) {
                assertEquals("database_bootstrap_sealed", e.message)
            }
            assertTrue(gate.aborts.isEmpty())
        }
        val gate2 = RecordingGate()
        run {
            val application = app()
            ControlBootstrapIo.recoverySourceGate = gate2
            DatabaseBridge.attach("o1-detached", Any())
            DatabaseBridge.detach("o1-detached")
            try {
                DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, UUID.randomUUID().toString()), "o1-detached")
                fail("detached owner must be refused")
            } catch (e: IllegalStateException) {
                // Mirrors bootstrapRecord ordering: detach drops the engine binding, so it reads as foreign.
                assertEquals("database_bootstrap_foreign", e.message)
            } finally {
                ControlBootstrapIo.recoverySourceGate = null
            }
            assertTrue(gate2.admits.isEmpty())
        }
    }

    @Test fun reclaimOnHelperEvidenceReleasesAndNotifies() {
        val gate = RecordingGate()
        withGate("o1-reclaim", gate) { application ->
            val checkId = UUID.randomUUID().toString()
            val token = DatabaseBridge.call(application, "dbConnect", sourceArgs(communityDb().path, checkId), "o1-reclaim") as String
            val family = (DatabaseBridge.call(
                application, "dbResolve",
                mapOf("path" to communityDb().path, "controlRecoverySource" to checkId), "o1-reclaim") as Map<*, *>)["family"] as String
            assertTrue(family.endsWith("community.db"))
            // While held, the detached-owners picture names the scope reservation.
            DatabaseBridge.detach("o1-reclaim")
            val rows = DatabaseBridge.call(application, "dbDetachedOwners", mapOf("path" to communityDb().path), "o1-reclaim") as List<*>
            val row = (rows as List<Map<*, *>>).single { it["owner"] == "o1-reclaim" }
            assertEquals(listOf(mapOf("host" to hostId, "id" to 7)), row["scopes"])
            // Helper receipt closes scope 7: reclaim releases the record and notifies the gate.
            val claim = DatabaseBridge.call(application, "dbReclaimClaim", mapOf("path" to communityDb().path), "owner-next") as Map<*, *>
            val released = DatabaseBridge.call(
                application, "dbReclaimFinish",
                mapOf("claimId" to claim["claimId"]!!, "owner" to "o1-reclaim", "path" to communityDb().path,
                    "hostId" to hostId, "closedIds" to emptyList<Int>(), "closedScopes" to listOf(7)),
                "owner-next") as Int
            assertEquals(1, released)
            DatabaseBridge.call(application, "dbReclaimDone", mapOf("claimId" to claim["claimId"]!!, "released" to released), "owner-next")
            DatabaseBridge.attach("o1-reclaim", Any())
            assertEquals(listOf(checkId to token), gate.releases)
        }
    }
}
