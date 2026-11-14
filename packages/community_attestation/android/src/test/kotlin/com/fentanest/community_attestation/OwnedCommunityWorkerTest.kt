package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import androidx.work.*
import androidx.work.testing.TestListenableWorkerBuilder
import io.flutter.plugin.common.*
import org.json.JSONObject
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

/** Real Worker routing/serial/identity/ACK ordering with an injected engine transport, not a fabricated Worker result. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class OwnedCommunityWorkerTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var created:Engine
    private var opens=0
    @Before fun setup() {
        db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        CommunityBackgroundWorker.engineFactoryForTest={context ->Engine(context).also {created=it}}
    }
    @After fun cleanup() {
        CommunityBackgroundWorker.engineFactoryForTest=null
        if(::created.isInitialized) {
            created.control.detach();created.session.serial.shutdownNow();CampaignControl.runningWorkers.remove(created.session.engineId)
        }
        db.close()
    }
    private fun start():Pair<CommunityBackgroundWorker,com.google.common.util.concurrent.ListenableFuture<ListenableWorker.Result>> {
        val worker=TestListenableWorkerBuilder.from(app,CommunityBackgroundWorker::class.java).setInputData(Data.Builder().putString("task","community-upload-wake-v3").build()).build()
        val result=worker.startWork();shadowOf(Looper.getMainLooper()).idle()
        assertTrue(::created.isInitialized);assertTrue(created.started)
        return worker to result
    }
    private fun completion(ready:Map<String,Any?>,id:String=uuid(),revision:Long=0L,control:String="unused"):Map<String,Any?> {
        val session=ready["completionSession"] as Map<*,*>
        return mapOf("outcome" to "not_eligible","completion" to mapOf("sessionId" to session["sessionId"],"engineId" to session["engineId"],"runId" to session["runId"],"completionId" to id,"ownerRevision" to revision,"control" to control))
    }
    @Test fun neverAttachedWorkerReadyAndFinishUseOneNativeSessionWithZeroControlGet() {
        val (worker,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val descriptor=ready["completionSession"] as Map<*,*>
        assertEquals(worker.id.toString(),descriptor["runId"]);assertEquals("worker",descriptor["kind"]);assertNull(ready["controlBinding"])
        assertSame(created.session,created.control.completionSession);assertEquals(0,opens);assertEquals(0,ledger.v2Count("request_stream"))
        val reply=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready))
        assertEquals("unused",reply["control"]);assertTrue(result.get(10,TimeUnit.SECONDS) is ListenableWorker.Result.Success)
        assertEquals(1,created.destroyed);assertTrue(created.messenger.lastReplyPrecededDestroy);assertEquals(0,opens)
    }
    @Test fun legacyFinishAndStoppedWorkerNeverDestroyUntilOriginalUnusedCompletionArrives() {
        val (worker,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        try {created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",mapOf("outcome" to "executed","resourcesEnded" to true));fail()}catch(e:FlutterException){assertEquals("CompletionRequired",e.code);assertNull((e.details as Map<*,*>)["accepted"])}
        assertFalse(result.isDone);assertEquals(0,created.destroyed)
        worker.onStopped();shadowOf(Looper.getMainLooper()).idle();assertEquals(0,created.destroyed)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready))
        assertEquals(1,created.destroyed);result.cancel(true)
    }
    @Test fun injectedWorkerIdentityMatchesControlStatusAndOnlyCachedClosedCompletionCanFinish() {
        val (_,result)=start();val ready=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        val status=created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","status",mapOf("protocol" to 2))
        assertEquals(ready["completionSession"],status["completionSession"])
        val observed=created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"ready",null)
        assertNotNull(observed["controlBinding"]);val getCount=opens
        val binding=observed["controlBinding"] as Map<*,*>;val id=uuid();val revision=5L
        val notice=mapOf("protocol" to 2,"ledgerEpoch" to binding["ledgerEpoch"],"processEpoch" to binding["processEpoch"],"rootId" to binding["rootId"],"generation" to binding["generation"],
            "producer" to "dartRoot","producerCapability" to binding["producerCapability"],"sessionId" to created.session.sessionId,"completionId" to id,"ownerRevision" to revision)
        val ack=created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","finishOwnedScope",notice)
        assertEquals("OwnedScopeClosed",ack["disposition"]);assertEquals(getCount,opens);assertEquals(0,ledger.v2Count("request_stream"))
        assertEquals(ack,created.messenger.invoke("com.fentanest.mysafetyreport/campaign_control_v2","finishOwnedScope",notice))
        assertEquals(getCount,opens)
        created.messenger.invoke(CommunityBackgroundWorker.CONTROL,"finish",completion(ready,id,revision,"closed"))
        assertTrue(result.get(10,TimeUnit.SECONDS) is ListenableWorker.Result.Success);assertEquals(1,created.destroyed)
    }
    private inner class Engine(context:Context):OwnedWorkerEngine {
        override val messenger=Messenger()
        val session=CampaignControl.completionContext.get() ?: throw AssertionError("worker identity was not injected")
        val control=CampaignControlChannel(context,messenger).also {it.ledgerForTest={opens++;ledger}}
        var started=false;var destroyed=0
        override fun start(){started=true}
        override fun destroy(){messenger.lastReplyPrecededDestroy=messenger.replied;destroyed++;control.detach()}
    }
    private class Messenger:BinaryMessenger {
        val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        var replied=false;var lastReplyPrecededDestroy=false
        override fun send(channel:String,message:ByteBuffer?){fail()}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?){fail()}
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        @Suppress("UNCHECKED_CAST") fun invoke(channel:String,method:String,args:Map<String,Any?>?):Map<String,Any?> {
            val input=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,args));input.flip();val responses=LinkedBlockingQueue<ByteBuffer>();replied=false
            handlers.getValue(channel).onMessage(input) {reply ->reply!!.flip();replied=true;responses.add(reply)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline) {shadowOf(Looper.getMainLooper()).idle();responses.poll(5,TimeUnit.MILLISECONDS)?.let {return StandardMethodCodec.INSTANCE.decodeEnvelope(it) as Map<String,Any?>}}
            throw AssertionError("native Worker reply timed out")
        }
    }
}
