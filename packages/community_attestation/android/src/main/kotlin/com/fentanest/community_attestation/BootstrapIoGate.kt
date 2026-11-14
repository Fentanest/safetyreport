package com.fentanest.community_attestation

import com.fentanest.app_file_storage.ControlBootstrapGate
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/** ENGINE-ORPHAN (optlink-4.8) BootstrapIoOwner table of ONE ledger, process memory only (process death already
 * removes the ledger's bootstrap row). Leaf lock: never calls storage, a session or the ledger while held.
 *
 * - [granted]: same serial step that commits beginBootstrap Granted, before its reply → ReservedNoIo.
 * - [admit]: storage, inside its lease critical section, before recording the lease → ActiveIo or refused.
 * - [seal]: the original session's production detach. Admission for its capabilities is closed for ever.
 * - [released]: an admissible storage release. A sealed owner without leases is IoDrained.
 * - [drainedOrphan]: sealed + no lease + no admission in flight. Only then may the ledger CAS-remove the row.
 * Time, retries, B's requests and detach itself never move a lease. */
internal class BootstrapIoGate(private val drain:(engineId:String,capability:String)->Unit):ControlBootstrapGate {
    internal enum class State { ReservedNoIo, ActiveIo, IoDrained }
    private class Owner(val engineId:String,val capability:String) {
        var storageOwner:String?=null
        val leases=mutableSetOf<String>()
        var sealed=false
        var wake:((()->Unit)->Unit)?=null
        val state:State get()=when {leases.isNotEmpty()->State.ActiveIo;sealed && storageOwner!=null->State.IoDrained;else->State.ReservedNoIo}
    }
    private val owners=HashMap<String,Owner>()
    /** Used only when the original session serial no longer accepts work. */
    private val fallback by lazy {Executors.newSingleThreadExecutor {r ->Thread(r,"bootstrap-io-drain").apply {isDaemon=true}}}

    @Synchronized fun granted(capability:String,engineId:String) {
        check(capability !in owners)
        // beginBootstrap and sealDetached run on the same original session serial, so a grant is always
        // recorded before its engine's seal; no per-engine history is kept (no growth per detached engine).
        owners[capability]=Owner(engineId,capability)
    }
    @Synchronized fun forget(capability:String) {owners.remove(capability)}
    @Synchronized internal fun state(capability:String):State?=owners[capability]?.state

    /** Production detach of [engineId]'s session; [submit] runs work on that session's original serial. */
    fun seal(engineId:String,submit:(()->Unit)->Unit) {
        val drained=synchronized(this) {
            owners.values.filter {it.engineId==engineId}.onEach {it.sealed=true;it.wake=submit}.filter {it.leases.isEmpty()}.map {it.engineId to it.capability}
        }
        drained.forEach {(e,c)->wake(submit,e,c)}
    }
    @Synchronized fun drainedOrphan(capability:String,engineId:String):Boolean {
        val o=owners[capability] ?: return false
        return o.engineId==engineId && o.sealed && o.leases.isEmpty()
    }

    @Synchronized override fun admit(capability:String,storageOwner:String,leaseId:String) {
        val o=owners[capability] ?: throw IllegalStateException("database_bootstrap_foreign")
        if(o.sealed)throw IllegalStateException("database_bootstrap_sealed")
        if(o.storageOwner!=null && o.storageOwner!=storageOwner)throw IllegalStateException("database_bootstrap_foreign")
        o.storageOwner=storageOwner;check(o.leases.add(leaseId))
    }
    override fun released(capability:String,leaseId:String) {
        val wakeup=synchronized(this) {
            val o=owners[capability] ?: return
            if(!o.leases.remove(leaseId))return
            if(o.sealed && o.leases.isEmpty())o.wake?.let {Triple(it,o.engineId,o.capability)} else null
        } ?: return
        wake(wakeup.first,wakeup.second,wakeup.third)
    }
    private fun wake(submit:(()->Unit)->Unit,engineId:String,capability:String) {
        val task={drain(engineId,capability)}
        try {submit(task)}catch(_:RejectedExecutionException) {fallback.execute(task)}
    }
}
