package com.fentanest.community_attestation

import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** §7 F1 pair check + activation lease check. Fail-first: port functions are stubs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class CreationScopePairTest {
    private fun present(id:String)=NativeInstallation.InstallationRead.Present(id,"base",false,null)
    private fun record(id:String)=OwnerRecordRead.Present(id,"op-1","db-1","legacy_never_bound_row_D244","ACTIVATED")
    private fun binding(epoch:String="ep-1",db:String="db-1")=OwnerActivationBinding(epoch,null,"op-1",db,null,null)
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}

    @Test fun matchingPairIsPaired() {
        assertEquals(InstallPairOutcome.Paired,checkInstallPair(present("id-1"),record("id-1")))
    }
    @Test fun differentIdsMismatch() {
        assertEquals(InstallPairOutcome.Mismatched,checkInstallPair(present("id-1"),record("id-2")))
    }
    @Test fun recordWithoutInstallMismatches() {
        assertEquals(InstallPairOutcome.Mismatched,checkInstallPair(NativeInstallation.InstallationRead.Absent,record("id-1")))
    }
    @Test fun installWithoutRecordHasNoPair() {
        assertEquals(InstallPairOutcome.NoRecord,checkInstallPair(present("id-1"),OwnerRecordRead.Absent))
    }
    @Test fun absentBothHasNoPair() {
        assertEquals(InstallPairOutcome.NoRecord,checkInstallPair(NativeInstallation.InstallationRead.Absent,OwnerRecordRead.Absent))
    }
    @Test fun unreadableEitherSideIsUnreadable() {
        for(strict in listOf(NativeInstallation.InstallationRead.Unreadable,NativeInstallation.InstallationRead.Corrupt,NativeInstallation.InstallationRead.LockUnavailable))
            assertEquals(InstallPairOutcome.Unreadable,checkInstallPair(strict,record("id-1")))
        assertEquals(InstallPairOutcome.Unreadable,checkInstallPair(present("id-1"),OwnerRecordRead.Unreadable))
    }
    @Test fun matchingBindingPasses() {
        checkActivationBind(binding(),"ep-1","db-1")
    }
    @Test fun epochMismatchIsForeign() {
        error("Foreign"){checkActivationBind(binding(),"ep-2","db-1")}
    }
    @Test fun dbMismatchIsForeign() {
        error("Foreign"){checkActivationBind(binding(),"ep-1","db-2")}
    }
    @Test fun missingBindingIsInvalid() {
        error("Invalid"){checkActivationBind(null,"ep-1","db-1")}
    }
}
