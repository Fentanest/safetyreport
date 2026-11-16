package com.fentanest.community_attestation

import com.fentanest.app_file_storage.ControlRecoverySourceGate

/** D221 recovery-source owners (ENGINE-ORPHAN §7 R1, plan v2 §7.4). Every native-issued sourceCheckId gets one
 * owner keyed by that id BEFORE its first source I/O; storage leases carrying `controlRecoverySource` register
 * under it. A step result seals its owner (no new I/O for that id); a lost session seals all of its owners.
 * Handoff to another session waits until every owner of the old session drained by actual lease release.
 * Same LEAF-lock shape as [BootstrapIoGate]: it never calls storage or a control session while locked. */
internal class RecoverySourceGate:ControlRecoverySourceGate {
    private class Owner(val session:NativeCompletionSession) {var sealed=false;var storageOwner:String?=null;val leases=mutableSetOf<String>()}
    private val owners=linkedMapOf<String,Owner>()
    /** Replay of an existing check never allocates another owner. */
    @Synchronized fun issue(sourceCheckId:String,session:NativeCompletionSession) {
        requireRecoveryUuid(sourceCheckId)
        val existing=owners[sourceCheckId]
        if(existing!=null){check(existing.session===session);return}
        owners[sourceCheckId]=Owner(session)
    }
    @Synchronized fun seal(sourceCheckId:String){owners[sourceCheckId]?.sealed=true}
    @Synchronized fun sealSession(session:NativeCompletionSession){owners.values.filter {it.session===session}.forEach {it.sealed=true}}
    @Synchronized fun sealAll(){owners.values.forEach {it.sealed=true}}
    /** Every owner of [session] is sealed and holds no live storage lease. */
    @Synchronized fun drained(session:NativeCompletionSession):Boolean=owners.values.filter {it.session===session}.all {it.sealed && it.leases.isEmpty()}
    @Synchronized internal fun leaseCount(sourceCheckId:String):Int=owners[sourceCheckId]?.leases?.size ?: 0
    override fun admit(sourceCheckId:String,storageOwner:String,leaseId:String,engineBinding:Any) {
        val presenting=BootstrapIoGate.engineOfBinding(engineBinding)
        synchronized(this) {
            val o=owners[sourceCheckId] ?: throw IllegalStateException("database_bootstrap_foreign")
            // The same actual native engine attachment that owns the check, proven by object identity.
            if(presenting==null || presenting!=o.session.engineId)throw IllegalStateException("database_bootstrap_foreign")
            if(o.sealed)throw IllegalStateException("database_bootstrap_sealed")
            if(o.storageOwner!=null && o.storageOwner!=storageOwner)throw IllegalStateException("database_bootstrap_foreign")
            check(leaseId !in o.leases);o.storageOwner=storageOwner;o.leases.add(leaseId)
        }
    }
    override fun abortAdmit(sourceCheckId:String,leaseId:String)=released(sourceCheckId,leaseId)
    @Synchronized override fun released(sourceCheckId:String,leaseId:String){owners[sourceCheckId]?.leases?.remove(leaseId)}
}
