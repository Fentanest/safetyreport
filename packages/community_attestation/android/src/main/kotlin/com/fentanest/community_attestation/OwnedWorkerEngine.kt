package com.fentanest.community_attestation

import android.content.Context
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger

/** Native-owned engine seam; tests inject a messenger, never a completion verdict. */
internal interface OwnedWorkerEngine {
    val messenger:BinaryMessenger
    fun start()
    fun destroy()
}
internal class FlutterOwnedWorkerEngine(context:Context):OwnedWorkerEngine {
    private val loader=FlutterInjector.instance().flutterLoader()
    private val engine:FlutterEngine
    init {loader.startInitialization(context);loader.ensureInitializationComplete(context,null);engine=FlutterEngine(context)}
    override val messenger get()=engine.dartExecutor.binaryMessenger
    override fun start(){engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(),"communityBackgroundMain"))}
    override fun destroy(){engine.destroy()}
}
