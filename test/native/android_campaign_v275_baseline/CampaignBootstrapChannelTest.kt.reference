package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignBootstrapChannelTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var file:File
    private lateinit var ledger:CampaignLedger
    private val engine=uuid()
    private val database=uuid()
    private val trace=mutableListOf<String>()
    private var callbacks=0
    private lateinit var channel:CampaignBootstrapChannel
    @Before fun setup() {
        file=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"bootstrap-channel-${uuid()}.db")
        db=SQLiteDatabase.openOrCreateDatabase(file,null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        channel=CampaignBootstrapChannel(ledger,engine,"run") {ready->callbacks++;trace.add("destroy:ready=$ready");trace.add("worker:retry")}
    }
    @After fun cleanup(){db.close();file.delete()}
    private inner class Reply:MethodChannel.Result {
        var value:Any?=null;var code:String?=null
        override fun success(result:Any?){value=result;trace.add("reply:success")}
        override fun error(errorCode:String,errorMessage:String?,errorDetails:Any?){code=errorCode;trace.add("reply:$errorCode")}
        override fun notImplemented(){code="Unsupported"}
    }
    private fun begin():String=ledger.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),engine).text("capability")
    private fun verified(cap:String) {
        val s=ledger.observe(engine)
        ledger.call("bootstrapDbVerified",obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),"capability" to cap,"dbUuid" to database),engine)
    }
    @Test fun oneReadyVerifiedFinishCompletesWithoutSecondReadyOrDriver() {
        val ready=Reply();channel.onMethodCall(MethodCall("ready",null),ready)
        assertEquals(true,(ready.value as Map<*,*>)["campaignBootstrap"])
        verified(begin());val finish=Reply();channel.onMethodCall(MethodCall("finish",mapOf("resourcesEnded" to true)),finish)
        assertNull(finish.code);assertEquals(1,callbacks)
        assertEquals(listOf("reply:success","reply:success","destroy:ready=true","worker:retry"),trace)
        assertEquals(0,db.rawQuery("SELECT count(*) FROM participant",null).use {it.moveToFirst();it.getInt(0)})
        channel.onMethodCall(MethodCall("finish",mapOf("resourcesEnded" to true)),Reply());assertEquals(1,callbacks)
    }
    @Test fun incompleteResourceCannotBeDestroyedAndReadyTimeoutCanFinish() {
        val cap=begin();val rejected=Reply();channel.onMethodCall(MethodCall("finish",mapOf("resourcesEnded" to false)),rejected)
        assertEquals("Invalid",rejected.code);assertEquals(0,callbacks);assertFalse(channel.timeoutAfterVerifiedBootstrap())
        verified(cap);assertTrue(channel.timeoutAfterVerifiedBootstrap());assertEquals(1,callbacks)
        assertTrue(channel.timeoutAfterVerifiedBootstrap());assertEquals(1,callbacks)
    }
    @Test fun actualFailedBootstrapReleasesOnlyItsCapabilityAndRetriesWithoutReady() {
        val old=begin();val reply=Reply();channel.onMethodCall(MethodCall("finish",mapOf("resourcesEnded" to true)),reply)
        assertEquals("StorageWait",reply.code);assertEquals(1,callbacks)
        assertEquals("Recovering",ledger.observe(engine).text("health"))
        val next=begin();assertNotEquals(old,next)
    }
    @Test fun lateActualFinishDestroysEngineEvenAfterWmFutureAlreadyRetried() {
        var destroys=0;var futures=0
        val completion=CampaignWorkerCompletion {destroys++}
        val late=CampaignBootstrapChannel(ledger,engine,"run") {completion.finish(true){futures++}}
        val cap=begin()
        assertFalse(late.timeoutAfterVerifiedBootstrap())
        completion.finish(false){futures++}
        assertEquals(1,futures);assertEquals(0,destroys)
        verified(cap)
        late.onMethodCall(MethodCall("finish",mapOf("resourcesEnded" to true)),Reply())
        assertEquals(1,futures);assertEquals(1,destroys)
        completion.finish(true){futures++};assertEquals(1,futures);assertEquals(1,destroys)
    }

}
