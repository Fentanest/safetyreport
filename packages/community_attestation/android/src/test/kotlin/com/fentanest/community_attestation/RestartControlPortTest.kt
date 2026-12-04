package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.RestartClaimRefused
import com.fentanest.app_file_storage.RestartControl
import com.fentanest.app_file_storage.TransferQuarantine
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
import java.security.MessageDigest

/** D274 R1 (design v4.5 §1.2, §1.2.1, §1.2.2, §2.3, §2.5, §5.3 R1 + D274-R1-BLANKS-DECISION): the native control
 * owner's restart answers on actual product files — the verdict port, the cold claim and the owner-lock table, the
 * V4-3 / K1 Q5 refusals of get()/recover(), and the one new-install rule get(), observe and the port share. The
 * OWNER side (manifest, restart record) is the real app_file_storage code; nothing is hand-made except byte damage. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class RestartControlPortTest {
    /** An app whose data directory is a fresh temp folder laid out like Android's (`<data>/no_backup`, `<data>/cache`,
     * `<data>/databases`), so OWNER's userRestart path checks (`no_backup` under the data root) hold. */
    internal class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication()
        val data:File=Files.createTempDirectory("r1-").toFile().canonicalFile
        val root=File(data,"no_backup").also {it.mkdirs()}
        private val prefix=uuid()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(data,"files").also {it.mkdirs()}
            override fun getCacheDir()=File(data,"cache").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(data,"databases/$name")
            override fun getSharedPreferences(name: String, mode: Int) =
                if (name == "community_native_work") nativeWorkPrefsAt(base, data)
                else base.getSharedPreferences("$prefix-$name", mode)
            override fun getApplicationInfo()=android.content.pm.ApplicationInfo(base.applicationInfo).also {it.dataDir=data.path}
        }
        val control=File(root,"campaign_control_v1.db")
        val cacheProbe get()=File(data,"cache/restart-probe")
        init {
            installStorageHostIo();resetCampaignControlForTest()
            ShadowApplication.setProcessName(base.packageName)
            AttestationRuntime.get(app).inspectionKeyStoreForTest={java.security.KeyStore.getInstance("JKS").apply {load(null,null)}}
            RestartControl.port=RestartControlPortImpl
            File(data,"databases").mkdirs()
        }
        fun get()=CampaignControl.get(app)
        fun refused()=assertThrows(ControlError::class.java){CampaignControl.get(app)}.code
        fun observe(session:NativeCompletionSession=NativeCompletionSession.engine())=CampaignControl.recover(app,session,obj("protocol" to 2,"action" to "observe"))
        fun observeRefused()=assertThrows(ControlError::class.java){observe()}.code
        /** Fixture-only process death: the next CampaignControl is a new process's. */
        fun restart()=resetCampaignControlForTest()
        fun eligibility():JSONObject=JSONObject(RestartControl.eligibility(app).wire())
        /** Native history the user restart does not move (design §2.2): a non-neutral native work entry. */
        fun history()=check(app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit().putString("r1-history","present").commit())
        fun pin()=File(root,"native_origin_audit_v1.json")
        fun journal()=File(root,"campaign_control_recovery_v1.json").takeIf {it.exists()}?.let {RecoveryPlan.parse(JSONObject(it.readText()))}
        fun epoch(ledger:CampaignLedger)=ledger.v2Read("control","1")!!.text("ledgerEpoch")
        fun deleteFamily()=listOf("","-wal","-shm","-journal").forEach {File(root,"campaign_control_v1.db$it").delete()}
        fun garbleControlRow()=SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READWRITE).use {it.execSQL("UPDATE control SET body='{broken' WHERE id='1'")}
        fun damageJson()=SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READWRITE).use {it.execSQL("INSERT INTO barrier(id,body) VALUES(?,?)",arrayOf(uuid(),"{broken"))}
        fun controlBody(edit:JSONObject.()->Unit)=SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READWRITE).use {db ->
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
            db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(body.apply(edit).toString()))
        }
        /** An actual product ledger bound to an original DB, then closed (process exit). */
        fun boundLedger():String {
            val d=uuid()
            SQLiteDatabase.openOrCreateDatabase(control,null).use {db ->
                db.disableWriteAheadLogging()
                val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val a=ledger.v2.attach(uuid())
                try {
                    val boot=ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject())
                    ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to d))
                }finally {a.completionSession.serial.shutdownNow()}
            }
            return d
        }
        /** I0-1 confirmation record, as R2 writes it. */
        fun request(state:String?,id:String=java.util.UUID.randomUUID().toString()) {
            val f=File(root,"sharing-restart/request.json")
            if(state==null){f.delete();return}
            f.parentFile!!.mkdirs()
            val r=JSONObject().put("formatVersion",1).put("restartId",id).put("state",state).put("eligibility","control_row_unreadable")
                .put("sourceReason",JSONObject.NULL).put("requestedAtSec",1).put("quarantineId",if(state=="applied")id else JSONObject.NULL)
                .put("outcome",when(state) {"applied"->"applied";"not_applied"->"now_healthy";else->JSONObject.NULL}).put("failedStarts",0)
            f.writeText(r.toString())
        }
        fun requestBytes(text:String)=File(root,"sharing-restart/request.json").also {it.parentFile!!.mkdirs()}.writeText(text)
        private val communityKey get()=MessageDigest.getInstance("SHA-256").digest(File(File(data,"databases").canonicalPath,"community.db").path.toByteArray()).joinToString("") {"%02x".format(it)}
        private fun keysV2()=JSONObject().put("formatVersion",2).put("prefs",JSONObject()).put("secure",JSONObject()).toString().toByteArray()
        /** OWNER's actual userRestart begin (the port's lineage decides what moves). */
        fun beginRestart(id:String)=TransferQuarantine.begin(app,id,TransferQuarantine.ROUTE_USER_RESTART,"sharedFiles",emptyList(),communityKey)
        fun finishRestart(id:String){TransferQuarantine.move(app,id);TransferQuarantine.recordKeys(app,id,keysV2());TransferQuarantine.complete(app,id)}
        /** A phone that used the control (pin with history), then lost its control row, confirmed and applied a
         * restart in its next start; returns the restart id. The process after this call is a new one. */
        fun restartApplied():String {
            boundLedger();history();get();restart();garbleControlRow()
            val id=java.util.UUID.randomUUID().toString();request("requested",id)
            CampaignControl.claimColdOwner(app);beginRestart(id);finishRestart(id);request("applied",id);restart()
            return id
        }
        fun genesisState(id:String)=TransferQuarantine.restartGenesisState(app,id)
        /** Every file under the data root except the held owner lock (a kill is these bytes). */
        fun dataFiles()=data.walkTopDown().filter {it.isFile && it.name!="campaign_owner.lock"}.associate {it.relativeTo(data).path to it.readBytes()}
        fun restoreData(shape:Map<String,ByteArray>) {
            data.walkBottomUp().filter {it.isFile && it.name!="campaign_owner.lock"}.forEach {it.delete()}
            shape.forEach {(rel,bytes) ->File(data,rel).also {it.parentFile!!.mkdirs()}.writeBytes(bytes)}
        }
        fun listing()=(root.list()?.sorted() ?: emptyList()) to (cacheProbe.list()?.sorted() ?: emptyList())
        fun facts(vararg names:String)=names.associateWith {n ->File(root,n).takeIf {it.exists()}?.let {listOf(it.length(),it.lastModified(),it.readBytes().toList().hashCode())}}
        override fun close() {
            ControlRecoveryIo.processCutForTest=null;RestartControl.port=null
            AttestationRuntime.get(app).inspectionKeyStoreForTest=null;resetCampaignControlForTest()
            cacheProbe.setWritable(true);data.deleteRecursively();clearStorageHostIo()
        }
    }
    private fun world(block:(World)->Unit)=World().use(block)
    private fun assertVerdict(w:World,verdict:String,reason:String?=null,phase:String?=null,bound:String?=null) {
        val e=w.eligibility()
        val expected=listOf(verdict,reason,phase,bound)
        val actual=listOf(e.getString("verdict"),e.opt("reason").takeIf {it!=JSONObject.NULL},e.opt("planPhase").takeIf {it!=JSONObject.NULL},e.opt("planBound").takeIf {it!=JSONObject.NULL})
        if(actual!=expected && actual.take(2)==listOf("unreadable","port_threw"))
            fail("NOT_IMPLEMENTED: the port value $expected is outside OWNER's closed list until D274-O5 (port answered port_threw)")
        assertEquals(expected,actual)
    }

    // ---- V4-3 / K1 Q5 refusals and the owner-lock table ----

    /** §5.3 R1 "배경 작업 먼저 순서": a background engine's get() before main()'s restart step is refused without taking
     * the owner; the claim then succeeds, the move runs, `applied`, and the next get() opens ONE new ledger. A later
     * loss of that family is never a second new install. */
    @Test fun backgroundGetFirstThenClaimMoveAppliedOpensOneNewLedgerAndALaterLossIsNotANewInstall()=world {w ->
        w.boundLedger();w.history();val first=w.epoch(w.get());w.restart() // the pin records the history
        w.garbleControlRow();assertEquals("Fault",w.refused());w.restart()
        val id=java.util.UUID.randomUUID().toString();w.request("requested",id)
        assertEquals("StorageWait",w.refused());assertEquals("StorageWait",w.refused()) // non-sticky, no owner taken
        assertEquals("StorageWait",w.observeRefused())
        CampaignControl.claimColdOwner(w.app) // first owner of the process
        assertVerdict(w,"control_row_unreadable")
        w.beginRestart(id);w.finishRestart(id)
        assertFalse(w.control.exists());assertFalse(w.pin().exists())
        w.request("applied",id)
        val fresh=w.epoch(w.get());assertNotEquals(first,fresh)
        assertTrue(w.control.exists());assertTrue(w.pin().exists())
        assertEquals(com.fentanest.app_file_storage.RestartGenesis.CONSUMED,w.genesisState(id))
        w.restart();assertEquals(fresh,w.epoch(w.get())) // the same ledger reopens
        w.restart();w.deleteFamily()
        assertEquals("BootstrapRequired",w.refused());assertEquals("BootstrapRequired",w.refused())
        assertEquals("recovering",w.observe().text("state"))
        assertEquals(RecoveryOrigin.NONE,w.journal()!!.origin) // routed like any lost family with history
    }
    @Test fun claimAfterThisProcessUsedTheControlIsRefused()=world {w ->
        w.get()
        assertEquals("control_already_open",assertThrows(RestartClaimRefused::class.java){CampaignControl.claimColdOwner(w.app)}.reason)
    }
    /** v4.3 F-1: the re-judge reuses the claim's owner; the reversed order (port first) takes the owner and the claim
     * then yields — that order can never apply a restart on the first start. */
    @Test fun claimFirstThenTheVerdictReusesTheOwnerAndTheReversedOrderRefusesTheClaim()=world {w ->
        w.boundLedger();w.request("requested")
        CampaignControl.claimColdOwner(w.app);val owner=ownerOf()
        assertVerdict(w,"not_eligible","healthy");assertSame(owner,ownerOf())
        w.restart();w.request("requested")
        assertVerdict(w,"not_eligible","healthy")
        assertThrows(RestartClaimRefused::class.java){CampaignControl.claimColdOwner(w.app)}
    }
    private fun ownerOf()=CampaignControl::class.java.getDeclaredField("owner").apply {isAccessible=true}.get(null)
    @Test fun requestedRefusesNonStickyAndAppliedOpensInTheSameProcess()=world {w ->
        w.boundLedger();w.request("requested")
        assertEquals("StorageWait",w.refused());assertEquals("StorageWait",w.observeRefused())
        assertNull(ownerOf()) // refused before the owner lock
        w.request("applied");assertNotNull(w.get())
    }
    @Test fun unreadableRequestRefusesBothEntriesButNotThePort()=world {w ->
        w.boundLedger();w.requestBytes("{")
        assertEquals("StorageWait",w.refused());assertEquals("StorageWait",w.observeRefused())
        assertVerdict(w,"not_eligible","healthy")
    }
    /** v4.3 F-2: a process whose recovery coordinator already exists is refused too (the check is the first thing in
     * the monitor, not inside `recovery ?: run`). */
    @Test fun recoverRefusesEvenWhenTheCoordinatorAlreadyExists()=world {w ->
        w.boundLedger();w.damageJson()
        assertEquals("awaiting_source",w.observe().text("phase"))
        w.request("requested");assertEquals("StorageWait",w.observeRefused())
        w.request(null);assertEquals("awaiting_source",w.observe().text("phase"))
    }
    /** K1 Q5: an unfinished userRestart move closes get()/recover() non-sticky; the port says quarantine_unfinished. */
    @Test fun unfinishedUserRestartMoveRefusesAndTheFinishedMoveOpens()=world {w ->
        w.boundLedger();CampaignControl.claimColdOwner(w.app)
        val id=java.util.UUID.randomUUID().toString();w.beginRestart(id)
        assertVerdict(w,"not_eligible","quarantine_unfinished")
        w.restart()
        assertEquals("StorageWait",w.refused());assertEquals("StorageWait",w.observeRefused())
        w.finishRestart(id);assertNotNull(w.get())
    }

    // ---- §2.5 one new-install rule ----

    /** After a completed restart and before any get(): observe and the port agree that this is a new install, and
     * observe does not pin the capture (that pin would carry the kept history and lock the next start out). */
    @Test fun afterACompletedRestartObservePortAndGetAgreeOnOneNewInstall()=world {w ->
        w.boundLedger();w.history();w.get();w.restart();w.garbleControlRow()
        val id=java.util.UUID.randomUUID().toString();w.request("requested",id)
        CampaignControl.claimColdOwner(w.app);w.beginRestart(id);w.finishRestart(id);w.request("applied",id)
        assertVerdict(w,"not_eligible","healthy")
        assertEquals("idle",w.observe().text("state"));assertFalse(w.pin().exists());assertNull(w.journal())
        w.restart() // observe ran, the process died before get(): still one new install
        assertEquals("idle",w.observe().text("state"));assertFalse(w.pin().exists())
        assertNotNull(w.get());assertTrue(w.pin().exists())
    }
    /** K1 Q1: an absent family with native history in the stored pin is not a new install for get() either — it
     * routes (non-sticky) exactly where observe plans it, instead of an unconditional genesis. */
    @Test fun lostFamilyWithHistoryRoutesStatusLikeObserveInsteadOfANewLedger()=world {w ->
        w.boundLedger();w.history();w.get();w.restart();w.deleteFamily()
        assertEquals("BootstrapRequired",w.refused());assertEquals("BootstrapRequired",w.refused())
        assertFalse(w.control.exists())
        assertEquals("recovering",w.observe().text("state"));assertEquals(RecoveryOrigin.NONE,w.journal()!!.origin)
    }
    @Test fun genuinelyNewInstallStillOpensDirectly()=world {w ->
        assertNotNull(w.get());assertTrue(w.control.exists())
    }

    // ---- D274-R1-BLANKS C (v2): one genesis per restart, an interrupted one continues ----

    private class Killed:RuntimeException()
    /** The restart's first genesis killed at every write (the bytes under the data root at that point, restored after
     * the process is gone): the next start makes exactly ONE genesis — no NONE plan, no adoption, the genesis record
     * ends `consumed`, and a later loss of the family is never a second genesis. */
    @Test fun theRestartsFirstGenesisKilledAtEveryWriteEndsInOneGenesis() {
        val points=listOf("after_open","synchronous")+CampaignLedger.tables.map {"table_$it"}+
            listOf("control_before_write","control_after_write","creation_committed")+RestartGenesisCutShapesTest.PIN_STEPS.keys
        val report=StringBuilder()
        for(point in points)world {w ->
            val id=w.restartApplied()
            var shape:Map<String,ByteArray>?=null
            fun kill():Nothing {shape=w.dataFiles();throw Killed()}
            when(point) {
                "after_open"->CampaignControl.afterOpenForTest={kill()}
                in RestartGenesisCutShapesTest.PIN_STEPS.keys->ControlRecoveryIo.processCutForTest={if(it==RestartGenesisCutShapesTest.PIN_STEPS.getValue(point))kill()}
                else->CampaignLedger.creationStepForTest={if(it==point)kill()}
            }
            try {runCatching {w.get()}}finally {CampaignControl.afterOpenForTest=null;CampaignLedger.creationStepForTest=null;ControlRecoveryIo.processCutForTest=null}
            w.restart();w.restoreData(shape ?: error("$point not reached"))
            val atKill=w.genesisState(id)
            val opened=runCatching {w.epoch(w.get())}
            val line="$point | genesisAtKill=$atKill | next get()=${opened.exceptionOrNull()?.let {(it as? ControlError)?.code ?: it.javaClass.simpleName} ?: "opened"} | journal=${w.journal()?.origin} | genesis=${w.genesisState(id)}"
            report.append(line+"\n")
            assertTrue(line,opened.isSuccess);assertNull(line,w.journal());assertTrue(line,w.pin().exists())
            assertEquals(line,com.fentanest.app_file_storage.RestartGenesis.CONSUMED,w.genesisState(id))
            assertFalse(line,TransferQuarantine.completeUserRestart(w.app))
            w.restart();assertEquals(line,opened.getOrThrow(),w.epoch(w.get())) // the same single ledger reopens
            w.restart();w.deleteFamily();assertEquals(line,"BootstrapRequired",w.refused()) // no second genesis
        }
        println("RESTART_GENESIS_CUTS\n$report")
    }
    /** The two CONSTRUCTED pre-commit shapes (not cuts: no seam exists inside openOrCreateDatabase) under a started
     * restart genesis continue to one genesis exactly like the measured shape. */
    @Test fun constructedPreCommitShapesUnderAStartedGenesisContinueToOneGenesis() {
        for(shape in listOf("zero_bytes","literal_catalog_tables_zero"))world {w ->
            val id=w.restartApplied();TransferQuarantine.markRestartGenesisStarted(w.app,id)
            if(shape=="zero_bytes")w.control.writeBytes(ByteArray(0))
            else SQLiteDatabase.openDatabase(w.control.path,null,SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS or SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING).use {it.rawQuery("PRAGMA user_version",null).use {c ->c.moveToFirst()}}
            assertVerdict(w,"not_eligible","healthy") // the port sees this restart's own genesis, not D228 input
            w.restart()
            val epoch=w.epoch(w.get());assertNull(shape,w.journal());assertTrue(shape,w.pin().exists())
            assertEquals(shape,com.fentanest.app_file_storage.RestartGenesis.CONSUMED,w.genesisState(id))
            w.restart();assertEquals(shape,epoch,w.epoch(w.get()))
        }
    }
    /** Mutation guard for the `started` condition: after a completed restart whose genesis never started, an
     * empty-shape family (not written by this restart's genesis) is NOT continued as one; it routes like D228 input. */
    @Test fun anEmptyShapeWithoutAStartedGenesisIsNotContinued()=world {w ->
        w.restartApplied()
        SQLiteDatabase.openOrCreateDatabase(w.control,null).use {it.rawQuery("SELECT 1",null).use {c ->c.moveToFirst()}} // android_metadata only
        assertEquals("Fault",w.refused()) // the ordinary D228-shape answer: its catalog has no control table
        assertFalse(w.pin().exists());assertTrue(w.control.exists())
        assertEquals("recovering",w.observe().text("state"));assertEquals(RecoveryOrigin.NONE,w.journal()!!.origin)
    }
    /** Mutation guard for `consumed` (decision C edge): after the restart's genesis was consumed, losing BOTH the
     * family and the pin leaves only the completed manifest — that is a phone with history, never a new install. */
    @Test fun familyAndPinBothLostAfterTheConsumedGenesisIsNotANewInstall()=world {w ->
        val id=w.restartApplied();assertNotNull(w.get())
        assertEquals(com.fentanest.app_file_storage.RestartGenesis.CONSUMED,w.genesisState(id))
        w.restart();w.deleteFamily();w.pin().delete()
        assertEquals("BootstrapRequired",w.refused());assertFalse(w.control.exists())
        assertVerdict(w,"not_eligible","control_family_lost")
    }
    /** A failed pin move (the rename refused) leaves nothing at the final name and is not sticky: the next call
     * writes the complete pin and opens. */
    @Test fun aFailedPinMoveIsRetriedNeverStickyNeverInPlace()=world {w ->
        w.boundLedger()
        val calls=com.fentanest.app_file_storage.NativeStorage.systemCallsForTest!!
        var refuse=true
        com.fentanest.app_file_storage.NativeStorage.systemCallsForTest=object:com.fentanest.app_file_storage.StorageSystemCalls by calls {
            override fun rename(from:File,to:File) {if(refuse && to.name=="native_origin_audit_v1.json")throw java.io.IOException("EXDEV");calls.rename(from,to)}
        }
        try {
            assertEquals("StorageWait",w.refused());assertFalse(w.pin().exists())
            assertEquals(emptyList<String>(),File(w.data,"no_backup/control-recovery-tmp").list()!!.toList()) // the staged copy is removed
            refuse=false
            assertNotNull(w.get());assertTrue(w.pin().exists())
        }finally {com.fentanest.app_file_storage.NativeStorage.systemCallsForTest=calls}
    }
    /** The pin is written once (first write wins): a later open never overwrites it. */
    @Test fun theStoredPinIsNeverOverwritten()=world {w ->
        w.boundLedger();w.get();val first=w.pin().readBytes()
        w.restart();w.history();w.get()
        assertArrayEquals(first,w.pin().readBytes())
        val audit=ControlRecoveryOriginAudit(ControlRecoveryIo(w.app,w.root){})
        val kept=audit.store(audit.load()!!.copy(legacyRow="v275_never_bound"))
        assertNull(kept.legacyRow);assertArrayEquals(first,w.pin().readBytes())
    }

    // ---- the verdict port (§1.2, §1.2.2) ----

    @Test fun openOrdinaryInstanceAnswersFromItsRowWithoutAnyCopy()=world {w ->
        w.boundLedger();w.get();val before=w.listing()
        assertVerdict(w,"not_eligible","healthy");assertEquals(before,w.listing())
    }
    @Test fun resetWithoutWorkflowFromTheOpenInstanceAndFromFiles()=world {w ->
        w.boundLedger();w.controlBody {put("resetState","InProgress");remove("resetTargetUuid")}
        assertVerdict(w,"reset_without_workflow")
        w.restart();w.get();assertVerdict(w,"reset_without_workflow")
    }
    /** §1.2.2-3/5: copies only under cacheDir/restart-probe (0 left), none at the root; the family, journal and pin
     * keep size, mtime and bytes; copies a dead port left are swept first. */
    @Test fun portWritesNothingOfTheFamilyAndCleansItsOwnCopies()=world {w ->
        w.boundLedger();w.damageJson();w.observe();w.restart()
        w.cacheProbe.mkdirs();File(w.cacheProbe,"campaign_control_probe-${uuid()}.db").writeText("dead")
        val names=arrayOf("campaign_control_v1.db","campaign_control_v1.db-journal","campaign_control_recovery_v1.json","native_origin_audit_v1.json")
        val before=w.facts(*names)
        w.eligibility()
        assertEquals(before,w.facts(*names))
        assertEquals(emptyList<String>(),w.cacheProbe.list()!!.toList())
        assertTrue(w.root.list()!!.none {it.startsWith("campaign_control_probe-")})
    }
    @Test fun controlRowUnreadable()=world {w -> w.boundLedger();w.garbleControlRow();assertVerdict(w,"control_row_unreadable")}
    @Test fun mainAbsentWithSidecarsIsTheSameAsAnUnreadableRow()=world {w ->
        w.boundLedger();w.control.delete();File(w.root,"campaign_control_v1.db-journal").writeText("x")
        assertVerdict(w,"control_row_unreadable")
    }
    @Test fun unsupportedSchema()=world {w -> w.boundLedger();w.controlBody {put("schemaVersion",9)};assertVerdict(w,"not_eligible","unsupported_schema")}
    /** V4-1 mutation: a copy that cannot be written is not the original's damage. */
    @Test fun copyWriteFailureIsUnreadableNeverControlRowUnreadable()=world {w ->
        w.boundLedger();w.cacheProbe.mkdirs();assertTrue(w.cacheProbe.setWritable(false))
        assertVerdict(w,"unreadable","probe_io_failed")
    }
    @Test fun originalChangedWhileCopyingIsUnreadable()=world {w ->
        w.boundLedger()
        ControlRecoveryIo.processCutForTest={if(it=="probe_after_copy")w.control.appendBytes(ByteArray(4096))}
        assertVerdict(w,"unreadable","probe_changed_while_reading")
    }
    @Test fun unknownControlNameIsLineageUnclassified()=world {w ->
        w.boundLedger();File(w.root,"campaign_control_unknown").writeText("x")
        assertVerdict(w,"unreadable","lineage_unclassified")
    }
    @Test fun unreadableJournal()=world {w ->
        w.boundLedger();File(w.root,"campaign_control_recovery_v1.json").writeText("{")
        assertVerdict(w,"unreadable","journal_unreadable")
    }
    @Test fun unboundDamageWithoutAndWithAPlan()=world {w ->
        SQLiteDatabase.openOrCreateDatabase(w.control,null).use {db ->db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000000L})}
        w.damageJson();assertVerdict(w,"unbound_damage")
        w.observe();w.restart();assertNotNull(w.journal());assertVerdict(w,"unbound_damage")
    }
    @Test fun inProgressPlanGivesItsPhaseAndBound()=world {w ->
        val d=w.boundLedger();w.damageJson();w.observe();w.restart()
        assertVerdict(w,"not_eligible","recovery_in_progress","awaiting_source",d)
    }
    @Test fun inProgressPlanWithATamperedArchiveIsAMismatch()=world {w ->
        w.boundLedger();w.damageJson();w.observe();w.restart()
        val saved=w.root.listFiles()!!.single {it.name.startsWith("campaign_control_v1.db.corrupt.")}
        saved.appendBytes(byteArrayOf(1))
        assertVerdict(w,"not_eligible","archive_or_candidate_mismatch")
    }
    private fun notice(w:World,session:NativeCompletionSession,action:String,last:JSONObject,bound:String)=CampaignControl.recover(w.app,session,obj("protocol" to 2,"action" to action,
        "sessionId" to session.sessionId,"recoveryId" to last.text("recoveryId"),"challenge" to last.text("challenge"),"candidateEpoch" to last.text("candidateEpoch"),
        "sourceCheckId" to last.text("sourceCheckId"),"sourceRevision" to uuid(),"program" to RecoveryProgram(RecoveryProgramKind.BOOTSTRAP,bound,null,null,null,null).json(),
        "sourceEvidence" to obj("kind" to "verified_control_only")))
    /** Answer (b): a gated recovery candidate open in this process answers from the journal (read only). */
    @Test fun openGatedRecoveryCandidateAnswersFromTheJournal()=world {w ->
        val d=w.boundLedger();w.damageJson();val session=NativeCompletionSession.engine()
        val verified=notice(w,session,"sourceVerified",w.observe(session),d)
        assertEquals("awaiting_pending",verified.text("phase"));assertNotNull(CampaignControl.recoveryInstance())
        val before=w.listing()
        assertVerdict(w,"not_eligible","recovery_in_progress","awaiting_pending",d);assertEquals(before,w.listing())
    }
    /** D303: damage over a completed recovery is the damaged-after-recovery target, never `healthy`. */
    @Test fun damageAfterACompletedRecovery()=world {w ->
        val d=w.boundLedger();w.damageJson();val session=NativeCompletionSession.engine()
        assertEquals("approved",notice(w,session,"pendingResolved",notice(w,session,"sourceVerified",w.observe(session),d),d).text("phase"))
        w.restart();w.get();w.restart();w.damageJson()
        assertVerdict(w,"damaged_after_recovery")
    }
    /** O2 report check 2: the publish stage's own SQLite pair names are known native lineage, not unclassified. */
    @Test fun publishStagePairNamesAreClassifiedLineage()=world {w ->
        w.boundLedger()
        val io=ControlRecoveryIo(w.app,w.root){}
        fun unclassified()=ControlRecoveryInventory(w.app,io,ControlRecoveryProbe(io).inspect()).capture().json().getJSONObject("sources").getString("native.unclassified")
        assertEquals("absent",unclassified())
        File(w.root,"campaign_control_v1.db.publish-stage-wal").writeText("x")
        assertEquals("absent",unclassified())
        assertTrue("no_backup/campaign_control_v1.db.publish-stage-wal" in RestartControlPortImpl.lineage(w.app))
        File(w.root,"campaign_control_v1.db.publish-stagex").writeText("x")
        assertEquals("malformed",unclassified())
    }
    /** Sonnet K1-FIX2 review P3-2: the history reader's own quarantine question (via the shared status): a control
     * archive manifest nobody can parse is `malformed` history, never absent or present. */
    @Test fun anUnparsableControlManifestIsMalformedHistory()=world {w ->
        w.boundLedger()
        val io=ControlRecoveryIo(w.app,w.root){}
        fun history()=ControlRecoveryInventory(w.app,io,ControlRecoveryProbe(io).inspect()).capture().json().getJSONObject("sources").getString("file.control_history")
        assertEquals("absent",history())
        File(w.root,"campaign_control_v1.db.quarantine-${uuid()}.manifest.json").writeText("{\"format\":1}")
        assertEquals("malformed",history())
    }
    /** The same reader when every manifest parses on its own but OWNER's directory status is blocked (an archived
     * part of a completed move is gone): only the shared status sees it, and the history is `malformed`. */
    @Test fun aParsableManifestWhoseArchiveIsIncompleteIsMalformedHistory()=world {w ->
        w.boundLedger();w.damageJson();w.observe();w.restart()
        File(w.root,"campaign_control_recovery_v1.json").delete() // only the archive move's own records remain
        val io=ControlRecoveryIo(w.app,w.root){}
        w.root.listFiles()!!.first {it.name.startsWith("campaign_control_v1.db.corrupt.")}.delete()
        assertEquals("blocked_manifest",ControlFamilyVerdict.quarantineStatus(w.app))
        assertEquals("malformed",ControlRecoveryInventory(w.app,io,ControlRecoveryProbe(io).inspect()).capture().json().getJSONObject("sources").getString("file.control_history"))
    }
    @Test fun emptyShapeFileIsLegacyAdoption()=world {w ->
        w.control.writeBytes(ByteArray(0));assertVerdict(w,"not_eligible","legacy_adoption_in_progress")
    }

    // ---- new reasons (D274-R1-BLANKS A①, D): NOT_IMPLEMENTED until OWNER's closed lists carry them (D274-O5) ----

    @Test fun controlOnlyDamageBeforeAnyPlanIsRecoveryPending()=world {w ->
        w.boundLedger();w.damageJson();assertVerdict(w,"not_eligible","recovery_pending")
    }
    @Test fun invalidControlArchiveManifestIsQuarantineManifestInvalid()=world {w ->
        w.boundLedger();File(w.root,"campaign_control_v1.db.quarantine-${uuid()}.manifest.json").writeText("{\"format\":1}")
        assertVerdict(w,"unreadable","quarantine_manifest_invalid")
    }
    /** ③ (D320): the control family is gone, no journal, native history remains — not a restart target. */
    @Test fun familyLostWithHistoryIsControlFamilyLost()=world {w ->
        w.boundLedger();w.history();w.get();w.restart();w.deleteFamily()
        assertVerdict(w,"not_eligible","control_family_lost")
    }
}
