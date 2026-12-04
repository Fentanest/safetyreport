package com.fentanest.mysafetyreport.b18

import android.util.Log
import com.fentanest.app_file_storage.B18StorageVariant
import com.fentanest.community_attestation.B18AttestationVariant
import com.fentanest.mysafetyreport.AppExitActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class B18Activity : AppExitActivity() {
    private var syncStartRequests = 0

    override fun finish() {
        Log.i("SR_B18", "activity finish")
        super.finish()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        check(packageName == "com.fentanest.mysafetyreport.b18gate")
        val harness = B18Harness(applicationContext)
        super.configureFlutterEngine(flutterEngine)
        Log.i("SR_B18", "${B18StorageVariant.marker()} ${B18AttestationVariant.marker()}")

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val secure = B18SecureFixture(applicationContext).also { it.register(messenger) }
        MethodChannel(messenger, "com.fentanest.mysafetyreport/b18_fixture")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "syncStartRequests" -> result.success(syncStartRequests)
                        "stageTwoStatus" -> result.success(harness.status())
                        "stageTwoPrepare" -> {
                            harness.prepare(requireNotNull(call.argument<String>("caseId")))
                            result.success(null)
                        }
                        "stageTwoArm" -> {
                            harness.arm()
                            result.success(null)
                        }
                        "stageTwoGenesisPermit" -> result.success(B18StorageVariant.genesisPermitted(applicationContext))
                        "stageThreeCorrupt" -> {
                            harness.corruptAndArm(secure)
                            result.success(null)
                        }
                        "stageThreeCompletedTransfer" -> result.success(B18StorageVariant.completedTransferId(applicationContext))
                        else -> result.notImplemented()
                    }
                } catch (failure: Exception) {
                    Log.e("SR_B18", "B18 fixture ${call.method} failed", failure)
                    result.error("b18_fixture_failure", failure.message, null)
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
