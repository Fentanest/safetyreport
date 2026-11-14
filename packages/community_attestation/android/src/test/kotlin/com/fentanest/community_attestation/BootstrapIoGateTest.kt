package com.fentanest.community_attestation

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit

/** ENGINE-ORPHAN gate unit rules. Vertical evidence (real channel detach + real storage lease) is the host test. */
class BootstrapIoGateTest {
    private val engineA="engine-a";private val engineB="engine-b"
    private val messengerA=Any();private val messengerB=Any()
    private val drains=mutableListOf<Pair<String,String>>()
    private fun gate()=BootstrapIoGate {e,c ->synchronized(drains) {drains.add(e to c)}}.also {g ->
        g.engineOf={binding ->when {binding===messengerA->engineA;binding===messengerB->engineB;else->null}}
    }
    private val inline:(()->Unit)->Unit={it()}
    private fun refused(code:String,body:()->Unit) {
        try {body();fail("expected $code")}catch(e:IllegalStateException) {assertEquals(code,e.message)}
    }

    @Test fun reservedNoIoDrainsAtSeal() {
        val g=gate();g.granted("cap",engineA)
        assertFalse(g.drainedOrphan("cap",engineA))
        g.seal(engineA,inline)
        assertEquals(listOf(engineA to "cap"),drains)
        assertTrue(g.drainedOrphan("cap",engineA))
        assertFalse(g.drainedOrphan("cap",engineB))
    }

    @Test fun activeIoKeepsUntilAdmissibleReleaseThenWakesOnce() {
        val g=gate();g.granted("cap",engineA)
        g.admit("cap","storage-a","lease-1",messengerA)
        g.seal(engineA,inline)
        assertEquals(emptyList<Pair<String,String>>(),drains)
        assertFalse(g.drainedOrphan("cap",engineA))
        assertEquals(BootstrapIoGate.State.ActiveIo,g.state("cap"))
        refused("database_bootstrap_sealed") {g.admit("cap","storage-a","lease-2",messengerA)}
        g.released("cap","lease-1")
        assertEquals(listOf(engineA to "cap"),drains)
        assertTrue(g.drainedOrphan("cap",engineA))
        g.released("cap","lease-1") // duplicate notification: no second wake
        assertEquals(1,drains.size)
    }

    @Test fun releaseBeforeSealIsReevaluatedBySeal() {
        val g=gate();g.granted("cap",engineA)
        g.admit("cap","storage-a","lease-1",messengerA)
        g.released("cap","lease-1")
        assertEquals(0,drains.size)
        assertFalse("unsealed owner is never drained",g.drainedOrphan("cap",engineA))
        g.seal(engineA,inline)
        assertEquals(listOf(engineA to "cap"),drains)
    }

    @Test fun anotherEnginePresentingTheCapabilityFirstIsForeignAndDoesNotPin() {
        val g=gate();g.granted("cap",engineA)
        refused("database_bootstrap_foreign") {g.admit("cap","storage-b","lease-x",messengerB)}
        refused("database_bootstrap_foreign") {g.admit("cap","storage-a","lease-y",Any())}
        refused("database_bootstrap_foreign") {g.admit("unknown","storage-a","lease-z",messengerA)}
        g.admit("cap","storage-a","lease-1",messengerA) // A is still able to pin its own owner
        refused("database_bootstrap_foreign") {g.admit("cap","storage-other","lease-2",messengerA)}
        assertEquals(BootstrapIoGate.State.ActiveIo,g.state("cap"))
    }

    @Test fun abortedAdmissionRemovesOnlyThatRegistration() {
        val g=gate();g.granted("cap",engineA)
        g.admit("cap","storage-a","lease-1",messengerA)
        g.admit("cap","storage-a","lease-2",messengerA)
        g.seal(engineA,inline)
        g.abortAdmit("cap","lease-2")
        assertEquals(0,drains.size)
        g.released("cap","lease-1")
        assertEquals(1,drains.size)
    }

    @Test fun forgottenOwnerIsNeverDrainedAgain() {
        val g=gate();g.granted("cap",engineA);g.forget("cap")
        g.seal(engineA,inline)
        assertEquals(0,drains.size)
        assertFalse(g.drainedOrphan("cap",engineA))
    }

    @Test fun shutDownOriginalSerialHandsTheDrainToTheProcessSerial() {
        val done=CountDownLatch(1)
        val g=BootstrapIoGate {_,_ ->done.countDown()}.also {it.engineOf={engineA}}
        g.granted("cap",engineA)
        g.seal(engineA) {throw RejectedExecutionException("serial shut down")}
        assertTrue(done.await(5,TimeUnit.SECONDS))
    }
}
