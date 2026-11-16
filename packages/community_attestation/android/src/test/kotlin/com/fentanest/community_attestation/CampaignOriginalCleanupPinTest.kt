package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/** Native completion fact is distinct from the original consumer's actual cleanup confirmation. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignOriginalCleanupPinTest {
    private lateinit var db:SQLiteDatabase;private lateinit var ledger:CampaignLedger;private lateinit var root:CampaignAttachment
    private val d=uuid();private val consumer=uuid()
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});root=ledger.v2.attach(uuid());val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject());ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to d))}
    @After fun close(){root.completionSession.serial.shutdownNow();db.close()}
    private fun rpc(method:String,args:JSONObject)=ledger.v2.call(root,method,args)
    private fun prepared(method:String,payload:JSONObject):JSONObject {
        val status=rpc("status",obj("protocol" to 2));val lane=controlV2Lane(method)
        val ticket=rpc("issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to root.rootId,"lane" to lane,
            "producer" to "dartRoot","producerCapability" to root.capabilities.getValue("dartRoot"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to consumer)).getJSONObject("ticket")
        return rpc("stageRequest",obj("ticket" to ticket,"expectedNext" to status.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to obj("businessMethod" to method,"payload" to payload))).getJSONObject("handle")
    }
    private fun ack(handle:JSONObject,consumption:String="observed"){rpc("consumeRequest",obj("handle" to handle,"consumption" to consumption));rpc("ackRequest",obj("handle" to handle))}
    private fun command(method:String,payload:JSONObject):JSONObject {val handle=prepared(method,payload);val result=rpc("executeRequest",obj("handle" to handle)).getJSONObject("reply").getJSONObject("result");ack(handle);return result}
    private fun reserve()=command("enterOrCoalesceDriver",obj("dbUuid" to d)).text("handle")
    private fun row(handle:String)=ledger.v2Read("participant",handle)
    @Test fun executeWinnerAllocationAckCannotCollectOriginalCleanupObligation() {
        val handle=prepared("enterOrCoalesceDriver",obj("dbUuid" to d))
        val allocation=rpc("executeRequest",obj("handle" to handle));val participant=allocation.getJSONObject("reply").getJSONObject("result").text("handle")
        assertEquals("Reserved",row(participant)!!.text("state"))
        val stopped=java.util.concurrent.CompletableFuture<Unit>();root.completionSession.submit {root.completionSession.stopAdmission();stopped.complete(Unit)};stopped.get(10,java.util.concurrent.TimeUnit.SECONDS)
        assertEquals("Ended",row(participant)!!.text("state"))
        try{rpc("cancelUnaccepted",obj("ticket" to JSONObject(handle.toString()).apply {remove("seq");remove("requestId");remove("digest")},"unassignedPhase" to "cancel"));fail()}catch(e:ControlError){assertEquals("InvalidTransition",e.code)}
        val replay=rpc("resolveRequest",obj("ticket" to JSONObject(handle.toString()).apply {remove("seq");remove("requestId");remove("digest")},"expectedNext" to handle.number("seq")))
        assertFalse(replay.getJSONObject("reply").getJSONObject("result").flag("grant"))
        ack(handle,"reservation_owned")
        assertNotNull("allocation ACK is not original cleanup confirmation",row(participant))
        val ended=command("finishDriverWithoutPlan",obj("handle" to participant,"resourcesEnded" to true,"outcome" to "stopped"))
        assertEquals("Ended",ended.text("code"));assertNull(row(participant))
    }
    @Test fun ordinaryStopAlsoPinsNeverEnteredReservationUntilOriginalEnd() {
        val participant=reserve();val stop=ledger.v2.nativeRequest(root,"acquireStop",obj("ownerId" to "normal-stop","ttlMs" to 30000L))
        assertNotNull("ordinary stop ACK must retain the original cleanup reference",row(participant))
        assertEquals("Ended",command("end",obj("handle" to participant)).text("code"));assertNull(row(participant))
        ledger.v2.nativeRequest(root,"releaseStop",obj("barrierId" to stop.text("barrierId"),"ownerId" to "normal-stop","generation" to stop.number("generation")))
    }
    @Test fun explicitRevokeAndDbMismatchDoNotConfirmOriginalEnd() {
        val participant=reserve();command("revoke",obj("handle" to participant))
        assertNotNull("revoke is not original end",row(participant));command("end",obj("handle" to participant));assertNull(row(participant))
        val second=reserve();command("dbResetObserved",obj("handle" to second,"observedDbUuid" to uuid()))
        assertNotNull("mismatch observation is not original end",row(second));command("end",obj("handle" to second));assertNull(row(second))
    }
    @Test fun fencedRunningWorkAlreadyWaitsForItsOriginalEnd() {
        val participant=reserve();command("enterUnit",obj("handle" to participant));root.completionSession.stopAdmission()
        assertEquals("Fenced",row(participant)!!.text("state"));command("finishDriverWithoutPlan",obj("handle" to participant,"resourcesEnded" to true,"outcome" to "stopped"));assertNull(row(participant))
    }
}
