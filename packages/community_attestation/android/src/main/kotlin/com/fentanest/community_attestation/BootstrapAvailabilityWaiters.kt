package com.fentanest.community_attestation

import org.json.JSONObject
import java.util.UUID

/** ENGINE-ORPHAN 4.1 (optlink-4.8) `awaitBootstrapAvailability` waiters of ONE ledger, process memory.
 *
 * One slot per engine session `{generation, waiterId, row, outcome, delivery}` (bounded). Registration and the
 * check of the current bootstrap row happen inside the ledger's critical section, and the row's removal is
 * reported from the ledger's committed transition (afterCommit) under the same lock order — so no transition is
 * lost between check and registration (W1). A delivery only POSTS the reply (never runs under/holds a lock and is
 * not a counted owner task or finish-blocking reference). Wake only: no grant, no capability, no reservation.
 * Leaf lock: never calls the ledger, a session or storage while held. */
internal class BootstrapAvailabilityWaiters {
    /** Posts one reply outside every lock (MethodChannel result on the main thread). */
    internal fun interface Delivery { fun deliver(reply:JSONObject?,errorCode:String?) }
    private class Slot(val generation:Long,val waiterId:String,val row:String?,var outcome:String?,var delivery:Delivery?)
    private val slots=HashMap<NativeCompletionSession,Slot>()

    companion object {
        /** Strict args check `{protocol:2, waiterId:uuid, generation:positive}` (same rule as the 4.8 schema). */
        fun parse(args:JSONObject):Pair<String,Long> {
            if(args.keys().asSequence().toSet()!=setOf("protocol","waiterId","generation"))invalid()
            if(args.number("protocol")!=2L)invalid()
            val id=args.text("waiterId");if(runCatching {UUID.fromString(id).toString()==id}.getOrDefault(false).not())invalid()
            val generation=args.number("generation");if(generation<1)invalid()
            return id to generation
        }
        fun available(waiterId:String,generation:Long)=obj("disposition" to "BootstrapAvailable","grant" to false,"waiterId" to waiterId,"generation" to generation)
    }

    /** Call inside the ledger transaction that read [currentRow] (null = no bootstrap row) and [releasedNow]
     * (that row is gone or drainable for this caller). Returns the immediate reply, or null when the waiter is
     * pending and [delivery] will be called once later. Throws Retired/Busy per the W3 fence. */
    @Synchronized fun register(session:NativeCompletionSession,waiterId:String,generation:Long,currentRow:String?,releasedNow:Boolean,delivery:Delivery):JSONObject? {
        if(session.detached || session.closing)throw ControlError("CompletionUnavailable")
        val slot=slots[session]
        if(slot!=null) {
            if(generation<slot.generation || (generation==slot.generation && waiterId!=slot.waiterId))throw ControlError("Retired")
            if(generation==slot.generation) {
                slot.outcome?.let {return if(it=="available")available(waiterId,generation) else throw ControlError("CompletionUnavailable")}
                // Same logical waiter: the newer delivery attempt replaces the older one, which ends unavailable.
                val replaced=slot.delivery;slot.delivery=delivery
                replaced?.deliver(null,"CompletionUnavailable")
                return null
            }
            if(slot.outcome==null)throw ControlError("Busy") // the gateway is single-flight
        }
        if(currentRow==null || releasedNow) {
            slots[session]=Slot(generation,waiterId,currentRow,"available",null)
            return available(waiterId,generation)
        }
        slots[session]=Slot(generation,waiterId,currentRow,null,delivery)
        return null
    }

    /** From the committed removal of bootstrap row [row] (afterCommit, ledger lock order). */
    @Synchronized fun rowRemoved(row:String) {
        for(slot in slots.values) if(slot.outcome==null && slot.row==row) {
            slot.outcome="available"
            val d=slot.delivery;slot.delivery=null
            d?.deliver(available(slot.waiterId,slot.generation),null)
        }
    }

    /** W2: the session's stop/detach/channel disposal; the exact waiter is unregistered and told unavailable. */
    @Synchronized fun sessionEnded(session:NativeCompletionSession) {
        val slot=slots.remove(session) ?: return
        if(slot.outcome==null) slot.delivery?.deliver(null,"CompletionUnavailable")
    }

    @Synchronized internal fun pendingCount()=slots.values.count {it.outcome==null}
}

/** Channel entry of `awaitBootstrapAvailability`: register/check on the session serial and return that task at
 * once (W1); the deferred reply is delivered by [post] outside every lock. */
internal fun awaitBootstrapAvailability(session:NativeCompletionSession,ledger:()->CampaignLedger,args:JSONObject,
                                        post:(()->Unit)->Unit,reply:(JSONObject?,String?)->Unit) {
    val (waiterId,generation)=try {BootstrapAvailabilityWaiters.parse(args)}catch(e:ControlError) {post {reply(null,e.code)};return}
    val delivery=BootstrapAvailabilityWaiters.Delivery {value,code ->post {reply(value,code)}}
    try {
        session.submit {
            try {
                val immediate=(session.boundLedger ?: ledger()).registerBootstrapWaiter(session,waiterId,generation,delivery)
                if(immediate!=null)post {reply(immediate,null)}
            }catch(e:Exception) {val code=(e as? ControlError)?.code ?: "Fault";post {reply(null,code)}}
        }
    }catch(_:java.util.concurrent.RejectedExecutionException) {post {reply(null,"CompletionUnavailable")}}
}
