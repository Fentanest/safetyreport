package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Native delivery state only. A controlled transport is not a Dart collector/source verdict. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class NativeCompletionMailboxTest {
    private class Clock:CompletionDeliveryScheduler {
        private data class Task(val at:Long,val id:Long,val action:()->Unit,var cancelled:Boolean=false)
        private var now=0L;private var id=0L;private val tasks=mutableListOf<Task>()
        override fun post(action:()->Unit){tasks.add(Task(now,++id,action))}
        override fun after(delayMs:Long,action:()->Unit):CompletionDeliveryCancellation {val t=Task(now+delayMs,++id,action);tasks.add(t);return CompletionDeliveryCancellation {t.cancelled=true}}
        fun advance(by:Long=0) {val until=now+by;var count=0;while(true){val t=tasks.filter {!it.cancelled && it.at<=until}.minWithOrNull(compareBy<Task>{it.at}.thenBy{it.id}) ?: break;tasks.remove(t);now=t.at;t.action();check(++count<10000)};now=until}
    }
    private class Transport:CompletionDeliverySink {
        var live=true;val events=mutableListOf<JSONObject>();val replies=mutableListOf<(JSONObject?)->Unit>()
        override fun available()=live
        override fun send(event:JSONObject,ack:(JSONObject?)->Unit){events.add(JSONObject(event.toString()));replies.add(ack)}
        fun ack(index:Int=events.lastIndex,disposition:String="Received",change:(JSONObject)->Unit={}) {
            val e=events[index];val value=obj("kind" to "completionProgressAck","protocol" to 2,"sessionId" to e.get("sessionId"),"engineId" to e.get("engineId"),"runId" to e.get("runId"),"revision" to e.get("revision"),"disposition" to disposition)
            change(value);replies[index](value)
        }
    }
    private class World:AutoCloseable {
        val session=NativeCompletionSession.worker(uuid());val box=NativeCompletionMailbox(session.sessionId,session.engineId,session.runId);val clock=Clock();val transport=Transport()
        init {box.bind(clock,transport)}
        fun terminal():Pair<JSONObject,JSONObject> {
            val packet=obj("outcome" to "not_eligible","completion" to obj("sessionId" to session.sessionId,"engineId" to session.engineId,"runId" to session.runId,"completionId" to uuid(),"ownerRevision" to 0L,"control" to "unused"))
            return packet to session.workerFinish(packet) // actual native never-attached terminal result, not an injected verdict
        }
        fun commit(packet:JSONObject,reply:JSONObject)=box.commitTerminal("worker",packet,reply){}
        override fun close(){session.serial.shutdownNow()}
    }
    @Test fun baselineDoesNotReplayHistoryAndRetryCannotResetDirtyProgress()=World().use {w ->
        w.box.progress();w.clock.advance();assertTrue(w.transport.events.isEmpty());w.box.arm();assertEquals(1L,w.box.snapshot().number("baseline"))
        w.box.progress();w.box.arm();w.clock.advance();assertEquals(1,w.transport.events.size);assertEquals(2L,w.transport.events.single().number("revision"))
        w.transport.ack();w.clock.advance(20000);assertEquals(1,w.transport.events.size)
    }
    @Test fun oldAckNeverClearsNewProgressAndPayloadOfOfferedRevisionNeverChanges()=World().use {w ->
        w.box.arm();w.box.progress();w.clock.advance();val old=canonical(w.transport.events[0]);w.box.progress();w.transport.ack(0);w.clock.advance()
        assertEquals(2,w.transport.events.size);assertEquals(1L,w.box.snapshot().number("ackThrough"));assertEquals(2L,w.transport.events[1].number("revision"));assertEquals(old,canonical(w.transport.events[0]))
        w.transport.ack(0);assertEquals(1L,w.box.snapshot().number("ackThrough"));w.transport.ack(1);w.clock.advance(5000);assertEquals(2,w.transport.events.size)
    }
    @Test fun lostOrHangingCallbackExpiresOnlyAttemptAndLateGenerationCannotAcknowledge()=World().use {w ->
        w.box.arm();w.box.progress();w.clock.advance();val event=canonical(w.transport.events[0]);w.clock.advance(250)
        assertEquals(2,w.transport.events.size);assertEquals(event,canonical(w.transport.events[1]));w.transport.ack(0);assertEquals(0L,w.box.snapshot().number("ackThrough"))
        w.clock.advance(1000);assertEquals(3,w.transport.events.size);w.transport.ack(2);w.clock.advance(10000);assertEquals(3,w.transport.events.size);assertEquals(1L,w.box.snapshot().number("revision"))
    }
    @Test fun terminalReceivedAndClosedDoNotReleaseResultButResultReceivedDoesOnce()=World().use {w ->
        val (packet,reply)=w.terminal();var stored=0;var receipts=0;w.box.arm();w.box.whenResultReceived {receipts++}
        w.box.commitTerminal("worker",packet,reply){stored++};w.clock.advance();val original=canonical(w.transport.events[0]);assertEquals(1,stored)
        w.transport.ack(disposition="Received");assertTrue(w.box.resultDeliveryPending());assertEquals(0,receipts)
        w.clock.advance(250);assertEquals(original,canonical(w.transport.events[1]));w.transport.ack(disposition="Closed");assertTrue(w.box.resultDeliveryPending())
        w.clock.advance(1000);w.transport.ack(disposition="ResultReceived");assertFalse(w.box.resultDeliveryPending());assertEquals(1,receipts)
        w.transport.ack(disposition="ResultReceived");w.clock.advance(10000);assertEquals(1,receipts);assertEquals(3,w.transport.events.size)
        assertEquals(digest(canonical(packet)),w.transport.events[0].getJSONObject("terminalResult").text("packetDigest"));assertEquals(canonical(reply),canonical(w.transport.events[0].getJSONObject("terminalResult").getJSONObject("reply")))
    }
    @Test fun terminalSlotSurvivesLaterOrdinaryProgressAndFiniteConsecutiveLosses()=World().use {w ->
        val (packet,reply)=w.terminal();w.box.arm();w.commit(packet,reply);w.clock.advance();val original=canonical(w.transport.events[0]);w.box.progress();w.box.progress()
        for(delay in listOf(250L,1000L,5000L,5000L,5000L)){w.clock.advance(delay);assertEquals(original,canonical(w.transport.events.last()))}
        assertEquals(1L,w.box.snapshot().number("terminalRevision"));assertEquals(3L,w.box.snapshot().number("revision"));assertTrue(w.box.resultDeliveryPending())
        w.transport.ack(disposition="ResultReceived");w.clock.advance();assertFalse(w.transport.events.last().has("terminalResult"));assertEquals(3L,w.transport.events.last().number("revision"))
        w.transport.ack(disposition="Closed");w.clock.advance(20000);assertFalse(w.box.snapshot().flag("armed"))
    }
    @Test fun foreignIdentityRevisionAndOrdinaryResultAckCannotClearResponsibility()=World().use {w ->
        w.box.arm();w.box.progress();w.clock.advance();w.transport.ack(disposition="ResultReceived");assertEquals(0L,w.box.snapshot().number("ackThrough"))
        for(field in listOf("sessionId","engineId","runId"))w.transport.ack {it.put(field,uuid())}
        w.transport.ack {it.put("revision",77L)};w.transport.ack {it.put("extra",true)};w.transport.ack(disposition="Ignored")
        assertEquals(0L,w.box.snapshot().number("ackThrough"));w.clock.advance(250);assertEquals(2,w.transport.events.size)
    }
    @Test fun sourceResultReceiptLossReoffersSameResultWithoutNewTerminalRevision()=World().use {w ->
        val (packet,reply)=w.terminal();w.box.arm();w.commit(packet,reply);w.clock.advance()
        // No response reaches native for the first offer (lost ResultReceived).
        w.clock.advance(250);val retry=w.transport.events.last()
        assertEquals(digest(canonical(packet)),retry.getJSONObject("terminalResult").text("packetDigest"))
        w.transport.ack(disposition="ResultReceived");w.clock.advance(20000);assertEquals(1L,w.box.snapshot().number("revision"));assertEquals(2,w.transport.events.size)
    }
    @Test fun rejectedPostRearmsItselfWithoutNewProgress()=World().use {w ->
        var rejectionsLeft=1 // the progress pump is rejected once; the retry must deliver
        val flaky=object:CompletionDeliveryScheduler by w.clock {
            override fun post(action:()->Unit){if(rejectionsLeft-->0)throw java.util.concurrent.RejectedExecutionException("test post rejection");w.clock.post(action)}
        }
        w.box.bind(flaky,w.transport)
        w.box.arm();w.box.progress()
        w.clock.advance()
        assertTrue("rejected posts deliver nothing yet",w.transport.events.isEmpty())
        w.clock.advance(1000)
        assertEquals("a rejected post must re-arm the pump on its own",1,w.transport.events.size)
        w.transport.ack()
    }
    @Test fun unavailableTransportPreservesStateAndSameOwnerRebindingCanDeliver()=World().use {w ->
        w.transport.live=false;val (packet,reply)=w.terminal();w.box.arm();w.commit(packet,reply);w.clock.advance();assertTrue(w.box.resultDeliveryPending());assertTrue(w.transport.events.isEmpty())
        val fresh=Transport();w.box.bind(w.clock,fresh);w.clock.advance();assertEquals(1,fresh.events.size);fresh.ack(disposition="ResultReceived");assertFalse(w.box.resultDeliveryPending())
    }
    @Test fun terminalCommitIsImmutableAndExactReentryCreatesNoNewProgress()=World().use {w ->
        val (packet,reply)=w.terminal();w.commit(packet,reply);w.clock.advance();w.commit(JSONObject(packet.toString()),JSONObject(reply.toString()));assertEquals(1L,w.box.snapshot().number("revision"))
        try{w.commit(JSONObject(packet.toString()).put("outcome","executed"),reply);fail()}catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
        assertEquals(1L,w.box.snapshot().number("revision"));assertTrue(w.box.resultDeliveryPending())
    }
    @Test fun delayedPreArmLedgerHintCannotManufactureAPostArmWake()=World().use {w ->
        val monitor=Any();w.box.progressAfterLedger(monitor);w.box.arm();w.clock.advance();assertTrue(w.transport.events.isEmpty())
        w.box.progressAfterLedger(monitor);w.clock.advance();assertEquals(1,w.transport.events.size);assertEquals(1L,w.transport.events.single().number("revision"))
    }
    @Test fun terminalCommitDoesNotReplaceAnAlreadyOfferedOrdinaryPayload()=World().use {w ->
        w.box.arm();w.box.progress();w.clock.advance();val old=canonical(w.transport.events.single());val (packet,reply)=w.terminal();w.commit(packet,reply)
        assertEquals(old,canonical(w.transport.events.single()));assertFalse(w.transport.events.single().has("terminalResult"))
        w.transport.ack();w.clock.advance();assertEquals(2L,w.transport.events.last().number("revision"));assertTrue(w.transport.events.last().has("terminalResult"))
    }
}
