package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.plugin.common.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Mandatory case29 native supplement: actual A packet crosses the actual B channel. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class RecoveryCase29NativeSupplementTest {
    @Test fun sourceAPacketInFreshSessionBIsMismatchWithoutALedgerLookupOrRootRecreation() {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000L},{1000L})
        val a=Messenger();val b=Messenger();val app=RuntimeEnvironment.getApplication()
        val ca=CampaignControlChannel(app,a).also {it.ledgerForTest={ledger}}
        var bLookups=0;val cb=CampaignControlChannel(app,b).also {it.ledgerForTest={bLookups++;ledger}}
        try {
            val status=a.invoke("status",mapOf("protocol" to 2)) as Map<*,*>
            val packet=listOf("ledgerEpoch","processEpoch","rootId","generation","producerCapability").associateWith {status[it]}.toMutableMap()
            packet.putAll(mapOf("protocol" to 2,"producer" to "dartRoot","sessionId" to ca.completionSession.sessionId,"completionId" to uuid(),"ownerRevision" to 1L))
            val closed=a.invoke("finishOwnedScope",packet) as Map<*,*>;assertEquals("OwnedScopeClosed",closed["disposition"])
            assertEquals(0L,ledger.v2Count("request_stream"));assertNull(cb.completionSession.root)
            val error=assertThrows(FlutterException::class.java){b.invoke("finishOwnedScope",packet)}
            assertEquals("CompletionMismatch",error.code);assertEquals(0,bLookups)
            assertNull(cb.completionSession.root);assertFalse(cb.completionSession.rootWasEverAttached)
            assertEquals(0L,ledger.v2Count("request_stream"));assertEquals(0L,ledger.v2Count("request_producer"))
        }finally {ca.detach();cb.detach();db.close()}
    }
    private class Messenger:BinaryMessenger {
        private val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        private val progress=TestCompletionReceiver()
        override fun send(channel:String,message:ByteBuffer?){throw AssertionError("outbound")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?){progress.receive(message,callback)}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        fun invoke(method:String,args:Map<String,Any?>):Any? {
            progress.remember(method,args)
            val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip();val replies=LinkedBlockingQueue<ByteBuffer>()
            handlers.getValue("com.fentanest.mysafetyreport/campaign_control_v2").onMessage(input){reply ->reply!!.flip();replies.add(reply)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline){shadowOf(Looper.getMainLooper()).idle();replies.poll(5,TimeUnit.MILLISECONDS)?.let {return StandardMethodCodec.INSTANCE.decodeEnvelope(it)}}
            throw AssertionError("native completion reply timeout")
        }
    }
}
