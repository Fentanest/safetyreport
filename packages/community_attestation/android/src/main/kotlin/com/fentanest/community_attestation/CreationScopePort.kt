package com.fentanest.community_attestation

/** OWNER creation-record port (typed, F1/§4). OWNER implements it once the record
 * namespace/format is fixed; the native side never parses OWNER files directly.
 * No caller strings, no verified bools, no allocation. */
interface OwnerCreationRecordPort {
    fun readRecord():OwnerRecordRead
    fun readActivationBinding():OwnerActivationBinding?
}
sealed interface OwnerRecordRead {
    data class Present(val installationId:String,val creationOperationId:String,val dbUuid:String,val origin:String,val phase:String) : OwnerRecordRead
    data object Absent : OwnerRecordRead
    data object Unreadable : OwnerRecordRead
}
data class OwnerActivationBinding(val ledgerEpoch:String,val candidateEpoch:String?,val creationOperationId:String,val dbUuid:String,val recoveryId:String?,val sourceCheckId:String?)
sealed interface InstallPairOutcome {
    data object Paired : InstallPairOutcome
    data object Mismatched : InstallPairOutcome
    data object NoRecord : InstallPairOutcome
    data object Unreadable : InstallPairOutcome
}
/** F1 installation-ID/record pair check. Pure: takes the already strict-read ID,
 * never allocates, never inspects files here. A record without a present install,
 * or an install no record names, never pairs. */
fun checkInstallPair(strict:NativeInstallation.InstallationRead,record:OwnerRecordRead):InstallPairOutcome {
    if(strict is NativeInstallation.InstallationRead.Unreadable||strict is NativeInstallation.InstallationRead.Corrupt||
        strict is NativeInstallation.InstallationRead.LockUnavailable||record is OwnerRecordRead.Unreadable)return InstallPairOutcome.Unreadable
    if(strict is NativeInstallation.InstallationRead.Present && record is OwnerRecordRead.Present)
        return if(record.installationId==strict.id)InstallPairOutcome.Paired else InstallPairOutcome.Mismatched
    if(record is OwnerRecordRead.Present)return InstallPairOutcome.Mismatched
    return InstallPairOutcome.NoRecord
}
/** §4 activation lease check at bind: the OWNER binding must name this ledger epoch
 * and this D. Capability auth stays with the existing bootstrap capability checks;
 * per-attempt capability values are never persisted or compared here. */
fun checkActivationBind(binding:OwnerActivationBinding?,ledgerEpoch:String,dbUuid:String):Unit {
    if(binding==null)throw ControlError("Invalid")
    if(binding.ledgerEpoch!=ledgerEpoch||binding.dbUuid!=dbUuid)throw ControlError("Foreign")
}
