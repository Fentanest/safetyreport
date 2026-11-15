package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignOriginalPermitCleanupTest {
    private lateinit var db:SQLiteDatabase;private lateinit var ledger:CampaignLedger;private lateinit var root:CampaignAttachment
    private val database=uuid();private val consumer=uuid();private var now=1000000L
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{now},{now});root=ledger.v2.attach(uuid());val boot=call("beginBootstrap");call("bootstrapDbVerified","capability" to boot.text("capability"),"dbUuid" to database)}
    @After fun close(){root.completionSession.serial.shutdownNow();db.close()}
    private fun rpc(method:String,args:JSONObject)=ledger.v2.call(root,method,args)
    private fun prepare(method:String,payload:JSONObject,owner:String=consumer):JSONObject {
        val status=rpc("status",obj("protocol" to 2));val lane=controlV2Lane(method)
        val ticket=rpc("issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to root.rootId,"lane" to lane,
            "producer" to "dartRoot","producerCapability" to root.capabilities.getValue("dartRoot"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to owner)).getJSONObject("ticket")
        return rpc("stageRequest",obj("ticket" to ticket,"expectedNext" to status.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to obj("businessMethod" to method,"payload" to payload))).getJSONObject("handle")
    }
    private fun execute(handle:JSONObject)=rpc("executeRequest",obj("handle" to handle)).getJSONObject("reply").getJSONObject("result")
    private fun ack(handle:JSONObject){rpc("consumeRequest",obj("handle" to handle,"consumption" to "observed"));rpc("ackRequest",obj("handle" to handle))}
    private fun call(method:String,vararg fields:Pair<String,Any?>):JSONObject {val h=prepare(method,obj(*fields));val result=execute(h);ack(h);return result}
    private fun row(id:String)=ledger.v2Read("permit",id)
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    private fun rejected(method:String,payload:JSONObject,code:String,owner:String=consumer) {val h=prepare(method,payload,owner);error(code){execute(h)};rpc("cancelUnaccepted",obj("handle" to h));ack(h)}
    private fun business():Pair<String,String> {val parent=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");call("enterUnit","handle" to parent);return parent to call("beginWrite","handle" to parent,"dbUuid" to database).text("permitId")}
    private fun protection():Pair<JSONObject,String> {val stop=call("acquireStop","ownerId" to "protection","ttlMs" to 1000L);return stop to call("beginProtected","barrierId" to stop.text("barrierId"),"ownerId" to "protection","generation" to stop.number("generation"),"dbUuid" to database,"kind" to "community_prepare").text("permitId")}
    @Test fun businessGrantedStopThenOriginalAbandonConfirmsAndOnlyItsAckCollects() {
        val (_,permit)=business();assertNotEquals(true,row(permit)!!.opt("originalCloseConfirmed"))
        call("acquireStop","ownerId" to "stop","ttlMs" to 1000L)
        assertNotNull("stop ACK is not original permit cleanup",row(permit));assertEquals("Closed",row(permit)!!.text("state"));assertFalse(row(permit)!!.flag("originalCloseConfirmed"))
        val h=prepare("abandonWrite",obj("permitId" to permit));assertEquals("Closed",execute(h).text("code"))
        assertTrue(row(permit)!!.flag("originalCloseConfirmed"));ledger.v2Transaction {ledger.v2Collect()};assertNotNull(row(permit))
        ack(h);assertNull(row(permit));assertEquals("AlreadyAcked",rpc("ackRequest",obj("handle" to h)).text("disposition"))
    }
    @Test fun protectedGrantedOriginalSuppressionCanCloseWithoutNativeEntry() {
        val (_,permit)=protection();assertEquals("Granted",row(permit)!!.text("state"))
        val h=prepare("closeProtected",obj("permitId" to permit));assertEquals("Closed",execute(h).text("code"))
        assertTrue(row(permit)!!.flag("originalCloseConfirmed"));assertFalse(row(permit)!!.flag("entered"));ack(h);assertNull(row(permit))
    }
    @Test fun protectedExpiryKeepsAutoClosedUntilOriginalSuppressedSourceClose() {
        val (_,permit)=protection();now+=2000;rpc("status",obj("protocol" to 2));ledger.v2Transaction {ledger.v2Collect()}
        assertNotNull("expiry does not confirm original cleanup",row(permit));assertEquals("Closed",row(permit)!!.text("state"));assertFalse(row(permit)!!.flag("originalCloseConfirmed"))
        assertEquals("Closed",call("closeProtected","permitId" to permit).text("code"));assertNull(row(permit))
    }
    @Test fun enterWriteDeniedAutoCloseIsNotOriginalConfirmation() {
        val (_,permit)=business()
        // Defensive-path fixture: a Held barrier WITHOUT the revoke that public
        // stop entrypoints always pair with barrier creation. No public call sequence
        // leaves a Granted permit under stop; if one ever does (future flow, crash
        // interleave), the :468 denial must still not confirm the original cleanup.
        val barrierId=uuid()
        ledger.v2Transaction {
            val c=ledger.v2Read("control","1")!!;val gen=c.number("barrierGeneration")+1;c.put("barrierGeneration",gen)
            ledger.v2Write("control","1",c)
            ledger.v2Write("barrier",barrierId,obj("id" to barrierId,"engineId" to root.engineId,"processEpoch" to ledger.processEpoch,
                "ownerId" to "stop","generation" to gen,"state" to "Held","deadlineElapsedMs" to Long.MAX_VALUE,"origin" to "ordinary_owner","actualReleaseConfirmed" to false))
        }
        assertEquals("Granted",row(permit)!!.text("state"))
        val denied=prepare("enterWrite",obj("permitId" to permit))
        assertEquals("Closed",execute(denied).text("code"))
        assertEquals("Closed",row(permit)!!.text("state"))
        assertFalse(row(permit)!!.flag("originalCloseConfirmed"))
        assertFalse(row(permit)!!.optBoolean("entered"))
        ledger.v2Transaction {ledger.v2Collect()};assertNotNull("unconfirmed auto-close must survive GC",row(permit))
        ack(denied)
        val h=prepare("abandonWrite",obj("permitId" to permit));assertEquals("Closed",execute(h).text("code"))
        assertTrue(row(permit)!!.flag("originalCloseConfirmed"));ack(h);assertNull(row(permit))
    }
    @Test fun autoClosedNeverEnteredCannotBeConfirmedAsActualSqlEndOrByWrongConsumer() {
        val (_,permit)=business();call("revoke","handle" to ledger.v2Read("permit",permit)!!.text("holderHandle"))
        assertNotNull(row(permit))
        rejected("actualTxnEnd",obj("permitId" to permit),"InvalidTransition")
        rejected("abandonWrite",obj("permitId" to permit),"IntentOwnerMismatch",uuid())
        rejected("closeProtected",obj("permitId" to permit),"Invalid")
        assertFalse(row(permit)!!.flag("originalCloseConfirmed"));assertEquals("Closed",call("abandonWrite","permitId" to permit).text("code"));assertNull(row(permit))
    }
    @Test fun actualInUseSqlEndAndProtectedEndKeepCorrectKindsAndReplyLoss() {
        val (parent,permit)=business();call("enterWrite","permitId" to permit)
        SQLiteDatabase.create(null).use {business ->
            business.execSQL("CREATE TABLE actual_sql(value INTEGER)");business.beginTransaction()
            try {
                business.execSQL("INSERT INTO actual_sql VALUES(1)")
                rejected("abandonWrite",obj("permitId" to permit),"InvalidTransition")
                rejected("closeProtected",obj("permitId" to permit),"Invalid")
                assertEquals("InUse",row(permit)!!.text("state"));assertFalse(row(permit)!!.flag("originalCloseConfirmed"));business.setTransactionSuccessful()
            }finally {business.endTransaction()}
            val h=prepare("actualTxnEnd",obj("permitId" to permit));val result=execute(h)
            assertEquals("Closed",result.text("code"));assertTrue(row(permit)!!.flag("originalCloseConfirmed"));assertTrue(row(permit)!!.flag("entered"))
            val replay=execute(h);assertEquals("Closed",replay.text("code"));assertFalse(replay.flag("grant"));assertTrue(replay.flag("replayed"));assertNotNull(row(permit));ack(h);assertNull(row(permit))
            business.rawQuery("SELECT count(*) FROM actual_sql",null).use {it.moveToFirst();assertEquals(1L,it.getLong(0))}
        }
        call("end","handle" to parent)
        val (_,protected)=protection();call("enterProtected","permitId" to protected)
        rejected("actualTxnEnd",obj("permitId" to protected),"Invalid");rejected("abandonWrite",obj("permitId" to protected),"Invalid")
        assertEquals("Closed",call("closeProtected","permitId" to protected).text("code"));assertNull(row(protected))
    }
    @Test fun originalCloseRollbackLeavesUnconfirmedRowAndExactIntentCanRetry() {
        val (_,permit)=protection();now+=2000;rpc("status",obj("protocol" to 2))
        val h=prepare("closeProtected",obj("permitId" to permit));val before=row(permit)!!.toString()
        ledger.v2.beforeReceiptForTest={throw ControlError("StorageWait")}
        error("StorageWait"){execute(h)};assertEquals(before,row(permit)!!.toString());ledger.v2.beforeReceiptForTest=null
        assertEquals("Closed",execute(h).text("code"));assertTrue(row(permit)!!.flag("originalCloseConfirmed"));assertNotNull(row(permit));ack(h);assertNull(row(permit))
    }
    @Test fun anotherSessionProducerConsumerAndEpochCannotConfirmTheOriginalPermit() {
        val (_,permit)=business();call("acquireStop","ownerId" to "stop","ttlMs" to 1000L)
        val h=prepare("abandonWrite",obj("permitId" to permit));val other=ledger.v2.attach(uuid())
        try {
            error("Foreign"){ledger.v2.call(other,"executeRequest",obj("handle" to h))}
            error("IntentOwnerMismatch"){ledger.v2.call(root,"executeRequest",obj("handle" to h),"nativeDispatcher")}
            error("IntentOwnerMismatch"){execute(JSONObject(h.toString()).put("consumerOwner",uuid()))}
            error("Stale"){execute(JSONObject(h.toString()).put("processEpoch",uuid()))}
            assertFalse(row(permit)!!.flag("originalCloseConfirmed"));assertEquals("Closed",execute(h).text("code"));ack(h);assertNull(row(permit))
        }finally {other.completionSession.serial.shutdownNow()}
    }
    @Test fun historicalAbsentConfirmationOrEntryFactsAreNotPromotedToConfirmed() {
        val (_,permit)=business();call("revoke","handle" to row(permit)!!.text("holderHandle"))
        val body=row(permit)!!;body.remove("originalCloseConfirmed");body.remove("entered")
        ledger.v2Transaction {ledger.v2Write("permit",permit,body);ledger.v2Collect()}
        assertNotNull(row(permit));rejected("abandonWrite",obj("permitId" to permit),"UnknownDisposition")
        assertNotNull(row(permit));assertFalse(row(permit)!!.has("originalCloseConfirmed"))
    }
}
