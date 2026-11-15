package com.fentanest.community_attestation

import io.flutter.plugin.common.*
import org.json.JSONObject
import java.nio.ByteBuffer

/** Controlled native-component transport receiver, not an actual Dart source executor.
 * It accepts terminal delivery only against a packet this test actually sent. */
internal class TestCompletionReceiver {
    private val packets=mutableMapOf<String,JSONObject>()
    val events=mutableListOf<JSONObject>()
    fun remember(method:String,args:Map<*,*>?) {
        if(args!=null && method in setOf("finish","worker.finish","finishOwnedScope")) {
            val packet=JSONObject(args);packets[digest(canonical(packet))]=JSONObject(packet.toString())
        }
    }
    fun receive(message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {
        val input=message!!.duplicate().apply {flip()};val call=StandardMethodCodec.INSTANCE.decodeMethodCall(input)
        check(call.method=="completionProgress")
        val event=JSONObject(call.arguments as Map<*,*>);check(controlV2Matches(controlV2Schemas.getJSONObject("completionProgressEvent"),event));events.add(event)
        var disposition="Received"
        event.optJSONObject("terminalResult")?.let {result ->
            val packet=packets[result.text("packetDigest")] ?: error("native terminal result has no original test packet")
            val completion=if(result.text("completionKind")=="worker")packet.getJSONObject("completion") else packet
            val reply=result.getJSONObject("reply")
            check(completion.text("sessionId")==event.text("sessionId") && reply.text("sessionId")==event.text("sessionId") && reply.text("completionId")==completion.text("completionId"))
            if(result.text("completionKind")=="worker")check(completion.text("engineId")==event.text("engineId") && completion.text("runId")==event.text("runId") && completion.text("control")==reply.text("control"))
            disposition="ResultReceived"
        }
        val ack=obj("kind" to "completionProgressAck","protocol" to 2,"sessionId" to event.get("sessionId"),"engineId" to event.get("engineId"),"runId" to event.get("runId"),"revision" to event.get("revision"),"disposition" to disposition)
        val encoded=StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(codec(ack));encoded.flip();callback!!.reply(encoded)
    }
}
