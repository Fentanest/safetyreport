package com.fentanest.community_attestation

import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Test transport only: real serial tasks/latches and actual native events. No verdict/count injection. */
internal class CompletionHostPort(private val session:()->NativeCompletionSession,private val output:(JSONObject)->Unit,private val jvmTransport:Boolean):AutoCloseable {
    private data class Gate(val release:CountDownLatch=CountDownLatch(1),val started:CountDownLatch=CountDownLatch(1),val released:AtomicBoolean=AtomicBoolean())
    private data class Delivery(val id:Long,val event:JSONObject,val ack:(JSONObject?)->Unit)
    private val gates=java.util.concurrent.ConcurrentHashMap<String,Gate>()
    private val deliveries=linkedMapOf<Long,Delivery>();private var deliveryId=0L
    private val observed=java.util.ArrayDeque<Delivery>()
    private val executor=ScheduledThreadPoolExecutor(1).apply {removeOnCancelPolicy=true}
    private val clock=object:CompletionDeliveryScheduler {
        override fun post(action:()->Unit){executor.execute(action)}
        override fun after(delayMs:Long,action:()->Unit):CompletionDeliveryCancellation {
            val future=executor.schedule(action,delayMs,TimeUnit.MILLISECONDS);return CompletionDeliveryCancellation {future.cancel(false);Unit}
        }
    }
    @Synchronized fun capture(event:JSONObject,ack:(JSONObject?)->Unit) {
        val delivery=Delivery(++deliveryId,JSONObject(event.toString()),ack);deliveries[delivery.id]=delivery;observed.addLast(delivery)
    }
    private fun direct(command:JSONObject):JSONObject?=when(command.optString("op")) {
        "progress_subscribe"->{
            if(jvmTransport)session().bindCompletionProgress(clock,object:CompletionDeliverySink {
                override fun available()=!executor.isShutdown
                override fun send(event:JSONObject,ack:(JSONObject?)->Unit)=capture(event,ack)
            })
            obj("testOp" to "progress_subscribe","currentSession" to session().describe(),"mailbox" to session().completionProgressSnapshot())
        }
        "progress_events"->synchronized(this) {
            val events=JSONArray();while(observed.isNotEmpty()) {val next=observed.removeFirst();events.put(obj("deliveryId" to next.id,"event" to next.event))}
            obj("testOp" to "progress_events","events" to events)
        }
        "progress_ack"->{
            val id=command.number("deliveryId");val delivery=synchronized(this){deliveries.remove(id)} ?: throw ControlError("Foreign")
            delivery.ack(command.getJSONObject("ack"));obj("testOp" to "progress_ack","deliveryId" to id,"forwarded" to true)
        }
        "progress_snapshot"->obj("testOp" to "progress_snapshot","currentSession" to session().describe(),"mailbox" to session().completionProgressSnapshot(),"queued" to session().pendingCalls)
        "serial_hold"->{
            val current=session();val gate=Gate();val id=uuid();gates[id]=gate
            current.submit {gate.started.countDown();gate.release.await()}
            obj("testOp" to "serial_hold","gateId" to id,"currentSession" to current.describe(),"started" to (gate.started.count==0L))
        }
        "serial_release"->{
            val id=command.text("gateId");val gate=gates[id] ?: throw ControlError("Foreign")
            val first=gate.released.compareAndSet(false,true);if(first)gate.release.countDown()
            obj("testOp" to "serial_release","gateId" to id,"released" to first)
        }
        else->null
    }
    /** Reader handles only test release/event controls out of band. Ordinary native RPC replies
     * remain raw and ordered; test controls are distinguished by testOp (may overtake a blocked RPC). */
    fun commands(pump:()->Unit={}):Sequence<JSONObject> {
        val inbox=LinkedBlockingQueue<JSONObject>();val done=AtomicBoolean()
        Thread({
            try {
                generateSequence(::readLine).forEach {line ->
                    try {
                        val command=JSONObject(line);require(!command.has("expect"))
                        val reply=direct(command)
                        if(reply==null)inbox.put(command) else output(reply)
                    }catch(e:Exception){output(obj("testOp" to "error","code" to ((e as? ControlError)?.code ?: "Invalid")))}
                }
            }finally {done.set(true);gates.values.forEach {it.release.countDown()}}
        },"native-host-test-controls").apply {isDaemon=true;start()}
        return generateSequence {
            var value:JSONObject?=null
            while(value==null && !(done.get() && inbox.isEmpty())) {pump();value=inbox.poll(10,TimeUnit.MILLISECONDS)}
            value
        }
    }
    override fun close(){gates.values.forEach {it.release.countDown()};executor.shutdownNow()}
}
