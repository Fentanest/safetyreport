package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.plugin.common.*
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignRetainedChannelTest {
    @Test fun realMethodChannelBootstrapsAndReplayedEntryNeverGrantsSecondBody() {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val messenger=Messenger()
        val channel=CampaignControlChannel(RuntimeEnvironment.getApplication(),messenger);var opens=0;channel.ledgerForTest={opens++;ledger}
        try {
            try {messenger.invoke("beginBootstrap",mapOf("protocol" to 1),legacy=true);fail()}catch(e:FlutterException){assertEquals("Unsupported",e.code);assertEquals(false,(e.details as Map<*,*>)["accepted"])}
            assertEquals(0,opens);assertEquals(0,ledger.v2Count("request_stream"))
            var ordinalWork=1L;var ordinalSettle=1L
            fun execute(method:String,payload:Map<String,Any?>,consumer:String):Map<String,Any?> {
                val status=messenger.invoke("status",mapOf("protocol" to 2));val lane=controlV2Lane(method)
                val ticket=messenger.invoke("issueIntentTicket",mapOf("protocol" to 2,"ledgerEpoch" to status["ledgerEpoch"],"processEpoch" to status["processEpoch"],"rootId" to status["rootId"],
                    "producer" to "dartRoot","producerCapability" to status["producerCapability"],"intentOrdinal" to if(lane=="work")ordinalWork else ordinalSettle,
                    "intentNonce" to uuid(),"consumerOwner" to consumer,"lane" to lane))["ticket"]
                val next=((status["lanes"] as Map<*,*>)[lane] as Map<*,*>)["nextSeq"]
                val handle=messenger.invoke("stageRequest",mapOf("ticket" to ticket,"expectedNext" to next,"command" to mapOf("businessMethod" to method,"payload" to payload)))["handle"]
                @Suppress("UNCHECKED_CAST")
                fun value(reply:Map<String,Any?>)=((reply["reply"] as Map<*,*>)["result"] as Map<String,Any?>)
                val first=value(messenger.invoke("executeRequest",mapOf("handle" to handle)))
                val replay=value(messenger.invoke("executeRequest",mapOf("handle" to handle)))
                assertEquals(false,replay["grant"]);assertEquals(true,replay["replayed"])
                messenger.invoke("consumeRequest",mapOf("handle" to handle,"consumption" to if(first["grant"]==true && method=="enterUnit")"fresh_enter_owned" else "metadata_registered"))
                assertEquals("Acked",messenger.invoke("ackRequest",mapOf("handle" to handle))["disposition"])
                assertEquals("AlreadyAcked",messenger.invoke("ackRequest",mapOf("handle" to handle))["disposition"])
                if(lane=="work")ordinalWork++ else ordinalSettle++
                return first
            }
            val bootOwner=uuid();val bootstrap=execute("beginBootstrap",emptyMap(),bootOwner)
            execute("bootstrapDbVerified",mapOf("capability" to bootstrap["capability"],"dbUuid" to uuid()),bootOwner)
            val status=messenger.invoke("status",mapOf("protocol" to 2));assertEquals("Ready",status["health"])
            val owner=uuid();val parent=execute("enterOrCoalesceDriver",mapOf("dbUuid" to status["boundDbUuid"]),owner)
            assertEquals(true,execute("enterUnit",mapOf("handle" to parent["handle"]),owner)["grant"])
            execute("finishDriverWithoutPlan",mapOf("handle" to parent["handle"],"resourcesEnded" to true,"outcome" to "yield"),owner)
            assertEquals(0,ledger.v2Count("participant"));assertEquals(0,ledger.v2Count("operation_receipt"));assertEquals(0,ledger.v2Count("request_head"))
            assertEquals(1,ledger.v2Count("request_stream"));assertEquals(2,ledger.v2Count("request_producer"))
        }finally {channel.detach();db.close()}
    }
    private class Messenger:BinaryMessenger {
        private val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        override fun send(channel:String,message:ByteBuffer?) {throw AssertionError("unexpected outbound call")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {throw AssertionError("unexpected outbound call")}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?) {if(handler==null)handlers.remove(channel) else handlers[channel]=handler}
        @Suppress("UNCHECKED_CAST") fun invoke(method:String,args:Map<String,Any?>,legacy:Boolean=false):Map<String,Any?> {
            val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip();val replies=LinkedBlockingQueue<ByteBuffer>()
            handlers.getValue("com.fentanest.mysafetyreport/campaign_control_v${if(legacy)1 else 2}").onMessage(input) {reply ->reply!!.flip();replies.add(reply)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline) {shadowOf(Looper.getMainLooper()).idle();replies.poll(5,TimeUnit.MILLISECONDS)?.let {return StandardMethodCodec.INSTANCE.decodeEnvelope(it) as Map<String,Any?>}}
            throw AssertionError("method channel reply timeout")
        }
    }
}
