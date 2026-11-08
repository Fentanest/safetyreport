package com.fentanest.community_attestation

import org.junit.Test
import org.junit.Before
import org.junit.After
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.json.JSONObject
import java.io.File
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[24,28,29,33,35])
class TimedLockStorageTest {
    @Before fun setup(){installStorageHostIo()}
    @After fun cleanup(){NativeOperationLocks.scheduleForTest=null;clearStorageHostIo()}
    private val a="11111111-1111-4111-8111-111111111111"
    private val b="22222222-2222-4222-8222-222222222222"
    private val owner="33333333-3333-4333-8333-333333333333"
    @Test fun refreshExpiryIs90SecondsAndAnOldOwnerCannotReleaseANewLease() {
        val app=RuntimeEnvironment.getApplication();val callbacks=mutableListOf<()->Unit>()
        NativeOperationLocks.scheduleForTest={callback,delay,unit->assertEquals(90L,delay);assertEquals(TimeUnit.SECONDS,unit);callbacks.add(callback)}
        try {
            assertTrue(NativeOperationLocks.acquire(app,a));assertTrue(NativeOperationLocks.acquire(app,a));assertFalse(NativeOperationLocks.acquire(app,b));assertEquals(1,callbacks.size)
            NativeOperationLocks.release(app,a);assertTrue(NativeOperationLocks.acquire(app,b));assertEquals(2,callbacks.size)
            callbacks[0]();assertFalse(NativeOperationLocks.acquire(app,a));assertTrue(NativeOperationLocks.acquire(app,b))
            callbacks[1]();assertTrue(NativeOperationLocks.acquire(app,a))
        }finally{NativeOperationLocks.release(app,a);NativeOperationLocks.release(app,b)}
    }
    @Test fun transferExpiryPreservesItsOwnerAndTimerRules() {
        val app=RuntimeEnvironment.getApplication();val callbacks=mutableListOf<()->Unit>()
        val codes=JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use{it.readText()})
        val store=NativeWorkLogStore(File(app.noBackupFilesDir,"work_logs"),codes,context=app,scheduleTransferForTest={callback,delay,unit->assertEquals(90L,delay);assertEquals(TimeUnit.SECONDS,unit);callbacks.add(callback)})
        try {
            assertTrue(store.claimTransfer(owner,a));assertTrue(store.claimTransfer(owner,a));assertFalse(store.claimTransfer(owner,b));assertEquals(1,callbacks.size)
            store.releaseTransfer(owner,a);assertTrue(store.claimTransfer(owner,b));callbacks[0]();assertTrue(store.ownsTransfer(owner,b));assertFalse(store.claimTransfer(owner,a))
            callbacks[1]();assertTrue(store.claimTransfer(owner,a))
        }finally{store.releaseTransfer(owner,a);store.releaseTransfer(owner,b)}
    }
}
