package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.TransferQuarantine

/** D274-R1-BLANKS C (v2): one genesis per user restart. OWNER keeps the genesis record inside the restart's
 * quarantine folder (`started` just before native's first genesis after the restart, `consumed` once the new family is
 * durable and the pin is stored); native never reads its format (D274-O5 functions). `completeUserRestart` is true only
 * while the record is not `consumed`, so the completed manifest is never a lasting genesis permit. Read failures and a
 * refused transition throw (never folded into "none"). */
internal object RestartGenesisMarks {
    private fun target(app:Context)=TransferQuarantine.restartGenesisTarget(app)
    /** The permitted restart's genesis already started (and is not consumed). */
    fun started(app:Context):Boolean = target(app)?.let {TransferQuarantine.restartGenesisState(app,it)==com.fentanest.app_file_storage.RestartGenesis.STARTED} ?: false
    fun markStarted(app:Context)=TransferQuarantine.markRestartGenesisStarted(app,target(app) ?: throw ControlError("Fault"))
    fun markConsumed(app:Context)=TransferQuarantine.markRestartGenesisConsumed(app,target(app) ?: throw ControlError("Fault"))
}
