package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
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
    /** E8 (D271): the D228 final phase is the PUBLISHED adoption record. */
    private fun published(evidence:JSONObject):JSONObject=JSONObject(evidence.toString()).put("phase","published")
    private fun sourceArgs(session:NativeCompletionSession,action:String,observed:JSONObject,evidence:JSONObject,program:RecoveryProgram,revision:String=uuid()):JSONObject {
        return obj("protocol" to 2,"action" to action,"sessionId" to session.sessionId,"recoveryId" to observed.text("recoveryId"),"challenge" to observed.text("challenge"),
            "candidateEpoch" to observed.text("candidateEpoch"),"sourceCheckId" to observed.text("sourceCheckId"),"sourceRevision" to revision,"program" to program.json(),"sourceEvidence" to evidence)
    }
    private fun callSource(c:ControlRecoveryCoordinator,s:NativeCompletionSession,action:String,observed:JSONObject,evidence:JSONObject,program:RecoveryProgram):JSONObject {
        return c.call(s,ControlRecoveryRequest(if(action=="sourceVerified")RecoveryAction.SOURCE_VERIFIED else RecoveryAction.PENDING_RESOLVED,sourceArgs(s,action,observed,evidence,program)))
    }
    private fun sources(reply:JSONObject,root:String="nativeIntake"):JSONObject=jsonOrNull(reply,root).getJSONObject("reads")
    private fun jsonOrNull(reply:JSONObject,key:String):JSONObject=reply.optJSONObject(key) ?: fail("reply lacks $key: $reply") as JSONObject
    private fun resetCampaignControl() {
        for(name in listOf("instance","recovery","owner","failed")) {
            val field=CampaignControl::class.java.getDeclaredField(name).apply {isAccessible=true}
            if(name=="instance")(field.get(null) as? CampaignLedger)?.db?.close()
            if(name=="owner") {
                (field.get(null))?.let {owner ->
                    val d=owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle
                    d.close()
                }
            }
            field.set(null,null)
        }
    }
    /** Production shares one owner lock between get() and the coordinator. Mirror
     * it: get() would otherwise fight the World's coordinator lock for the same
     * file and fail with Unavailable. */
    private fun shareOwnerWithGet(w:World) {
        CampaignControl::class.java.getDeclaredField("owner").apply {isAccessible=true}.set(null,w.owner)
    }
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
            val resolved=callSource(c,s,"pendingResolved",verified,published(evidence),program(db))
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
            try {callSource(c,s,"pendingResolved",verified,good,program(db));fail("a non-final (eligible_input) pending must wait")}
            catch(e:ControlError){assertEquals("CompletionPending",e.code)}
            // Changed adoption identity with a valid recomputed digest still rejects (immutable).
            val changedOp=legacyEvidence(verified.text("recoveryId"),verified.text("candidateEpoch"),db,"published")
            assertNotEquals(good.text("adoptionOperationId"),changedOp.text("adoptionOperationId"))
            assertNotEquals(good.text("adoptionOperationId"),changedOp.text("adoptionOperationId"))
            try {callSource(c,s,"pendingResolved",verified,changedOp,program(db));fail("changed identity must be rejected")}
            catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
        } finally {s.serial.shutdownNow()}
    }
    @Test fun d244KeepRowAdoptionPreservesRow():Unit=World().use {w ->
        seedV1D244(w.root)
        // The first current-native open mints the fingerprint in the same
        // transaction as its upgrade; adoption reads only that measured row.
        SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000L})}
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
            val resolved=callSource(c,s,"pendingResolved",verified,published(evidence),program(db))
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
    @Test fun pristineRowObserveFirstRejectsWithoutPin():Unit=World().use {w ->
        // §5.1: without the measured fingerprint there is no proof. Observe
        // reports the live present reading, pins nothing, plans nothing; the
        // gateway must open first (minting the fingerprint) and observe again.
        seedV1D244(w.root)
        val s=NativeCompletionSession.engine()
        try {
            val c=w.coordinator()
            val observed=w.observeOf(c,s)
            assertEquals("idle",observed.text("state"))
            assertEquals("present",sources(observed).getString("nativeValidControlRow"))
            assertFalse(File(w.root,"native_origin_audit_v1.json").exists())
            assertFalse(File(w.root,"campaign_control_recovery_v1.json").exists())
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
                val resolved=callSource(c2,s2,"pendingResolved",reverified,published(evidence),program(db))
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
    /** P2-2: the real get() path. First open mints the fingerprint, then blocks
     * ordinary use until adoption; the gateway must observe next. */
    @Test fun pristineGetMintsFingerprintThenBlocks():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            seedV1D244(w.root)
            val blocked=assertThrows(ControlError::class.java){CampaignControl.get(w.app)}
            assertEquals("BootstrapRequired",blocked.code)
            // The upgrade already minted the measured fingerprint this open.
            val row=SQLiteDatabase.openDatabase(File(w.root,"campaign_control_v1.db").path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db ->
                db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
            }
            assertEquals("v275_app_start_shape",row.getJSONObject("legacyRowFingerprint").text("shape"))
            // Still blocked (no instance cached), journal untouched.
            assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            assertFalse(File(w.root,"campaign_control_recovery_v1.json").exists())
            // The gateway observes next: the measured row plans the legacy route.
            val s=NativeCompletionSession.engine()
            try {
                val observed=w.observeOf(w.coordinator(),s)
                assertEquals("recovering",observed.text("state"))
                assertEquals("legacy_empty_exception_D228",observed.text("origin"))
                assertEquals("absent",sources(observed).getString("nativeValidControlRow"))
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
    /** Review P3: a v2.7.5 row that its own bootstrap already bound (contract R1, S20 measured: Ready, boundDbUuid,
     * bootstrapVerified) is ExistingVerified, not a legacy adoption input: the real get() opens it — no
     * BootstrapRequired, no recovery journal — and the bound D survives the schema upgrade. */
    @Test fun boundSchemaOneRowGetOpensWithoutBootstrapRequired():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            val bound=uuid()
            SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null).use {db ->
                db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                val row=obj("schemaVersion" to 1L,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
                    "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,
                    "resetState" to "Ready","processEpoch" to uuid(),"health" to "Ready",
                    "boundDbUuid" to bound,"bootstrapVerified" to obj("engineId" to uuid(),"requestId" to uuid(),"dbUuid" to bound),
                    "lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
                db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",row.toString()))
            }
            val ledger=CampaignControl.get(w.app)
            assertNotNull(ledger)
            assertFalse(File(w.root,"campaign_control_recovery_v1.json").exists())
            val row=SQLiteDatabase.openDatabase(File(w.root,"campaign_control_v1.db").path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db ->
                db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
            }
            assertEquals(bound,row.text("boundDbUuid"))
            assertEquals(2L,row.getLong("schemaVersion"))
        } finally {resetCampaignControl()}
    }
    @Test fun adoptedRowGetOpensAfterApproval():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            seedV1D244(w.root)
            assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            val s=NativeCompletionSession.engine()
            try {
                val c=w.coordinator()
                val observed=w.observeOf(c,s)
                assertEquals("recovering",observed.text("state"))
                val db=uuid()
                val evidence=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
                val verified=callSource(c,s,"sourceVerified",observed,evidence,program(db))
                val resolved=callSource(c,s,"pendingResolved",verified,published(evidence),program(db))
                assertEquals("approved",resolved.text("phase"))
                val ledger=CampaignControl.get(w.app)
                assertEquals("Recovering",ledger.v2Read("control","1")!!.text("health"))
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
    /** K1 re-review note 1: a phone that finished its D228 adoption and is damaged again is never opened ordinarily
     * (that would clear the damaged rows unpreserved); it stops as a preserved Fault, for status and observe alike. */
    @Test fun adoptedPhoneDamagedAgainStopsAsPreservedFault():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            seedV1D244(w.root)
            assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            val s=NativeCompletionSession.engine()
            try {
                val c=w.coordinator();val observed=w.observeOf(c,s);val db=uuid()
                val evidence=legacyEvidence(observed.text("recoveryId"),observed.text("candidateEpoch"),db,"eligible_input")
                val verified=callSource(c,s,"sourceVerified",observed,evidence,program(db))
                assertEquals("approved",callSource(c,s,"pendingResolved",verified,published(evidence),program(db)).text("phase"))
                assertNotNull(CampaignControl.get(w.app))
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
        // The adopted ledger is damaged again after the process is gone.
        val control=File(w.root,"campaign_control_v1.db")
        SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READWRITE).use {it.execSQL("INSERT INTO barrier(id,body) VALUES(?,?)",arrayOf(uuid(),"{broken"))}
        val damaged=control.readBytes().toList()
        try {
            assertEquals("Fault",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            assertEquals("Fault",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            assertEquals(damaged,control.readBytes().toList())
            SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
                assertEquals(1L,db.rawQuery("SELECT count(*) FROM barrier WHERE body='{broken'",null).use {it.moveToFirst();it.getLong(0)})}
            val seen=CampaignControl.recover(w.app,NativeCompletionSession.engine(),obj("protocol" to 2,"action" to "observe"))
            assertEquals("fault",seen.text("state"));assertNotEquals("none",seen.text("reason"))
        } finally {resetCampaignControl()}
    }
    @Test fun emptyFileStatusFirstRoutesToObserve():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            File(w.root,"campaign_control_v1.db").writeText("")
            // Non-sticky: still routable afterwards.
            assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
            val s=NativeCompletionSession.engine()
            try {
                val observed=w.observeOf(w.coordinator(),s)
                assertEquals("recovering",observed.text("state"))
                assertEquals("awaiting_source",observed.text("phase"))
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
    @Test fun freshGetCreatesWithoutPlan():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            val ledger=CampaignControl.get(w.app)
            assertNotNull(ledger.v2Read("control","1"))
            assertFalse(File(w.root,"campaign_control_recovery_v1.json").exists())
            val s=NativeCompletionSession.engine()
            try {
                val observed=w.observeOf(w.coordinator(),s)
                assertEquals("idle",observed.text("state"))
                observed.getJSONObject("nativeIntake").getJSONObject("reads").keys().forEach {
                    assertEquals("absent",observed.getJSONObject("nativeIntake").getJSONObject("reads").getString(it))
                }
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
    /** P2-1: every fresh "no trace" filename check earns its keep. These guard
     * artifacts that arrive AFTER the pin was taken (a pre-pin artifact already
     * flips the pinned audit via file.control_history). Each case observes idle
     * once, drops the artifact in, and must leave idle on re-observe; removing
     * that filename disjunct returns it to idle and kills this test. The
     * attestation-key case stays pre-pin: its reader feeds the pinned audit. */
    @Test fun freshTraceArtifactsAfterPinBlockGenesis():Unit {
        fun checkCase(name:String,seed:(World)->Unit) {
            World().use {w ->
                resetCampaignControl()
                ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
                try {
                    val firstSession=NativeCompletionSession.engine()
                    try {
                        assertEquals("idle:$name", "idle",w.observeOf(w.coordinator(),firstSession).text("state"))
                    } finally {firstSession.serial.shutdownNow()}
                    seed(w)
                    val s=NativeCompletionSession.engine()
                    try {
                        // The trace blocks genesis either way. A manifest that the storage owner's quarantine verdict
                        // rejects is the same Fault for observe as for status (K2 case 57 finding, K1-FIX2): observe
                        // no longer plans recovery over a disputed quarantine directory.
                        val expected=if(name=="manifest")"fault" else "recovering"
                        assertEquals("$expected:$name", expected,w.observeOf(w.coordinator(),s).text("state"))
                    } finally {s.serial.shutdownNow()}
                } finally {resetCampaignControl()}
            }
        }
        checkCase("stage") {w ->File(w.root,"campaign_control_v1.db.stage-${uuid()}").writeText("x")}
        checkCase("corrupt") {w ->File(w.root,"campaign_control_v1.db.corrupt.${uuid()}").writeText("x")}
        checkCase("manifest") {w ->File(w.root,"campaign_control_v1.db.quarantine-${uuid()}.manifest.json").writeText("{}")}
    }
    @Test fun freshTraceKeyBlocksGenesis():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        try {
            val cert=javaClass.classLoader!!.getResourceAsStream("recovery-ec-cert.pem")!!.use {
                java.security.cert.CertificateFactory.getInstance("X.509").generateCertificate(it)
            }
            w.keys.setCertificateEntry("community_attestation_ec_v1",cert)
            val s=NativeCompletionSession.engine()
            try {
                assertEquals("recovering",w.observeOf(w.coordinator(),s).text("state"))
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
    @Test fun journalBakFaultsInsteadOfPlanning():Unit=World().use {w ->
        resetCampaignControl()
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
        shareOwnerWithGet(w)
        try {
            File(w.root,"campaign_control_recovery_v1.json.bak").writeText("{}")
            val s=NativeCompletionSession.engine()
            try {
                assertEquals("Fault",assertThrows(ControlError::class.java){w.observeOf(w.coordinator(),s)}.code)
            } finally {s.serial.shutdownNow()}
        } finally {resetCampaignControl()}
    }
}
