package com.fentanest.community_attestation;

import android.content.Context;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;

/** Test-only binding: the product constructor only stores its arguments. */
public class FakeBinding extends FlutterPlugin.FlutterPluginBinding {
    private final Context app;
    private final BinaryMessenger messenger;
    public FakeBinding(Context app, BinaryMessenger messenger) {
        super(null, null, messenger, null, null, null, null);
        this.app = app;
        this.messenger = messenger;
    }
    @Override public Context getApplicationContext() { return app; }
    @Override public BinaryMessenger getBinaryMessenger() { return messenger; }
}
