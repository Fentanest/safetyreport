package com.fentanest.community_attestation

import com.fentanest.app_file_storage.RestartVerdict
import com.fentanest.app_file_storage.SharedHistoryCandidate
import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SharedHistoryRestartCandidateTest {
    private fun RestartControlPortTest.World.candidate() =
        CampaignControl.withSharedHistoryRead(app, null) { it }

    private fun RestartControlPortTest.World.counter() =
        AttestationRuntime.get(app).nextSequence("b".repeat(64))

    @Test fun theCase61CounterOriginalQualifiesOnlyOnTheNewRead() = RestartControlPortTest.World().use { world ->
        world.boundLedger()
        world.counter()
        world.deleteFamily()
        val before = world.dataFiles()
        val answer = world.candidate()
        assertEquals(RestartVerdict.NOT_ELIGIBLE, answer.original.verdict)
        assertEquals("control_family_lost", answer.original.reason)
        val absent = answer.candidate as SharedHistoryCandidate.AbsentFamily
        assertEquals(SharedHistoryCandidate.AbsentFamily.Kind.NO_PLAN, absent.kind)
        assertTrue(absent.lineage.isEmpty())
        assertEquals(before.keys, world.dataFiles().keys)
        before.forEach { (name, bytes) -> assertArrayEquals(name, bytes, world.dataFiles()[name]) }
        assertEquals(absent.nativeRef, (world.candidate().candidate as SharedHistoryCandidate.AbsentFamily).nativeRef)
        assertEquals("control_family_lost", world.eligibility().getString("reason"))
    }

    @Test fun untypedWorkPrefCannotBeUsedAndCannotHideBesideTheCounter() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.history()
        assertEquals(SharedHistoryCandidate.Unknown, world.candidate().candidate)
    }

    @Test fun verifiedPreLossPinIsPartOfTheConsentIdentity() = RestartControlPortTest.World().use { world ->
        world.boundLedger()
        world.counter()
        world.get()
        world.restart()
        world.deleteFamily()
        val pinned = world.candidate().candidate as SharedHistoryCandidate.AbsentFamily
        assertTrue(world.pin().delete())
        val unpinned = world.candidate().candidate as SharedHistoryCandidate.AbsentFamily
        assertNotEquals(pinned.nativeRef, unpinned.nativeRef)
    }

    @Test fun corruptPinAndSidecarOnlyDoNotQualify() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.pin().writeText("{}")
        assertEquals(SharedHistoryCandidate.Unknown, world.candidate().candidate)
        world.pin().delete()
        File(world.root, "campaign_control_v1.db-wal").writeText("unclassified")
        assertEquals(SharedHistoryCandidate.NotApplicable, world.candidate().candidate)
    }

    @Test fun retainedNonePlanWithStrictPinCanQualify() = RestartControlPortTest.World().use { world ->
        world.counter()
        world.observe()
        val plan = checkNotNull(world.journal())
        assertEquals(RecoveryOrigin.NONE, plan.origin)
        assertEquals(RecoveryJournalPhase.PLANNED, plan.phase)
        world.restart()
        val answer = world.candidate()
        assertEquals("legacy_adoption_in_progress", answer.original.reason)
        assertEquals(
            SharedHistoryCandidate.AbsentFamily.Kind.PLANNED_NONE,
            (answer.candidate as SharedHistoryCandidate.AbsentFamily).kind,
        )
    }

    @Test fun unpinnedRetentionGapKeepsOrdinaryD370OpeningAheadOfRestart() =
        RestartControlPortTest.World().use { world ->
            val logs = File(world.root, "work_logs").apply { mkdir() }
            File(logs, "state.json").writeText(obj(
                "format_version" to 2, "install_id" to UUID.randomUUID().toString(),
                "store_generation" to UUID.randomUUID().toString(),
                "execution_high_water" to 0, "active" to obj(), "current" to obj(),
                "streams" to obj(UUID.randomUUID().toString() to obj(
                    "owner" to "unbound", "ack_seq" to 0, "last_seq" to 1,
                    "gaps" to JSONArray(listOf(obj("from_seq" to 1, "to_seq" to 1, "reason" to "retention"))),
                )),
            ).toString())
            assertFalse(world.pin().exists())
            val read = world.candidate()
            assertEquals("control_family_lost", read.original.reason)
            assertEquals(SharedHistoryCandidate.NotApplicable, read.candidate)
            assertFalse(world.control.exists())
            world.get()
            assertTrue(world.control.exists())
        }
}
