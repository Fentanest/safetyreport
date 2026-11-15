package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** K2 + K coordinator tests: typed source port, pin immutability, fresh rule,
 *  D244 keep-row adoption, crash reentry. Real probe/capture/preserve/SQLite,
 *  no hand-made audit. Mutations must kill the red cases. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryLegacyAdoptionTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-legacy-adopt-").toFile();private val prefix=uuid()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("$prefix-$name",mode)
        }
        val owner:CampaignOwnerLock
        val runtime:AttestationRuntime
        val keys=java.security.KeyStore.getInstance("JKS").apply {load(null,null)}
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            runtime=AttestationRuntime.get(app);runtime.inspectionKeyStoreForTest={keys}
        }
        fun coordinator(published:()->CampaignLedger?= {null})=ControlRecoveryCoordinator(app,owner,published)
        fun observeOf(c:ControlRecoveryCoordinator,s:NativeCompletionSession)=c.call(s,ControlRecoveryRequest(RecoveryAction.OBSERVE,obj("protocol" to 2)))
        override fun close(){runtime.inspectionKeyStoreForTest=null;root.deleteRecursively();clearStorageHostIo()}
    }
    private fun absentReads():JSONObject {
        val reads=obj()
        controlV2Schemas.getJSONObject("intakeReadSet").getJSONObject("properties").getJSONObject("reads").getJSONArray("required").let {keys ->for(i in 0 until keys.length())reads.put(keys.getString(i),"absent")}
        return obj("version" to 1,"reads" to reads)
    }
    private fun legacyEvidence(recoveryId:String,epoch:String,db:String,phase:String,mutate:JSONObject.()->Unit={}):JSONObject {
        val set=absentReads()
        val value=obj("kind" to "legacy_empty_exception_D228","legacyIntakeId" to uuid(),"adoptionOperationId" to uuid(),"creationScopeId" to uuid(),"dbUuid" to db,"phase" to phase,"intakeReadSet" to set).apply(mutate)
        val record=obj("formatVersion" to 1,"recoveryId" to recoveryId,"candidateEpoch" to epoch,"intakeReadSet" to set)
        for(key in listOf("legacyIntakeId","adoptionOperationId","creationScopeId","dbUuid"))record.put(key,value.get(key))
        return value.put("intakeRecordSha256",digest(canonical(record)))
    }
    private fun program(db:String)=RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,db,null,null,null,null)
    private fun activated(evidence:JSONObject):JSONObject=JSONObject(evidence.toString()).put("phase","activated")
    private fun sourceArgs(session:NativeCompletionSession,action:String,observed:JSONObject,evidence:JSONObject,program:RecoveryProgram,revision:String=uuid()):JSONObject {
        return obj("protocol" to 2,"action" to action,"sessionId" to session.sessionId,"recoveryId" to observed.text("recoveryId"),"challenge" to observed.text("challenge"),
            "candidateEpoch" to observed.text("candidateEpoch"),"sourceCheckId" to observed.text("sourceCheckId"),"sourceRevision" to revision,"program" to program.json(),"sourceEvidence" to evidence)
    }
    private fun callSource(c:ControlRecoveryCoordinator,s:NativeCompletionSession,action:String,observed:JSONObject,evidence:JSONObject,program:RecoveryProgram):JSONObject {
        return c.call(s,ControlRecoveryRequest(if(action=="sourceVerified")RecoveryAction.SOURCE_VERIFIED else RecoveryAction.PENDING_RESOLVED,sourceArgs(s,action,observed,evidence,program)))
    }
    private fun sources(reply:JSONObject,root:String="nativeIntake"):JSONObject=jsonOrNull(reply,root).getJSONObject("reads")
    private fun jsonOrNull(reply:JSONObject,key:String):JSONObject=reply.optJSONObject(key) ?: fail("reply lacks $key: $reply") as JSONObject
    private fun seedV1D244(root:File) {
        SQLiteDatabase.openOrCreateDatabase(File(root,"campaign_control_v1.db"),null).use {db ->
            db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
            val row=obj("schemaVersion" to 1L,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
                "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,
                "resetState" to "Ready","processEpoch" to uuid(),"health" to "Ready",
                "lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
            db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",row.toString()))
        }
    }
    @Test fun freshInstallObserveIsIdleWithPinnedIntake():Unit=World().use {w ->
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val first=w.observeOf(c,s)
            assertEquals("idle",first.text("state"))
            val reads=sources(first)
            reads.keys().forEach {assertEquals("absent",reads.getString(it))}
            assertFalse(File(w.root,"campaign_control_recovery_v1.json").exists())
            assertFalse(c.blocksOrdinaryGet)
            assertTrue(File(w.root,"native_origin_audit_v1.json").isFile)
            val second=w.observeOf(c,s)
            assertEquals("idle",second.text("state"))
            assertEquals(canonical(first.getJSONObject("nativeIntake")),canonical(second.getJSONObject("nativeIntake")))
        } finally {s.serial.shutdownNow()}
    }
    @Test fun emptyFileAdoptionRunsTypedPortToApproved():Unit=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("")
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            assertEquals("recovering",observed.text("state"))
            assertEquals("awaiting_source",observed.text("phase"))
            assertTrue(c.blocksOrdinaryGet)
            val db=uuid()
            val evidence=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
            val revision=uuid()
            val verified=c.call(s,ControlRecoveryRequest(RecoveryAction.SOURCE_VERIFIED,sourceArgs(s,"sourceVerified",observed,evidence,program(db),revision)))
            assertEquals("awaiting_pending",verified.text("phase"))
            assertEquals("legacy_empty_exception_D228",verified.text("origin"))
            assertNotEquals(observed.text("challenge"),verified.text("challenge"))
            assertNotEquals(observed.text("sourceCheckId"),verified.text("sourceCheckId"))
            // Same checkId + same payload replays the cached result.
            val replay=c.call(s,ControlRecoveryRequest(RecoveryAction.SOURCE_VERIFIED,sourceArgs(s,"sourceVerified",observed,evidence,program(db),revision)))
            assertEquals(canonical(verified),canonical(replay))
            val resolved=callSource(c,s,"pendingResolved",verified,activated(evidence),program(db))
            assertEquals("recovered",resolved.text("state"))
            assertEquals("approved",resolved.text("phase"))
            assertFalse(c.blocksOrdinaryGet)
            val journal=ControlRecoveryJournal(ControlRecoveryIo(w.app,w.root){w.owner.storageProof().check()}).read()!!
            assertEquals("approved",journal.phase.wire)
            assertEquals("legacy_empty_exception_D228",journal.origin.wire)
            assertNotNull(journal.approvalNonce)
            // Empty originals preserved, never resurrected in place.
            assertFalse(File(w.root,"campaign_control_v1.db").exists())
            assertTrue(w.root.listFiles()!!.any {it.name.contains(".corrupt.")})
            val again=w.observeOf(c,s)
            assertEquals("recovered",again.text("state"))
        } finally {s.serial.shutdownNow()}
    }
    @Test fun sourcePortRejectsWrongKindChangedDigestAndEarlyPending():Unit=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("")
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            val db=uuid()
            val good=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
            val foreign=JSONObject(good.toString()).put("kind","verified_control_only").apply {remove("legacyIntakeId");remove("adoptionOperationId");remove("creationScopeId");remove("dbUuid");remove("phase");remove("intakeReadSet");remove("intakeRecordSha256")}
            try {callSource(c,s,"sourceVerified",observed,foreign,program(db));fail("non-legacy kind must be rejected")}
            catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
            val tampered=JSONObject(good.toString()).put("intakeRecordSha256","0".repeat(64))
            try {callSource(c,s,"sourceVerified",observed,tampered,program(db));fail("bad digest must be rejected")}
            catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
            val verified=callSource(c,s,"sourceVerified",observed,good,program(db))
            assertEquals("awaiting_pending",verified.text("phase"))
            try {callSource(c,s,"pendingResolved",verified,good,program(db));fail("non-activated pending must wait")}
            catch(e:ControlError){assertEquals("CompletionPending",e.code)}
            // Changed adoption identity with a valid recomputed digest still rejects (immutable).
            val changedOp=legacyEvidence(verified.text("recoveryId"),verified.text("candidateEpoch"),db,"activated")
            assertNotEquals(good.text("adoptionOperationId"),changedOp.text("adoptionOperationId"))
            assertNotEquals(good.text("adoptionOperationId"),changedOp.text("adoptionOperationId"))
            try {callSource(c,s,"pendingResolved",verified,changedOp,program(db));fail("changed identity must be rejected")}
            catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
        } finally {s.serial.shutdownNow()}
    }
    @Test fun d244KeepRowAdoptionPreservesRow():Unit=World().use {w ->
        seedV1D244(w.root)
        val beforeEpoch=SQLiteDatabase.openDatabase(File(w.root,"campaign_control_v1.db").path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db ->
            db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0)).text("ledgerEpoch")}
        }
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            assertEquals("recovering",observed.text("state"))
            assertEquals("legacy_empty_exception_D228",observed.text("origin"))
            assertEquals("absent",sources(observed).getString("nativeValidControlRow"))
            val db=uuid()
            val evidence=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
            val verified=callSource(c,s,"sourceVerified",observed,evidence,program(db))
            assertEquals("awaiting_pending",verified.text("phase"))
            val resolved=callSource(c,s,"pendingResolved",verified,activated(evidence),program(db))
            assertEquals("approved",resolved.text("phase"))
            assertFalse(c.blocksOrdinaryGet)
            // The original row is kept: still present, same epoch, no quarantine copies.
            assertTrue(File(w.root,"campaign_control_v1.db").isFile)
            assertFalse(w.root.listFiles()!!.any {it.name.contains(".corrupt.")})
            SQLiteDatabase.openDatabase(File(w.root,"campaign_control_v1.db").path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db2 ->
                db2.rawQuery("SELECT body FROM control WHERE id='1'",null).use {assertTrue(it.moveToFirst());assertEquals(beforeEpoch,JSONObject(it.getString(0)).text("ledgerEpoch"))}
            }
        } finally {s.serial.shutdownNow()}
    }
    @Test fun statusFirstD244ObserveKeepsOriginalIntake():Unit=World().use {w ->
        seedV1D244(w.root)
        // Mimics CampaignControl.get's pre-open pin: probe the original, then upgrade.
        val io=ControlRecoveryIo(w.app,w.root){w.owner.storageProof().check()}
        val probe=ControlRecoveryProbe(io).inspect()
        val pin=ControlRecoveryOriginAudit(io).store(OriginAuditPin(ControlRecoveryInventory(w.app,io,probe).capture().also {it.intake()},probe.legacyRow))
        SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000L})}
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            assertEquals("recovering",observed.text("state"))
            assertEquals("legacy_empty_exception_D228",observed.text("origin"))
            assertEquals(canonical(pin.audit.intake()),canonical(observed.getJSONObject("nativeIntake")))
            assertEquals("absent",sources(observed).getString("nativeValidControlRow"))
        } finally {s.serial.shutdownNow()}
    }
    @Test fun publishedLedgerObserveReturnsPinnedIntake():Unit=World().use {w ->
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val first=w.observeOf(c,s)
            assertEquals("idle",first.text("state"))
            // First open after the pin: a fresh never-bound ledger (own write).
            val ledger=SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).let {db ->
                db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000L})
            }
            val c2=w.coordinator(published={ledger})
            val s2=NativeCompletionSession.engine()
            try {
                val second=w.observeOf(c2,s2)
                assertEquals("idle",second.text("state"))
                assertEquals(canonical(first.getJSONObject("nativeIntake")),canonical(second.getJSONObject("nativeIntake")))
            } finally {s2.serial.shutdownNow()}
        } finally {s.serial.shutdownNow()}
    }
    @Test fun crashBetweenVerifyAndApprovalResumes():Unit=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("")
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            val db=uuid()
            val evidence=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
            val verified=callSource(c,s,"sourceVerified",observed,evidence,program(db))
            // New OS process: fresh binding, retained journal.
            val s2=NativeCompletionSession.engine()
            try {
                val c2=w.coordinator()
                val reobserved=w.observeOf(c2,s2)
                assertEquals("recovering",reobserved.text("state"))
                assertEquals("awaiting_pending",reobserved.text("phase"))
                assertEquals(observed.text("recoveryId"),reobserved.text("recoveryId"))
                val reverified=callSource(c2,s2,"sourceVerified",reobserved,evidence,program(db))
                assertEquals("awaiting_pending",reverified.text("phase"))
                val resolved=callSource(c2,s2,"pendingResolved",reverified,activated(evidence),program(db))
                assertEquals("approved",resolved.text("phase"))
                // Another restart after approval stays recovered.
                val c3=w.coordinator()
                val s3=NativeCompletionSession.engine()
                try {
                    val after=w.observeOf(c3,s3)
                    assertEquals("recovered",after.text("state"))
                    assertEquals("approved",after.text("phase"))
                    assertFalse(c3.blocksOrdinaryGet)
                } finally {s3.serial.shutdownNow()}
            } finally {s2.serial.shutdownNow()}
        } finally {s.serial.shutdownNow()}
    }
}
