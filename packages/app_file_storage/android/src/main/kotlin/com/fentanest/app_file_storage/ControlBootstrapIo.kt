package com.fentanest.app_file_storage

/** ENGINE-ORPHAN 3.2 (campaign-control-v2 optlink-4.8): the storage side of a native bootstrap capability's
 * I/O gate. The control plugin installs its implementation; storage calls it from its own lease critical
 * section, so the gate is a LEAF lock (it never calls storage or a control session while holding it).
 *
 * [admit] runs BEFORE a bootstrap-bound lease is recorded and before the helper open is sent. It throws
 * [IllegalStateException] with one of `database_bootstrap_sealed` / `database_bootstrap_foreign` to refuse.
 * [released] is called only for an admissible release (ENGINE-ORPHAN 3.3): the live original consumer's
 * `dbRelease`, or a reclaim `finish` that released the lease on its helper's close evidence. Engine/plugin
 * detach, timeouts and other engines' requests are never reported here. */
interface ControlBootstrapGate {
    /** [engineBinding] is the storage plugin's own engine BinaryMessenger OBJECT (identity, never a string): the
     * first admission must prove it is the same native engine attachment that owns the capability. */
    fun admit(capability: String, storageOwner: String, leaseId: String, engineBinding: Any)
    /** The admitted lease was never recorded (failure before any I/O): remove exactly that registration. */
    fun abortAdmit(capability: String, leaseId: String)
    fun released(capability: String, leaseId: String)
}

object ControlBootstrapIo {
    /** The published control ledger's gate; null until control is used in this process (then every
     * `controlBootstrap` lease is refused as foreign: there is no capability to bind to). */
    @Volatile var gate: ControlBootstrapGate? = null
    /** D221-O1 source lease port (§7.4): K1b's `RecoverySourceGate` implementation registers here.
     * Null until the control coordinator registers it in `CampaignControl.recover()`. */
    @Volatile var recoverySourceGate: ControlRecoverySourceGate? = null
}

/** D221-O1 (§7.4): the storage side of a recovery-source lease port. Same LEAF-lock shape as
 * [ControlBootstrapGate]: [admit] runs BEFORE a recovery-source lease is recorded, [released] is
 * called only for an admissible release of the live original consumer's `dbRelease`. */
interface ControlRecoverySourceGate {
    fun admit(sourceCheckId: String, storageOwner: String, leaseId: String, engineBinding: Any)
    fun abortAdmit(sourceCheckId: String, leaseId: String)
    fun released(sourceCheckId: String, leaseId: String)
}
