package com.fentanest.community_attestation

import org.junit.Assert.*
import org.junit.Before
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class AttestationRuntimeTest {
    @Before fun storageBackend() {installStorageHostIo()}
    @After fun storageBackendDone() {clearStorageHostIo()}

    @Test fun interruptedAtomicWriteDoesNotResetOrReuseSequence() {
        val app = RuntimeEnvironment.getApplication()
        val runtime = AttestationRuntime.get(app)
        val scope = AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        assertEquals(1L, runtime.nextSequence(scope))
        val state = android.util.AtomicFile(java.io.File(app.noBackupFilesDir, "community_attestation/sequence-$scope"))
        state.startWrite().use { it.write("999".toByteArray()); it.fd.sync() }
        assertEquals(2L, runtime.nextSequence(scope))
    }
    @Test fun sequenceAllocationIsUniqueAcrossConcurrentCallers() {
        val runtime = AttestationRuntime.get(RuntimeEnvironment.getApplication())
        val scope = AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        val pool = Executors.newFixedThreadPool(4)
        try {
            val futures = (1..40).map { pool.submit<Long> { runtime.nextSequence(scope) } }
            val values = futures.map { it.get(10, TimeUnit.SECONDS) }.sorted()
            assertEquals((1L..40L).toList(), values)
            assertEquals(41L, runtime.nextSequence(scope))
        } finally { pool.shutdownNow() }
    }
    @Test fun arbitraryScopeCannotBecomeAFilePath() {
        val runtime = AttestationRuntime.get(RuntimeEnvironment.getApplication())
        assertThrows(IllegalArgumentException::class.java) { runtime.nextSequence("../account") }
    }
    @Test fun missingProjectOrNonDigestInputCannotCallGoogle() {
        val runtime = AttestationRuntime.get(RuntimeEnvironment.getApplication())
        assertThrows(IllegalArgumentException::class.java) { runtime.token(0, "0".repeat(64)) }
        assertThrows(IllegalArgumentException::class.java) { runtime.token(1, "report text") }
    }
}
