package com.fentanest.community_attestation

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class CampaignControlV2ErrorTest {
    @Test fun ambiguousFaultAndUnknownDispositionNeverClaimRollback() {
        for(code in listOf("Fault","UnknownDisposition")) {
            val error=controlV2ErrorEnvelope(code)
            assertEquals(3,error.length());assertEquals(code,error.text("code"));assertTrue(error.isNull("accepted"));assertFalse(error.flag("retryable"))
        }
    }
    @Test fun knownRejectionsCarryRollbackAndTypedRetryability() {
        for(code in listOf("Invalid","Unsupported","Stale","Foreign","IntentOwnerMismatch","IntentPayloadChanged","InvalidTransition","Gap","Retired","SequenceExhausted")) {
            val error=controlV2ErrorEnvelope(code);assertFalse(error.flag("accepted"));assertFalse(error.flag("retryable"))
        }
        for(code in listOf("CapacityWait","StorageWait","Unavailable")) {
            val error=controlV2ErrorEnvelope(code);assertFalse(error.flag("accepted"));assertTrue(error.flag("retryable"))
        }
    }
    @Test fun lifecycleErrorsNeverClaimARequestRollbackAndPendingRetainsTheSameCompletion() {
        for(code in listOf("CompletionPending","CompletionMismatch","CompletionRequired","CompletionUnavailable")) {
            val error=controlV2ErrorEnvelope(code,true);assertTrue(error.isNull("accepted"));assertEquals(code=="CompletionPending",error.flag("retryable"))
        }
    }
    @Test fun channelConstructionAndUnusedDetachNeverOpenSharedControl() {
        val messenger=object:BinaryMessenger {
            override fun send(channel:String,message:ByteBuffer?) {fail()}
            override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {fail()}
            override fun setMessageHandler(channel:String,h:BinaryMessenger.BinaryMessageHandler?) {}
        }
        val channel=CampaignControlChannel(RuntimeEnvironment.getApplication(),messenger)
        var opens=0;channel.ledgerForTest={opens++;throw AssertionError("unused channel must remain memory-only")}
        channel.detach()
        assertEquals(0,opens)
    }
    @Test fun methodChannelDeliversErrorEnvelopeBeforeOpeningAuthority() {
        var handler:BinaryMessenger.BinaryMessageHandler?=null
        val messenger=object:BinaryMessenger {
            override fun send(channel:String,message:ByteBuffer?) {fail()}
            override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {fail()}
            override fun setMessageHandler(channel:String,h:BinaryMessenger.BinaryMessageHandler?) {handler=h}
        }
        val channel=CampaignControlChannel(RuntimeEnvironment.getApplication(),messenger)
        channel.ledgerForTest={throw AssertionError("G0 must precede ledger open")}
        try {
            for((method,args,code) in listOf(Triple("status",mapOf("protocol" to 1),"Invalid"),Triple("unknown",mapOf("protocol" to 2),"Unsupported"))) {
                val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip()
                var output:ByteBuffer?=null
                handler!!.onMessage(input) {output=it;output!!.flip()}
                try {StandardMethodCodec.INSTANCE.decodeEnvelope(output!!);fail("error required")}
                catch(e:FlutterException) {
                    assertEquals(code,e.code)
                    val detail=e.details as Map<*,*>
                    assertEquals(code,detail["code"]);assertEquals(false,detail["accepted"]);assertEquals(false,detail["retryable"])
                }
            }
        }finally {channel.detach()}
    }
}
