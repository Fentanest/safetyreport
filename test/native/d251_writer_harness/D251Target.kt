package com.fentanest.community_attestation

import android.content.Context
import android.os.Looper
import com.fentanest.app_file_storage.AppFileStoragePlugin
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.json.JSONArray
import org.json.JSONObject
import org.robolectric.Shadows.shadowOf
import java.io.PrintStream
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.TimeUnit

/** Target-only adapter. The historical producer builds never link these newer APIs. */
object D251Target {
    @JvmStatic fun run(app: Context, mode: String, out: PrintStream): JSONObject = when (mode) {
        "inventory" -> inventory(app)
        "port" -> RestartControlPortImpl.eligibility(app).let { result ->
            JSONObject().put("verdict", result.verdict.wire)
                .put("reason", result.reason ?: JSONObject.NULL)
                .put("planPhase", result.planPhase ?: JSONObject.NULL)
                .put("planBound", result.planBound ?: JSONObject.NULL)
        }
        "product-bridge" -> bridge(app, out)
        else -> error("Unknown target mode: $mode")
    }

    private fun inventory(app: Context): JSONObject {
        val directory = app.noBackupFilesDir
        // This diagnostic runs in a dedicated copy before the ordered trials.
        val io = ControlRecoveryIo(app, directory) {}
        val probe = ControlRecoveryProbe(io).inspect()
        val reads = ControlRecoveryInventory(app, io, probe).captureForD370(ignoreOwnJournal = false)
        val pin = ControlRecoveryOriginAudit(io).load()
        return JSONObject()
            .put("probe", probe.kind.name)
            .put("ordinary", reads.ordinary.json())
            .put("producer", reads.producerAudit().json())
            .put("installation", JSONObject(NativeInstallation.channelReply(NativeInstallation.inspectExisting(app))))
            .put("freshGenesis", ControlFamilyVerdict.freshGenesis(app, io, pin?.audit ?: reads.ordinary, pin != null))
    }

    private fun bridge(app: Context, out: PrintStream): JSONObject {
        val messenger = HostMessenger()
        val binding = FlutterPlugin.FlutterPluginBinding::class.java.constructors
            .single { it.parameterCount == 7 }
            .newInstance(app, null, messenger, null, null, null, null) as FlutterPlugin.FlutterPluginBinding
        val storage = AppFileStoragePlugin()
        val attestation = CommunityAttestationPlugin()
        storage.onAttachedToEngine(binding)
        attestation.onAttachedToEngine(binding)
        var calls = 0
        try {
            System.`in`.bufferedReader().useLines { lines ->
                lines.forEach { line ->
                    val call = JSONObject(line)
                    val reply = messenger.invoke(
                        call.getString("channel"), call.getString("method"), call.optJSONObject("args"))
                    calls++
                    out.println(reply)
                }
            }
        } finally {
            attestation.onDetachedFromEngine(binding)
            storage.onDetachedFromEngine(binding)
        }
        return JSONObject().put("calls", calls)
    }

    private class HostMessenger : BinaryMessenger {
        private val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
        private val methodCodec = StandardMethodCodec.INSTANCE

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler == null) handlers.remove(channel) else handlers[channel] = handler
        }

        override fun send(channel: String, message: ByteBuffer?) {
            error("Unexpected native message on $channel")
        }

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            val call = methodCodec.decodeMethodCall(checkNotNull(message).duplicate().apply { flip() })
            check(call.method == "completionProgress") { "Unexpected native callback: ${call.method}" }
            callback?.reply(methodCodec.encodeSuccessEnvelope(null).apply { flip() })
        }

        fun invoke(channel: String, method: String, args: JSONObject?): JSONObject {
            val handler = handlers[channel] ?: error("Unregistered host channel: $channel")
            val arguments = args?.keys()?.asSequence()?.associateWith { key ->
                val value = args.get(key)
                if ((method == "writePrivate" && key == "bytes") ||
                    (method == "transferQuarantineRecordKeys" && key == "keys")) {
                    val bytes = value as JSONArray
                    ByteArray(bytes.length()) { index -> bytes.getInt(index).toByte() }
                } else {
                    codec(value)
                }
            }
            val input = methodCodec.encodeMethodCall(MethodCall(method, arguments)).apply { flip() }
            val responses = LinkedBlockingQueue<ByteBuffer>()
            val missing = AtomicBoolean(false)
            handler.onMessage(input) { response ->
                if (response == null) missing.set(true) else responses.add(response.apply { flip() })
            }
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(20)
            while (System.nanoTime() < deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                if (missing.get()) return JSONObject().put("missing", true)
                val response = responses.poll(5, TimeUnit.MILLISECONDS) ?: continue
                return try {
                    JSONObject().put("result", JSONObject.wrap(methodCodec.decodeEnvelope(response)))
                } catch (error: FlutterException) {
                    JSONObject().put("error", error.code).put("details", JSONObject.wrap(error.details))
                }
            }
            error("Native reply timed out: $channel/$method")
        }
    }
}
