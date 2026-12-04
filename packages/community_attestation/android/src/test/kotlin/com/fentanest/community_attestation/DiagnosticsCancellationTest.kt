package com.fentanest.community_attestation

import android.content.Context
import android.os.Looper
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import com.fentanest.app_file_storage.TransferQuarantine
import io.flutter.plugin.common.*
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Actual attestation codec -> scheduler -> WorkManager DB, never a control ledger. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
class DiagnosticsCancellationTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private val manager get()=WorkManager.getInstance(app)
    private val prefs get()=app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
    private lateinit var plugin:CommunityAttestationPlugin
    private lateinit var messenger:Messenger
    private var controlGets=0
    @Before fun setup() {
        prefs.edit().clear().commit()
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
        val foreground = Any()
        TransferQuarantine.call(app, "transferFenceCommunity", null, foreground)
        TransferQuarantine.call(app, "transferEvidence", mapOf("sharedFiles" to emptyList<String>()), foreground)
        TransferQuarantine.call(app, "transferReleaseCommunityFence", mapOf("allowSharedWork" to true), foreground)
        CampaignControl.beforeGetForTest={controlGets++}
        messenger=Messenger();plugin=CommunityAttestationPlugin()
        val channel=MethodChannel(messenger,CommunityAttestationPlugin.CHANNEL).also {it.setMethodCallHandler(plugin)}
        for((name,value) in listOf("app" to app,"channel" to channel))CommunityAttestationPlugin::class.java.getDeclaredField(name).apply {isAccessible=true}.set(plugin,value)
    }
    @After fun cleanup(){CampaignControl.beforeGetForTest=null;assertEquals(0,controlGets)}
    private fun invoke(args:Any?=null):Any?=messenger.invoke("cancelDiagnostics",args)
    private fun liveDiagnostics()=manager.getWorkInfosByTag("community-task:community-diagnostics-v1").get().filter {!it.state.isFinished}
    private fun schedule(unique:String,task:String,periodic:Boolean=false) {
        CommunityBackgroundWorker.schedule(app,unique,task,if(periodic)TimeUnit.MINUTES.toMillis(15) else null,TimeUnit.HOURS.toMillis(1),"keep",false)
    }
    @Test fun exactTagCancellationRemovesDynamicAndFixedDiagnosticsButPreservesOtherTasksAndNearTags() {
        val last=System.currentTimeMillis();prefs.edit().putLong("diagnostics_last_engine",last).commit()
        assertFalse(CommunityBackgroundWorker.admitDiagnostics(app,last+1))
        schedule("community-diagnostics-periodic-v1","community-diagnostics-v1",true)
        schedule("community-diagnostics-v1","community-diagnostics-v1")
        schedule("community-diagnostics-retry-v2","community-diagnostics-v1")
        schedule("ordinary-upload","community-upload-wake-v3")
        schedule("ordinary-notification","personal-notification")
        val near=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).addTag("community-task:community-diagnostics-v10").setInitialDelay(1,TimeUnit.HOURS).build()
        manager.enqueueUniqueWork("community-diagnostics-next-v2:unrelated-name",ExistingWorkPolicy.KEEP,near).result.get()
        val retained=listOf("ordinary-upload","ordinary-notification","community-diagnostics-next-v2:unrelated-name").associateWith {manager.getWorkInfosForUniqueWork(it).get().single()}
        val diagnosticIds=liveDiagnostics().map {it.id}.toSet();assertEquals(4,diagnosticIds.size)
        val dynamic=manager.getWorkInfosForUniqueWork("community-diagnostics-next-v2:$last").get().single();assertTrue(dynamic.id in diagnosticIds)
        assertEquals(mapOf("cancelRequested" to true),invoke())
        assertEquals(0,liveDiagnostics().size)
        for(id in diagnosticIds)assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(id).get()!!.state)
        for((name,before) in retained){val after=manager.getWorkInfosForUniqueWork(name).get().single();assertEquals(before.id,after.id);assertEquals(before.state,after.state);assertEquals(before.nextScheduleTimeMillis,after.nextScheduleTimeMillis)}
        assertEquals(last,prefs.getLong("diagnostics_last_engine",0))
    }
    @Test fun emptyCancellationIsTypedIdempotentAndRejectsAnyCallerSelectedTagOrArguments() {
        assertEquals(mapOf("cancelRequested" to true),invoke())
        assertEquals(mapOf("cancelRequested" to true),invoke(emptyMap<String,Any?>()))
        schedule("kept-upload","community-upload-wake-v3")
        for(args in listOf(mapOf("tag" to "community-task:community-upload-wake-v3"),mapOf("prefix" to "community-"),true,"community-task:community-diagnostics-v1")) {
            val error=assertThrows(FlutterException::class.java){invoke(args)};assertEquals("attestation_input_invalid",error.code)
        }
        assertFalse(manager.getWorkInfosForUniqueWork("kept-upload").get().single().state.isFinished)
    }
    @Suppress("RestrictedApi")
    @Test fun cancellationDoesNotResetBudgetAndReadmissionKeepsDeadlineCoalescingAndLegacyRetirement() {
        val legacy=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java).setInitialDelay(1,TimeUnit.HOURS).build()
        manager.enqueueUniqueWork("community-diagnostics-retry-v1",ExistingWorkPolicy.KEEP,legacy).result.get()
        val now=System.currentTimeMillis();assertTrue(CommunityBackgroundWorker.admitDiagnostics(app,now))
        assertFalse(CommunityBackgroundWorker.admitDiagnostics(app,now+1000))
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(legacy.id).get()!!.state)
        assertTrue(prefs.getBoolean("diagnostics_retry_chain_retired_v2",false))
        val first=liveDiagnostics().single().id
        assertEquals(mapOf("cancelRequested" to true),invoke())
        assertEquals(0,liveDiagnostics().size);assertEquals(now,prefs.getLong("diagnostics_last_engine",0))
        assertTrue(prefs.getBoolean("diagnostics_retry_chain_retired_v2",false))
        assertFalse(CommunityBackgroundWorker.admitDiagnostics(app,now+5000))
        val replacement=liveDiagnostics().single();assertNotEquals(first,replacement.id)
        val spec=(manager as WorkManagerImpl).workDatabase.workSpecDao().getWorkSpec(replacement.id.toString())!!
        assertEquals(895000L,spec.initialDelay)
        assertEquals(NetworkType.CONNECTED,spec.constraints.requiredNetworkType)
        assertFalse(CommunityBackgroundWorker.admitDiagnostics(app,now+6000));assertEquals(replacement.id,liveDiagnostics().single().id)
        assertTrue(CommunityBackgroundWorker.admitDiagnostics(app,now+900000));assertEquals(now+900000,prefs.getLong("diagnostics_last_engine",0))
        assertEquals(WorkInfo.State.CANCELLED,manager.getWorkInfoById(legacy.id).get()!!.state)
    }
    @Test fun untaggedLegacyChainStaysInItsExistingExactUniqueCleanupPath() {
        repeat(2) {
            val legacy=OneTimeWorkRequest.Builder(LegacyCallbackWorker::class.java)
                .setInputData(Data.Builder().putString("task","community-diagnostics-v1").build())
                .setInitialDelay(1,TimeUnit.HOURS).build()
            manager.enqueueUniqueWork("community-diagnostics-retry-v1",ExistingWorkPolicy.APPEND_OR_REPLACE,legacy).result.get()
        }
        assertEquals(mapOf("cancelRequested" to true),invoke())
        assertEquals(2,manager.getWorkInfosForUniqueWork("community-diagnostics-retry-v1").get().count {!it.state.isFinished})
        assertFalse(prefs.getBoolean("diagnostics_retry_chain_retired_v2",false))
        assertNull(messenger.invoke("cancelWork",mapOf("unique" to "community-diagnostics-retry-v1")))
        assertEquals(0,manager.getWorkInfosForUniqueWork("community-diagnostics-retry-v1").get().count {!it.state.isFinished})
    }
    @Suppress("RestrictedApi")
    @Test fun failedWorkManagerCancellationIsAPlatformErrorAndNeverASuccessReply() {
        // Actual test-only WorkManager DB failure, not a mocked successful Operation.
        (manager as WorkManagerImpl).workDatabase.openHelper.writableDatabase.execSQL("DROP TABLE WorkSpec")
        val error=assertThrows(FlutterException::class.java){invoke()}
        assertEquals("attestation_unavailable",error.code)
    }
    private class Messenger:BinaryMessenger {
        private var handler:BinaryMessenger.BinaryMessageHandler?=null
        override fun send(channel:String,message:ByteBuffer?){throw AssertionError("outbound message")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?){throw AssertionError("outbound message")}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){check(channel==CommunityAttestationPlugin.CHANNEL);this.handler=handler}
        fun invoke(method:String,args:Any?):Any? {
            val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip()
            val replies=LinkedBlockingQueue<ByteBuffer>()
            handler!!.onMessage(input){reply ->reply!!.flip();replies.add(reply)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline){shadowOf(Looper.getMainLooper()).idle();replies.poll(5,TimeUnit.MILLISECONDS)?.let {return StandardMethodCodec.INSTANCE.decodeEnvelope(it)}}
            throw AssertionError("attestation cancellation reply timed out")
        }
    }
}
