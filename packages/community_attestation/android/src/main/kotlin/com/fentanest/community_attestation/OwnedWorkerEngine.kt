package com.fentanest.community_attestation

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger
import java.nio.ByteBuffer

/** Native-owned engine seam; tests inject a messenger, never a completion verdict. */
internal interface OwnedWorkerEngine {
    val messenger:BinaryMessenger
    fun start()
    fun beginInputs()
    fun sealInputs(onlyUnused: Boolean, drained: () -> Unit): Boolean
    fun onEngineLoss(action: () -> Unit)
    fun destroy()
}
internal class FlutterOwnedWorkerEngine(context:Context):OwnedWorkerEngine {
    private val loader=FlutterInjector.instance().flutterLoader()
    private val inputs = WorkerInputGate()
    private val engine:FlutterEngine
    init {
        loader.startInitialization(context)
        loader.ensureInitializationComplete(context,null)
        engine=FlutterEngine(context, loader, inputs)
    }
    override val messenger get()=engine.dartExecutor.binaryMessenger
    override fun start(){engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(),"communityBackgroundMain"))}
    override fun beginInputs() = inputs.begin()
    override fun sealInputs(onlyUnused: Boolean, drained: () -> Unit) = inputs.seal(onlyUnused, drained)
    override fun onEngineLoss(action: () -> Unit) {
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() = Unit
            override fun onEngineWillDestroy() = action()
        })
    }
    override fun destroy(){engine.destroy()}
}

/** Original engine ingress. Stop new platform requests before draining accepted replies, including
 * Flutter-managed prefs and secure-storage calls. Dart can enter the product only after begin. */
internal class WorkerInputGate : FlutterJNI() {
    private val lock = Any()
    private val main = Handler(Looper.getMainLooper())
    private val pending = mutableSetOf<Int>()
    private var began = false
    private var acceptedBodyInput = false
    private var sealed = false
    private var drained: (() -> Unit)? = null

    fun begin() = synchronized(lock) {
        check(!sealed && !began)
        began = true
    }

    fun seal(onlyUnused: Boolean, onDrained: () -> Unit): Boolean {
        synchronized(lock) {
            if (sealed || (onlyUnused && acceptedBodyInput)) return false
            sealed = true
            drained = onDrained
        }
        wakeIfDrained()
        return true
    }

    private fun wakeIfDrained() {
        val wake = synchronized(lock) {
            if (pending.isEmpty()) drained.also { drained = null } else null
        }
        if (wake != null) main.post(wake)
    }

    override fun handlePlatformMessage(channel: String, message: ByteBuffer?, replyId: Int, messageData: Long) {
        val admitted = synchronized(lock) {
            (!sealed && (began || channel == CommunityBackgroundWorker.CONTROL || channel == "flutter/isolate"))
                .also {
                    if (it) {
                        if (channel != "flutter/isolate") pending.add(replyId)
                        if (began && channel != CommunityBackgroundWorker.CONTROL && channel != "flutter/isolate") {
                            acceptedBodyInput = true
                        }
                    }
                }
        }
        if (admitted) {
            super.handlePlatformMessage(channel, message, replyId, messageData)
        } else {
            super.invokePlatformMessageEmptyResponseCallback(replyId)
            cleanupMessageData(messageData)
        }
    }

    override fun invokePlatformMessageEmptyResponseCallback(replyId: Int) {
        super.invokePlatformMessageEmptyResponseCallback(replyId)
        answered(replyId)
    }

    override fun invokePlatformMessageResponseCallback(replyId: Int, message: ByteBuffer, position: Int) {
        super.invokePlatformMessageResponseCallback(replyId, message, position)
        answered(replyId)
    }

    private fun answered(replyId: Int) {
        synchronized(lock) { pending.remove(replyId) }
        wakeIfDrained()
    }
}
