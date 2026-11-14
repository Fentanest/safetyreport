package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.plugin.common.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.annotation.LooperMode
import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** case60: production channel callbacks, no host effect substituted for a Dart join. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class InternalStopActualCallbackTest {
    internal class World:AutoCloseable {
        var now=1000L;val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{now},{now});val database=uuid()
        val ma=Messenger();val mb=Messenger();val app=RuntimeEnvironment.getApplication()
        val ca=CampaignControlChannel(app,ma).also {it.ledgerForTest={ledger}}
        val cb=CampaignControlChannel(app,mb).also {it.ledgerForTest={ledger}}
        val a:CampaignAttachment get()=ca.completionSession.root!!
        val b:CampaignAttachment get()=cb.completionSession.root!!
        fun initialize(b:Boolean=true) {
            ma.invoke("status",obj("protocol" to 2));if(b)mb.invoke("status",obj("protocol" to 2))
            val boot=native("beginBootstrap");native("bootstrapDbVerified","capability" to boot.text("capability"),"dbUuid" to database)
        }
        fun native(method:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(a,method,obj(*fields))
        fun resetAndEnd() {
            val h=native("enterOrCoalesceDriver","dbUuid" to database).text("handle");native("enterUnit","handle" to h)
            native("dbResetObserved","handle" to h,"observedDbUuid" to null)
            native("finishDriverWithoutPlan","handle" to h,"resourcesEnded" to true,"outcome" to "stopped")
        }
        fun idleSerial(channel:CampaignControlChannel) {val done=CompletableFuture<Unit>();channel.completionSession.submit {done.complete(Unit)};done.get(10,TimeUnit.SECONDS)}
        override fun close(){shadowOf(Looper.getMainLooper()).idle();idleSerial(ca);idleSerial(cb);ca.detach();cb.detach();ca.completionSession.serial.shutdown();cb.completionSession.serial.shutdown();ca.completionSession.serial.awaitTermination(5,TimeUnit.SECONDS);cb.completionSession.serial.awaitTermination(5,TimeUnit.SECONDS);db.close()}
    }
    @Test fun completedReadonlyExistingRootReplyCannotPermanentlyPinAnotherRootsInternalStop()=World().use {w ->
        w.initialize();val held=w.mb.start("status",obj("protocol" to 2));w.idleSerial(w.cb)
        assertTrue(held.isEmpty());assertEquals(1,w.b.callbacksInFlight)
        assertFalse(w.ledger.v2.hasUncertainNativeControl())
        w.resetAndEnd()
        assertEquals(0L,w.ledger.v2Count("barrier"));assertEquals(0L,w.ledger.v2Count("participant"));assertEquals(1,w.b.callbacksInFlight)
        assertEquals("InProgress",w.ledger.v2Read("control","1")!!.text("resetState"))
        shadowOf(Looper.getMainLooper()).idle();assertNotNull(held.poll(10,TimeUnit.SECONDS));w.idleSerial(w.cb)
        assertEquals(0,w.b.callbacksInFlight)
    }
    @Test fun actualAcceptedMutableTicketReplyInAnotherRootStillPinsUntilTheRealCallbackEnds()=World().use {w ->
        w.initialize();val status=w.mb.invoke("status",obj("protocol" to 2))
        val args=obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to status.text("processEpoch"),"rootId" to status.text("rootId"),"producer" to "dartRoot","producerCapability" to status.text("producerCapability"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number("work"),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work")
        val held=w.mb.start("issueIntentTicket",args);w.idleSerial(w.cb);assertTrue(held.isEmpty());assertTrue(w.ledger.v2.hasUncertainNativeControl())
        w.resetAndEnd();assertEquals(1L,w.ledger.v2Count("barrier"));assertEquals(0L,w.ledger.v2Count("participant"))
        shadowOf(Looper.getMainLooper()).idle();assertNotNull(held.poll(10,TimeUnit.SECONDS));w.idleSerial(w.cb)
        assertEquals(0L,w.ledger.v2Count("barrier"));assertEquals("InProgress",w.ledger.v2Read("control","1")!!.text("resetState"))
    }
    @Test fun statusThatActuallyExpiresStateIsNotReadonlyEvenOnAnExistingRoot()=World().use {w ->
        w.initialize();w.native("acquireStop","ownerId" to "original","ttlMs" to 1000L);w.now+=2000
        val held=w.mb.start("status",obj("protocol" to 2));w.idleSerial(w.cb);assertTrue(held.isEmpty())
        assertTrue(w.ledger.v2.hasUncertainNativeControl());assertEquals(1,w.b.callbacksInFlight)
        w.db.rawQuery("SELECT body FROM barrier",null).use {it.moveToFirst();assertEquals("Stale",JSONObject(it.getString(0)).text("state"))}
    }
    @Test fun firstStatusWithNewAttachmentNeverBecomesReadonlyMerelyByItsMethodName()=World().use {w ->
        w.initialize(false);val held=w.mb.start("status",obj("protocol" to 2));w.idleSerial(w.cb)
        assertTrue(held.isEmpty());assertEquals(1,w.b.callbacksInFlight);assertTrue(w.ledger.v2.hasUncertainNativeControl())
    }
    internal class Messenger:BinaryMessenger {
        private val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        override fun send(channel:String,message:ByteBuffer?){throw AssertionError("outbound")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?){throw AssertionError("outbound")}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        fun start(method:String,args:JSONObject):LinkedBlockingQueue<ByteBuffer> {
            val encoded=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,codec(args)));encoded.flip();val replies=LinkedBlockingQueue<ByteBuffer>()
            handlers.getValue("com.fentanest.mysafetyreport/campaign_control_v2").onMessage(encoded){reply ->reply!!.flip();replies.add(reply)}
            return replies
        }
        fun invoke(method:String,args:JSONObject):JSONObject {
            val replies=start(method,args);val until=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<until){shadowOf(Looper.getMainLooper()).idle();replies.poll(5,TimeUnit.MILLISECONDS)?.let {return JSONObject(StandardMethodCodec.INSTANCE.decodeEnvelope(it) as Map<*,*>)}}
            throw AssertionError("native callback timed out")
        }
    }
}
