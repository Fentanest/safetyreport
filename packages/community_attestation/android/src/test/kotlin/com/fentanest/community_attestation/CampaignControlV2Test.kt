package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.plugin.common.MethodCall
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignControlV2Test {
    private lateinit var file:File
    private lateinit var db:SQLiteDatabase
    private lateinit var l:CampaignLedger
    private lateinit var a:CampaignAttachment
    private val database=uuid()
    @Before fun setup() {
        file=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"v2-${uuid()}.db")
        db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{1000L},{1000000L});a=l.v2.attach(uuid())
    }
    @After fun cleanup(){db.close();file.delete()}
    private fun rpc(m:String,args:JSONObject)=l.v2.call(a,m,args)
    private fun status()=rpc("status",obj("protocol" to 2))
    private fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getInt(0)}
    private fun ticket(lane:String="work",caller:String="dartRoot"):JSONObject {
        val s=l.v2.call(a,"status",obj("protocol" to 2),caller)
        return l.v2.call(a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to l.processEpoch,
            "rootId" to a.rootId,"producer" to caller,"producerCapability" to a.capabilities.getValue(caller),"intentOrdinal" to s.getJSONObject("nextIntentOrdinal").number(lane),
            "intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to lane),caller).getJSONObject("ticket")
    }
    private fun stage(t:JSONObject,m:String,p:JSONObject=JSONObject(),seq:Long=status().getJSONObject("lanes").getJSONObject(t.text("lane")).number("nextSeq"),caller:String="dartRoot")=
        l.v2.call(a,"stageRequest",obj("ticket" to t,"expectedNext" to seq,"command" to obj("businessMethod" to m,"payload" to p)),caller)
    private fun consumeAck(h:JSONObject,caller:String="dartRoot") {
        assertEquals("Consumed",l.v2.call(a,"consumeRequest",obj("handle" to h,"consumption" to "metadata_registered"),caller).text("disposition"))
        assertEquals("Acked",l.v2.call(a,"ackRequest",obj("handle" to h),caller).text("disposition"))
    }
    private fun command(m:String,p:JSONObject=JSONObject()):JSONObject {
        val h=stage(ticket(controlV2Lane(m)),m,p).getJSONObject("handle")
        val r=rpc("executeRequest",obj("handle" to h)).getJSONObject("reply").getJSONObject("result")
        consumeAck(h);return r
    }
    private fun bind(){l.v2RecoveryRegistered=true;val b=command("beginBootstrap");command("bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))}
    private fun rejected(code:String,body:()->Unit) {try {body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    @Test fun firstVerticalLostStageReplyExecuteReplyAndAckNeverExecuteTwice() {
        bind();val before=status().number("evaluationReqSeq");val t=ticket();val h=stage(t,"requestEvaluation",obj("dbUuid" to database)).getJSONObject("handle")
        assertEquals(canonical(h),canonical(rpc("resolveRequest",obj("ticket" to t,"expectedNext" to h.number("seq"))).getJSONObject("handle")))
        val first=rpc("executeRequest",obj("handle" to h));assertFalse(first.getJSONObject("reply").getJSONObject("result").flag("replayed"))
        val replay=rpc("executeRequest",obj("handle" to h));assertTrue(replay.getJSONObject("reply").getJSONObject("result").flag("replayed"))
        assertEquals(before+1,status().number("evaluationReqSeq"));assertEquals(1,count("operation_receipt"));assertEquals(0,count("evaluation_event"))
        rejected("InvalidTransition"){rpc("ackRequest",obj("handle" to h))}
        consumeAck(h);assertEquals(0,count("operation_receipt"));assertEquals("AlreadyAcked",rpc("ackRequest",obj("handle" to h)).text("disposition"))
        rejected("Retired"){rpc("executeRequest",obj("handle" to h))};assertEquals("RetiredMine",stage(t,"requestEvaluation",obj("dbUuid" to database),h.number("seq")).text("disposition"))
        assertEquals(before+1,status().number("evaluationReqSeq"))
    }
    @Test fun nativeSequenceIsIndependentOfFirstDartOrdinalAndObservationRace() {
        bind();val t=ticket();val observed=status().getJSONObject("lanes").getJSONObject("work").number("nextSeq")
        val nt=ticket(caller="nativeDispatcher");val nh=stage(nt,"requestEvaluation",obj("dbUuid" to database),observed,"nativeDispatcher").getJSONObject("handle")
        l.v2.call(a,"executeRequest",obj("handle" to nh),"nativeDispatcher");consumeAck(nh,"nativeDispatcher")
        val lost=stage(t,"requestEvaluation",obj("dbUuid" to database),observed)
        assertEquals("NotPreparedThisIntent",lost.text("disposition"));assertEquals("unassigned",lost.text("intentState"))
        val h=stage(t,"requestEvaluation",obj("dbUuid" to database)).getJSONObject("handle")
        assertEquals(observed+1,h.number("seq"));assertEquals(t.number("intentOrdinal"),h.number("intentOrdinal"))
    }
    @Test fun nonceConflictAndCrossLaneConsumeAreRejected() {
        bind();val t=ticket();val h=stage(t,"requestEvaluation",obj("dbUuid" to database)).getJSONObject("handle")
        rejected("IntentOwnerMismatch"){rpc("issueIntentTicket",JSONObject(t.toString()).apply {remove("intentTicket");put("intentNonce",uuid())})}
        rpc("executeRequest",obj("handle" to h))
        rejected("IntentOwnerMismatch"){rpc("consumeRequest",obj("handle" to JSONObject(h.toString()).put("lane","settle"),"consumption" to "observed"))}
        assertEquals(1,count("operation_receipt"));assertEquals(6,count("request_producer"));assertEquals(3,count("request_stream"))
    }
    @Test fun invalidInputCannotInitializeLedgerAndRealMethodChannelCompletesSqliteRoundtrip() {
        val messenger=Messenger();val channel=CampaignControlChannel(RuntimeEnvironment.getApplication(),messenger)
        var opens=0;channel.ledgerForTest={opens++;l}
        try {
            assertEquals("Invalid",messenger.invokeError("status",mapOf("protocol" to 1)))
            assertEquals(0,opens)
            val s=messenger.invoke("status",mapOf("protocol" to 2))
            assertTrue(controlV2Matches(controlV2Schemas.getJSONObject("args_status"),obj("protocol" to 2)))
            assertEquals(4,count("request_stream"));assertEquals("Recovering",s["code"])
            val issue=mutableMapOf<String,Any?>("protocol" to 2,"ledgerEpoch" to s["ledgerEpoch"],"processEpoch" to s["processEpoch"],"rootId" to s["rootId"],
                "producer" to "dartRoot","producerCapability" to s["producerCapability"],"intentOrdinal" to 1L,"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work")
            val t=messenger.invoke("issueIntentTicket",issue)["ticket"]
            val staged=messenger.invoke("stageRequest",mapOf("ticket" to t,"expectedNext" to 1L,"command" to mapOf("businessMethod" to "beginBootstrap","payload" to emptyMap<String,Any>())))
            val h=staged["handle"]
            val r=messenger.invoke("executeRequest",mapOf("handle" to h));assertEquals("AcceptedMine",r["disposition"])
            assertEquals(1,count("operation_receipt"));messenger.invoke("consumeRequest",mapOf("handle" to h,"consumption" to "bootstrap_owned"))
            messenger.invoke("ackRequest",mapOf("handle" to h));assertEquals(0,count("operation_receipt"))
        }finally {channel.detach()}
    }
    @Test fun terminalResourceGcWaitsForAckAndNeverCollectsRunningResources() {
        bind()
        val driver=command("enterOrCoalesceDriver",obj("dbUuid" to database)).text("handle")
        assertTrue(command("enterUnit",obj("handle" to driver)).flag("grant"))
        val child=command("reserveUnit",obj("dbUuid" to database,"parentHandle" to driver,"unit" to "U-R","covered" to true,"outcomeRequired" to false)).text("handle")
        command("enterUnit",obj("handle" to child))
        val permit=command("beginWrite",obj("handle" to child,"dbUuid" to database)).text("permitId")
        command("enterWrite",obj("permitId" to permit));assertEquals(2,count("participant"));assertEquals(1,count("permit"))
        val close=stage(ticket("settle"),"actualTxnEnd",obj("permitId" to permit)).getJSONObject("handle")
        rpc("executeRequest",obj("handle" to close));assertEquals(1,count("permit"))
        consumeAck(close);assertEquals(0,count("permit"));assertEquals(2,count("participant"))
        command("end",obj("handle" to child));assertEquals(1,count("participant"))
        command("finishDriverWithoutPlan",obj("handle" to driver,"resourcesEnded" to true,"outcome" to "yield"))
        assertEquals(0,count("participant"));assertEquals(0,count("operation_receipt"));assertEquals(0,count("evaluation_event"))
        assertEquals(0,count("intent"));assertEquals(0,count("delivery")) // settle writes demand, never indirectly allocates
    }
    @Test fun confirmedRollbackPreservesPreparedHeadAndCursorThenSameHandleExecutesOnce() {
        bind();val before=status().number("evaluationReqSeq")
        val h=stage(ticket(),"requestEvaluation",obj("dbUuid" to database)).getJSONObject("handle")
        val through=status().getJSONObject("lanes").getJSONObject("work").number("acceptedThrough")
        l.v2.beforeReceiptForTest={throw ControlError("CapacityWait")}
        rejected("CapacityWait"){rpc("executeRequest",obj("handle" to h))}
        assertEquals(before,status().number("evaluationReqSeq"));assertEquals(through,status().getJSONObject("lanes").getJSONObject("work").number("acceptedThrough"))
        assertEquals(1,count("request_head"));assertEquals(0,count("operation_receipt"))
        l.v2.beforeReceiptForTest=null
        rpc("executeRequest",obj("handle" to h));consumeAck(h);assertEquals(before+1,status().number("evaluationReqSeq"))
    }
    @Test fun v1FullHistoryMigratesAtomicallyWithoutChangingDurableWorkOrBackoff() {
        bind();val epoch=status().text("ledgerEpoch");val process=l.processEpoch
        val c=l.v2Read("control","1")!!.put("schemaVersion",1).put("nextSeq",19L)
        l.v2Transaction {
            l.v2Write("control","1",c)
            l.v2Write("unit_retry","backoff",obj("id" to "backoff","dbUuid" to database,"noProgressCount" to 3L,"retryAtMs" to 9000000L))
            repeat(20000) {i ->l.v2Write("operation_receipt","legacy-$i",obj("id" to "legacy-$i"))}
        }
        assertTrue(status().flag("capacityWait"))
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{1000L},{1000000L});a=l.v2.attach(uuid())
        assertEquals(epoch,status().text("ledgerEpoch"));assertNotEquals(process,l.processEpoch)
        assertEquals(2L,l.v2Read("control","1")!!.number("schemaVersion"));assertEquals(19L,l.v2Read("control","1")!!.number("nextSeq"))
        assertEquals(3L,l.v2Read("unit_retry","backoff")!!.number("noProgressCount"));assertEquals(9000000L,l.v2Read("unit_retry","backoff")!!.number("retryAtMs"))
        assertEquals("Recovering",status().text("health"));assertFalse(status().flag("capacityWait"));assertEquals(0,count("operation_receipt"))
    }
    @Test fun oldValidTicketGetsNewV2AuthorityAndExactlyOneEntryAfterMigration() {
        bind()
        val driver=command("enterOrCoalesceDriver",obj("dbUuid" to database)).text("handle")
        command("enterUnit",obj("handle" to driver))
        val planner=command("acquirePlanner",obj("handle" to driver))
        val plan=command("finishDriverWithPlan",obj("handle" to driver,"dbUuid" to database,"semantic" to "Ready","sampleNowMs" to 1000000L,
            "constraints" to obj("batteryNotLow" to false),"sampleRevision" to planner.number("sampleRevision"),"resourcesEnded" to true))
        val ticket=plan.getJSONObject("ticket")
        l.v2Transaction {l.v2Write("control","1",l.v2Read("control","1")!!.put("schemaVersion",1))}
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{1000L},{1000000L});a=l.v2.attach(uuid());bind()
        val claimed=l.claimV2(ticket,a);assertEquals("Reserved",claimed.text("code"))
        var bodies=0
        if(command("enterUnit",obj("handle" to claimed.text("handle"))).flag("grant"))bodies++
        assertEquals("AlreadyClaimed",l.claimV2(ticket,a).text("code"))
        assertFalse(command("enterUnit",obj("handle" to claimed.text("handle"))).flag("grant"));assertEquals(1,bodies)
        l.v2.closeAdmission(a)
        rejected("InvalidTransition"){l.claimV2(ticket,a)}
    }
    private class Messenger:BinaryMessenger {
        private var handler:BinaryMessenger.BinaryMessageHandler?=null
        override fun send(channel:String,message:ByteBuffer?) {throw AssertionError("unexpected native send")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {throw AssertionError("unexpected native send")}
        override fun setMessageHandler(channel:String,h:BinaryMessenger.BinaryMessageHandler?) {
            assertEquals("com.fentanest.mysafetyreport/campaign_control_v2",channel);handler=h
        }
        private fun envelope(m:String,args:Map<String,Any?>):ByteBuffer {
            val encoded=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(m,args));encoded.flip()
            val responses=LinkedBlockingQueue<ByteBuffer>()
            handler!!.onMessage(encoded) {b -> b!!.flip();responses.add(b)}
            val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                responses.poll(5,TimeUnit.MILLISECONDS)?.let {return it}
            }
            throw AssertionError("channel reply timed out")
        }
        @Suppress("UNCHECKED_CAST") fun invoke(m:String,args:Map<String,Any?>)=StandardMethodCodec.INSTANCE.decodeEnvelope(envelope(m,args)) as Map<String,Any?>
        fun invokeError(m:String,args:Map<String,Any?>):String {try {invoke(m,args);throw AssertionError("expected error")}catch(e:io.flutter.plugin.common.FlutterException){return e.code}}
    }
}
