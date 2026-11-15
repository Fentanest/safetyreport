package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.Assume.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** D240 ticket purpose. Contract ENGINE-ORPHAN.md 5.1 (optlink-4.8, Astra finalized, not frozen).
 * Group A runs without the 4.8 input projection (encoder/byte claims only).
 * Group B exercises the ledger through call() and needs the 4.8 projection that
 * accepts the purpose field; until the generated CampaignControlV2Input.kt is
 * regenerated these fail at validation with Invalid (recorded cause, not a guess). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignPurposeTicketTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var session:NativeCompletionSession
    private lateinit var root:CampaignAttachment
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});session=NativeCompletionSession.engine();root=ledger.v2.attach(session.engineId,session)}
    @After fun close(){session.serial.shutdownNow();db.close()}
    private fun call(method:String,args:JSONObject,producer:String="dartRoot")=ledger.v2.call(root,method,args,producer)
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    private fun issueArgs(lane:String="work",producer:String="dartRoot",purpose:String?=null):JSONObject {
        val status=call("status",obj("protocol" to 2),producer)
        val a=obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to root.rootId,
            "lane" to lane,"producer" to producer,"producerCapability" to root.capabilities.getValue(producer),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to uuid())
        if(purpose!=null)a.put("purpose",purpose)
        return a
    }
    private fun issue(args:JSONObject=issueArgs())=call("issueIntentTicket",args,args.text("producer")).getJSONObject("ticket")
    private fun stage(ticket:JSONObject,method:String,payload:JSONObject=JSONObject()):JSONObject {
        val next=call("status",obj("protocol" to 2)).getJSONObject("lanes").getJSONObject(ticket.text("lane")).number("nextSeq")
        return call("stageRequest",obj("ticket" to ticket,"expectedNext" to next,"command" to obj("businessMethod" to method,"payload" to payload)),ticket.text("producer"))
    }
    private fun cancel(ticket:JSONObject,phase:String="cancel")=call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to phase),ticket.text("producer"))
    private fun streamFlag(key:String)=ledger.v2Read("request_stream",root.rootId)!!.optBoolean(key)
    // Gate: purpose-carrying calls need the 4.9 generated input projection
    // (CampaignControlV2Input.kt, owned by the contract-merge side, pending freeze).
    // Until it lands these requirements cannot run; fail-first record is ab321665.
    private fun assumePurpose() {
        assumeTrue(controlV2Schemas.getJSONObject("args_issueIntentTicket").toString().contains("\"purpose\""))
    }
    private fun folder():File = generateSequence(File(System.getProperty("user.dir")!!)) { it.parentFile }
        .map { File(it,"contracts/campaign-control-v2") }.first { it.isDirectory }

    // ---- Group A: encoder / byte-identity claims (no 4.8 projection needed) ----

    @Test fun purposeStrippedCanonicalEqualsOldTicketWorkBytes() {
        val golden=JSONObject(File(folder(),"golden-transitions.json").readText())
        val ticketWork=golden.getJSONArray("codec").let {(0 until it.length()).map { i ->it.getJSONObject(i) }.single { it.getString("name")=="ticket_work" }}
        val core=ticketWork.getJSONObject("core")
        val withPurpose=JSONObject(core.toString()).put("purpose","bootstrap")
        // Contract 4.8 purposeCodec vector (contract 2c91abfc): purpose present only in the core.
        assertEquals("{\"consumerOwner\":\"00000000-0000-4000-8000-000000000005\",\"intentNonce\":\"00000000-0000-4000-8000-000000000004\",\"intentOrdinal\":1,\"lane\":\"work\",\"ledgerEpoch\":\"00000000-0000-4000-8000-000000000001\",\"processEpoch\":\"00000000-0000-4000-8000-000000000002\",\"producer\":\"dartRoot\",\"protocol\":2,\"purpose\":\"bootstrap\",\"rootId\":\"00000000-0000-4000-8000-000000000003\"}",canonical(withPurpose))
        // Stripping purpose restores the exact old canonical bytes.
        assertEquals(ticketWork.getString("canonical"),canonical(JSONObject(withPurpose.toString()).apply {remove("purpose")}))
        assertEquals(ticketWork.getString("canonical"),canonical(core))
    }

    @Test fun purposeHmacDiffersWhileStrippedBytesMatchOldHmac() {
        val golden=JSONObject(File(folder(),"golden-transitions.json").readText())
        val key=golden.getString("syntheticHmacKeyHex").chunked(2).map {it.toInt(16).toByte()}.toByteArray()
        fun hmac(canonical:String)=Mac.getInstance("HmacSHA256").apply {init(SecretKeySpec(key,"HmacSHA256"))}.doFinal(canonical.toByteArray(Charsets.UTF_8)).joinToString("") {"%02x".format(it)}
        val ticketWork=golden.getJSONArray("codec").let {(0 until it.length()).map { i ->it.getJSONObject(i) }.single { it.getString("name")=="ticket_work" }}
        val withPurpose=JSONObject(ticketWork.getJSONObject("core").toString()).put("purpose","bootstrap")
        // Same synthetic key as the 4.8 purposeCodec vector: proves byte-identical encoder input.
        assertEquals("c555496ae1de647f980e3017d6c8278d8a499dbd35f911a08ea88ee7d31f9219",hmac(canonical(withPurpose)))
        assertEquals(ticketWork.getString("hmacSha256"),hmac(canonical(ticketWork.getJSONObject("core"))))
        assertFalse(hmac(canonical(withPurpose))==ticketWork.getString("hmacSha256"))
    }

    @Test fun issuedTicketWithoutPurposeKeepsOldCoreShape() {
        val ticket=issue()
        assertFalse(ticket.has("purpose"))
        val coreKeys=ticket.keys().asSequence().toSet()-"intentTicket"
        assertEquals(setOf("protocol","ledgerEpoch","processEpoch","rootId","lane","producer","producerCapability","intentOrdinal","intentNonce","consumerOwner"),coreKeys)
    }

    // ---- Group B: ledger behavior (needs the 4.8 input projection) ----

    @Test fun bootstrapPurposeIssueSignsPurposeIntoCore() {
        assumePurpose()
        val args=issueArgs(purpose="bootstrap")
        val reply=call("issueIntentTicket",args)
        assertEquals("IssuedMine",reply.text("disposition"))
        val ticket=reply.getJSONObject("ticket")
        assertEquals("bootstrap",ticket.getString("purpose"))
        // Re-issue of the whole original args (purpose included) replays the same ticket.
        assertEquals(canonical(ticket),canonical(call("issueIntentTicket",JSONObject(args.toString())).getJSONObject("ticket")))
    }

    @Test fun unknownPurposeIsRejected() {
        error("Invalid"){issue(issueArgs(purpose="sneaky"))}
    }

    @Test fun bootstrapTicketRejectsNonBootstrapStageWithoutSideEffects() {
        assumePurpose()
        val ticket=issue(issueArgs(purpose="bootstrap"))
        val before=ledger.v2Read("request_stream",root.rootId)!!.toString()
        error("InvalidTransition"){stage(ticket,"enterOrCoalesceDriver",obj("dbUuid" to uuid()))}
        assertEquals(0,ledger.v2Count("request_head"))
        assertEquals(before,ledger.v2Read("request_stream",root.rootId)!!.toString())
        assertFalse(streamFlag("nonBootstrapUse"))
    }

    @Test fun bootstrapTicketStagesOnlyBootstrapFamily() {
        assumePurpose()
        val work=issue(issueArgs(lane="work",purpose="bootstrap"))
        assertEquals("PreparedMine",stage(work,"beginBootstrap").text("disposition"))
        assertFalse(streamFlag("nonBootstrapUse"))
        val settle=issue(issueArgs(lane="settle",purpose="bootstrap"))
        error("InvalidTransition"){stage(settle,"revoke",obj("handle" to uuid()))}
        assertFalse(streamFlag("nonBootstrapUse"))
    }

    @Test fun nonBootstrapStageSetsMonotoneNonBootstrapUse() {
        val ticket=issue()
        assertEquals("PreparedMine",stage(ticket,"enterOrCoalesceDriver",obj("dbUuid" to uuid())).text("disposition"))
        assertTrue(streamFlag("nonBootstrapUse"))
    }

    @Test fun unclassifiedCancelSetsRetiredUnknownLatch() {
        val plain=issue();cancel(plain);cancel(plain,"ack")
        assertTrue(streamFlag("retiredUnknownLatch"))
    }

    @Test fun classifiedCancelAndAckNeverSetUnknownLatch() {
        assumePurpose()
        val purpose=issue(issueArgs(purpose="bootstrap"));cancel(purpose);cancel(purpose,"ack")
        assertFalse(streamFlag("retiredUnknownLatch"))
    }

    @Test fun retiredUnknownLatchIsMonotone() {
        assumePurpose()
        val plain=issue();cancel(plain);cancel(plain,"ack")
        assertTrue(streamFlag("retiredUnknownLatch"))
        val second=issue(issueArgs(purpose="bootstrap"));cancel(second);cancel(second,"ack")
        assertTrue(streamFlag("retiredUnknownLatch")) // never true->false
    }

    @Test fun bootstrapStagedUnlabeledTicketAcksWithoutUnknownLatch() {
        val ticket=issue()
        val handle=stage(ticket,"beginBootstrap").getJSONObject("handle")
        call("executeRequest",obj("handle" to handle))
        call("consumeRequest",obj("handle" to handle,"consumption" to "observed"))
        call("ackRequest",obj("handle" to handle))
        assertFalse(streamFlag("retiredUnknownLatch"))
    }

    @Test fun bootstrapPurposeAckRetiresWithoutUnknownLatch() {
        assumePurpose()
        val ticket=issue(issueArgs(purpose="bootstrap"))
        val handle=stage(ticket,"beginBootstrap").getJSONObject("handle")
        call("executeRequest",obj("handle" to handle))
        call("consumeRequest",obj("handle" to handle,"consumption" to "observed"))
        call("ackRequest",obj("handle" to handle))
        assertFalse(streamFlag("retiredUnknownLatch"))
    }

    @Test fun nonBootstrapStagedTicketAcksWithUnknownLatch() {
        val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject());val database=uuid()
        ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
        val ticket=issue()
        val handle=stage(ticket,"enterOrCoalesceDriver",obj("dbUuid" to database)).getJSONObject("handle")
        call("executeRequest",obj("handle" to handle))
        call("consumeRequest",obj("handle" to handle,"consumption" to "observed"))
        call("ackRequest",obj("handle" to handle))
        assertTrue(streamFlag("retiredUnknownLatch"))
        assertTrue(streamFlag("nonBootstrapUse"))
    }

    @Test fun removedOrChangedPurposeFailsSignatureNeverFallback() {
        assumePurpose()
        val args=issueArgs(purpose="bootstrap")
        val ticket=issue(args)
        val stripped=JSONObject(ticket.toString()).apply {remove("purpose")}
        error("IntentOwnerMismatch"){cancel(stripped)}
        error("IntentOwnerMismatch"){stage(stripped,"beginBootstrap")}
        val changed=JSONObject(ticket.toString()).put("purpose","other")
        // Unknown values never reach the signature: the 4.9 input projection rejects
        // them with Invalid (contract 5.1.1 "unknown purpose rejected (Invalid)").
        error("Invalid"){cancel(changed)}
        // Re-issue of the same ordinal without the field is a different core, never a silent replay.
        error("IntentOwnerMismatch"){issue(JSONObject(args.toString()).apply {remove("purpose")})}
    }

    @Test fun closingReplayComparesWholeArgsIncludingPurpose() {
        assumePurpose()
        val args=issueArgs(purpose="bootstrap")
        val ticket=issue(args)
        assertTrue(ledger.v2.isCurrentIssueReplay(root,JSONObject(args.toString())))
        assertFalse(ledger.v2.isCurrentIssueReplay(root,JSONObject(args.toString()).apply {remove("purpose")}))
    }
}
