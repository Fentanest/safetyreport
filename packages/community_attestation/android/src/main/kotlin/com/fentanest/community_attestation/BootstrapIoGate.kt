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

    /** Control session engineId of an engine's BinaryMessenger object. Production reads the immutable binding fixed
     * when the session was created ([bindEngine]); it never takes a session/ledger lock from inside storage. */
    @Volatile internal var engineOf:(Any)->String?={binding ->engineOfBinding(binding)}
    companion object {
        private val engineBindings=java.util.WeakHashMap<Any,String>()
        /** Set by CampaignControl.sessionFor in the same step that binds the messenger to its CURRENT session (leaf
         * lock). A messenger re-bound after its old session was released names the new session: still the same engine. */
        internal fun bindEngine(binding:Any,engineId:String)=synchronized(engineBindings) {engineBindings[binding]=engineId}
        internal fun engineOfBinding(binding:Any):String?=synchronized(engineBindings) {engineBindings[binding]}
    }
    override fun admit(capability:String,storageOwner:String,leaseId:String,engineBinding:Any) {
        val presenting=engineOf(engineBinding)
        synchronized(this) {
            val o=owners[capability] ?: throw IllegalStateException("database_bootstrap_foreign")
            // B1: the same actual native engine attachment, proven by object identity; a copied capability
            // presented first by another engine can neither claim nor poison this owner.
            if(presenting==null || presenting!=o.engineId)throw IllegalStateException("database_bootstrap_foreign")
            if(o.sealed)throw IllegalStateException("database_bootstrap_sealed")
            if(o.storageOwner!=null && o.storageOwner!=storageOwner)throw IllegalStateException("database_bootstrap_foreign")
            check(leaseId !in o.leases);o.storageOwner=storageOwner;o.leases.add(leaseId)
        }
    }
    /** Never-recorded lease (no I/O started): remove exactly that registration. Not a release, but a sealed owner
     * with no registration left is drained (nothing of it ever ran). */
    override fun abortAdmit(capability:String,leaseId:String)=released(capability,leaseId)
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
