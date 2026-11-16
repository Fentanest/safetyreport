package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication

/** D221 K1b (plan v2 §1.2-4..7): control-only source notices through the real channel entry
 * (CampaignControl.recover), the restricted program on the gated candidate, the two durable approval commits,
 * the native continuity/program checks and the key/sequence recheck. The source verdict itself is Dart's (D1):
 * here the notice is a schema-valid input and only native's own checks are asserted. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryControlOnlyApprovalTest {
    private class Flow(val w:K1aWorld,val bound:String?) {
        var session=NativeCompletionSession.engine()
        var last=JSONObject()
        fun recover(args:JSONObject)=CampaignControl.recover(w.app,session,args).also {last=it}
        fun observe()=recover(obj("protocol" to 2,"action" to "observe"))
        fun program(kind:RecoveryProgramKind=RecoveryProgramKind.BOOTSTRAP,db:String=bound ?: uuid())=
            when(kind) {
                RecoveryProgramKind.AUTH_PENDING->RecoveryProgram(kind,db,"original-op","a".repeat(64),2,null)
                RecoveryProgramKind.DB_RESET->RecoveryProgram(kind,db,"original-op","a".repeat(64),null,uuid())
                RecoveryProgramKind.BOOTSTRAP->RecoveryProgram(kind,db,null,null,null,null)
            }
        fun notice(action:String,program:RecoveryProgram,evidence:JSONObject=obj("kind" to "verified_control_only"),revision:String=uuid())=obj("protocol" to 2,"action" to action,"sessionId" to session.sessionId,
            "recoveryId" to last.text("recoveryId"),"challenge" to last.text("challenge"),"candidateEpoch" to last.text("candidateEpoch"),"sourceCheckId" to last.text("sourceCheckId"),
            "sourceRevision" to revision,"program" to program.json(),"sourceEvidence" to evidence)
        fun verified(program:RecoveryProgram=program())=recover(notice("sourceVerified",program))
        fun resolved(program:RecoveryProgram=program())=recover(notice("pendingResolved",program))
        /** Fixture-only process death: the next CampaignControl is a new process's. */
        fun restart(){resetCampaignControlForTest();session=NativeCompletionSession.engine()}
    }
    private fun flow(bound:Boolean=true,block:(Flow)->Unit)=K1aWorld(withOwner=false).use {w ->
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        val d=w.ledger(bound=bound);w.damageJson()
        val f=Flow(w,d);assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
        assertEquals("awaiting_source",f.observe().text("phase"));block(f)
    }
    private fun approvalStamp(w:K1aWorld)=SQLiteDatabase.openDatabase(w.control.path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
        db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}}
    @Test fun bootstrapOnlyProgramApprovesOnceAndOrdinaryWorkOpensOnlyAfterBothCommits()=flow {f ->
        val verified=f.verified()
        assertEquals(listOf("recovering","awaiting_pending"),listOf(verified.text("state"),verified.text("phase")))
        val plan=f.w.journal()!!;assertEquals(RecoveryJournalPhase.AWAITING_PENDING,plan.phase);assertNotNull(plan.controlProgram)
        // Gated candidate: a foreign session gets no ordinary grant before approval.
        val candidate=CampaignControl.recoveryInstance()!!
        assertSame(candidate,CampaignControl.get(f.w.app))
        val other=NativeCompletionSession.engine();assertEquals("StorageWait",assertThrows(ControlError::class.java){candidate.v2.attach(other.engineId,other)}.code)
        val approved=f.resolved()
        assertEquals(listOf("recovered","approved"),listOf(approved.text("state"),approved.text("phase")))
        val done=f.w.journal()!!;assertEquals(RecoveryJournalPhase.APPROVED,done.phase)
        val stamp=approvalStamp(f.w)
        assertEquals("approved",stamp.text("recoveryGatePhase"));assertEquals(done.approvalNonce,stamp.getJSONObject("recoveryApproval").text("approvalNonce"))
        assertNotNull(candidate.v2.attach(other.engineId,other)) // ordinary admission now
        assertNull(CampaignControl.recoveryInstance());assertSame(candidate,CampaignControl.get(f.w.app))
        // A new process opens the approved candidate ordinarily; the archive stays.
        f.restart();assertNotNull(CampaignControl.get(f.w.app))
        assertEquals("idle",f.observe().text("state")) // an ordinary ledger is already published in this process
        assertEquals(done,f.w.journal())
    }
    @Test fun programMustAgreeWithTheOriginalContinuity()=flow {f ->
        val wrongDb=f.verified(f.program(db=uuid()))
        assertEquals(listOf("fault","unsupported_source"),listOf(wrongDb.text("state"),wrongDb.text("reason")))
        assertEquals(RecoveryJournalPhase.AWAITING_SOURCE,f.w.journal()!!.phase);assertNull(CampaignControl.recoveryInstance())
        assertEquals("fault",f.observe().text("state")) // fail-closed for this process
        f.restart();f.observe()
        assertEquals("unsupported_source",f.verified(f.program(RecoveryProgramKind.DB_RESET)).text("reason")) // Ready continuity
    }
    @Test fun missingOriginalBoundIsNeverApproved()=flow(bound=false) {f ->
        val reply=f.verified(f.program(db=uuid()))
        assertEquals(listOf("fault","unsupported_source"),listOf(reply.text("state"),reply.text("reason")))
        assertEquals(RecoveryJournalPhase.AWAITING_SOURCE,f.w.journal()!!.phase)
    }
    @Test fun otherOriginEvidenceOrChangedProgramIsRejected()=flow {f ->
        val legacy=obj("kind" to "legacy_empty_exception_D228","legacyIntakeId" to uuid(),"adoptionOperationId" to uuid(),"creationScopeId" to uuid(),"dbUuid" to f.bound,"phase" to "eligible_input",
            "intakeReadSet" to obj("version" to 1,"reads" to obj()),"intakeRecordSha256" to "0".repeat(64))
        assertThrows(Exception::class.java){f.recover(f.notice("sourceVerified",f.program(),legacy))}
        f.verified()
        assertEquals("CompletionMismatch",assertThrows(ControlError::class.java){f.resolved(f.program(RecoveryProgramKind.AUTH_PENDING))}.code)
        assertEquals(RecoveryJournalPhase.AWAITING_PENDING,f.w.journal()!!.phase)
    }
    /** D1 reply 2: after a crash the retained auth_pending program continues; a re-verification that sends
     * another program (e.g. bootstrap_only because the source no longer sees the pending) is pending_inconsistent. */
    @Test fun retainedProgramContinuesAndAnotherProgramIsAnExplainedPendingFault()=flow {f ->
        val original=f.program(RecoveryProgramKind.AUTH_PENDING);f.verified(original)
        f.restart();assertEquals("awaiting_source",f.observe().text("phase"))
        val other=f.verified(f.program())
        assertEquals(listOf("fault","pending_inconsistent"),listOf(other.text("state"),other.text("reason")))
        assertEquals(RecoveryJournalPhase.AWAITING_PENDING,f.w.journal()!!.phase);assertEquals(canonical(original.json()),f.w.journal()!!.controlProgram)
        f.restart();f.observe()
        assertEquals("awaiting_pending",f.verified(original).text("phase"))
    }
    @Test fun sequenceChangedAfterInspectionBlocksApproval()=flow {f ->
        val scope=digest(uuid())
        f.recover(obj("protocol" to 2,"action" to "inspectSequence","sessionId" to f.session.sessionId,"recoveryId" to f.last.text("recoveryId"),"challenge" to f.last.text("challenge"),"scopeHash" to scope))
        f.observe();f.verified()
        AttestationRuntime.get(f.w.app).nextSequence(scope) // the counter moved after the source read it
        val reply=f.resolved()
        assertEquals(listOf("fault","source_changed"),listOf(reply.text("state"),reply.text("reason")))
        assertEquals(RecoveryJournalPhase.AWAITING_PENDING,f.w.journal()!!.phase);assertEquals("awaiting_source",approvalStamp(f.w).text("recoveryGatePhase"))
    }
    @Test fun openRestrictedChainKeepsApprovalPending()=flow {f ->
        val program=f.program(RecoveryProgramKind.AUTH_PENDING)
        val verified=f.verified(program);val consumer=verified.text("recoveryConsumerOwner")
        val ledger=CampaignControl.recoveryInstance()!!;val root=ledger.v2.attach(f.session.engineId,f.session)
        fun call(method:String,payload:JSONObject):JSONObject {
            val s=ledger.v2.call(root,"status",obj("protocol" to 2));val lane=controlV2Lane(method)
            val t=ledger.v2.call(root,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),"rootId" to root.rootId,"producer" to "dartRoot","producerCapability" to root.capabilities.getValue("dartRoot"),"intentOrdinal" to s.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to consumer,"lane" to lane)).getJSONObject("ticket")
            val h=ledger.v2.call(root,"stageRequest",obj("ticket" to t,"expectedNext" to s.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to obj("businessMethod" to method,"payload" to payload))).getJSONObject("handle")
            val r=ledger.v2.call(root,"executeRequest",obj("handle" to h)).getJSONObject("reply").getJSONObject("result")
            ledger.v2.call(root,"consumeRequest",obj("handle" to h,"consumption" to "observed"));ledger.v2.call(root,"ackRequest",obj("handle" to h));return r
        }
        // Sol §5.1: auth_pending with reset Ready runs the original bootstrap first, then its protected chain.
        val boot=call("beginBootstrap",obj());call("bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to f.bound))
        val stop=call("acquireStop",obj("ownerId" to "original-auth","ttlMs" to 30000L));assertEquals("Held",stop.text("code"))
        assertEquals("CompletionPending",assertThrows(ControlError::class.java){f.resolved(program)}.code)
        assertEquals(RecoveryJournalPhase.AWAITING_PENDING,f.w.journal()!!.phase)
        call("releaseStop",obj("barrierId" to stop.text("barrierId"),"ownerId" to "original-auth","generation" to stop.number("generation")))
        assertEquals("approved",f.resolved(program).text("phase"))
    }
    /** candidate_approval_commit: the candidate commit is durable, the journal approval is not. */
    @Test fun crashBetweenTheTwoApprovalsRevalidatesAndKeepsTheSameApproval()=flow {f ->
        f.verified()
        ControlRecoveryIo.processCutForTest={if(it=="approval_candidate_committed")throw Cut()}
        assertThrows(Cut::class.java){f.resolved()}
        ControlRecoveryIo.processCutForTest=null
        val approving=f.w.journal()!!;assertEquals(RecoveryJournalPhase.APPROVING,approving.phase)
        assertEquals(approving.approvalNonce,approvalStamp(f.w).getJSONObject("recoveryApproval").text("approvalNonce"))
        f.restart()
        assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(f.w.app)}.code)
        assertEquals("awaiting_source",f.observe().text("phase")) // a new process re-verifies first
        assertEquals("CompletionMismatch",assertThrows(ControlError::class.java){f.resolved()}.code)
        f.verified();assertEquals("approved",f.resolved().text("phase"))
        assertEquals(approving.approvalNonce,f.w.journal()!!.approvalNonce)
        f.restart();assertNotNull(CampaignControl.get(f.w.app))
    }
    @Test fun journalApprovedButCandidateDisagreesIsFault()=flow {f ->
        f.verified();f.resolved();f.restart()
        SQLiteDatabase.openDatabase(f.w.control.path,null,SQLiteDatabase.OPEN_READWRITE).use {db ->
            val c=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
            c.getJSONObject("recoveryApproval").put("approvalNonce",uuid());db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
        }
        assertEquals("Fault",assertThrows(ControlError::class.java){CampaignControl.get(f.w.app)}.code)
    }
    private class Cut:RuntimeException()
}
