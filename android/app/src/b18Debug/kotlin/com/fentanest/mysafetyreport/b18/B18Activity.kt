package com.fentanest.mysafetyreport.b18

import android.util.Log
import com.fentanest.app_file_storage.B18StorageVariant
import com.fentanest.community_attestation.B18AttestationVariant
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class B18Activity : FlutterFragmentActivity() {
    private var syncStartRequests = 0

    override fun finish() {
        Log.i("SR_B18", "activity finish")
        super.finish()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        check(packageName == "com.fentanest.mysafetyreport.b18gate")
        super.configureFlutterEngine(flutterEngine)
        Log.i("SR_B18", "${B18StorageVariant.marker()} ${B18AttestationVariant.marker()}")

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "com.fentanest.mysafetyreport/b18_fixture")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "syncStartRequests" -> result.success(syncStartRequests)
                    else -> result.notImplemented()
                }
            }
        // The test application's Manifest has no services. Observe requests at
        // the Android boundary so the retry can run on an offline response.
        MethodChannel(messenger, "com.fentanest.mysafetyreport/permissions")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startSyncFgs" -> {
                        syncStartRequests++
                        result.success(true)
                    }
                    "stopSyncFgs", "updateSyncFgs" -> result.success(true)
                    else -> result.notImplemented()
                }
            }
    }
}
