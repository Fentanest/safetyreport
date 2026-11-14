package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignLedgerTest {
    private lateinit var file:File
    private lateinit var db:SQLiteDatabase
    private lateinit var l:CampaignLedger
    private val engine=uuid()
    private val other=uuid()
    private val database=uuid()
    private var clock=1000000L
    private var ownerAlive=true
    @Before fun setup() {
        file=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"test-control-${uuid()}.db")
        db=SQLiteDatabase.openOrCreateDatabase(file,null)
        l=CampaignLedger(db,uuid(),{clock},{clock},{ownerAlive})
        bind()
    }
    @After fun cleanup(){if(db.isOpen)db.close();file.delete()}
    private fun bind() {
        val b=call("beginBootstrap")
        call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)
    }
    private fun args(vararg fields:Pair<String,Any?>):JSONObject {
        val s=l.observe(engine)
        return obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),*fields)
    }
    private fun call(m:String,vararg fields:Pair<String,Any?>):JSONObject {
        val a=if(m=="beginBootstrap")obj("protocol" to 1,"requestId" to uuid()) else args(*fields)
        return l.call(m,a,engine)
    }
    private fun row(table:String,id:String):JSONObject?=db.rawQuery("SELECT body FROM $table WHERE id=?",arrayOf(id)).use {if(it.moveToFirst())JSONObject(it.getString(0))else null}
    private fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getInt(0)}
    private fun driver():String {
        val h=call("enterOrCoalesceDriver","dbUuid" to database).text("handle")
        assertTrue(call("enterUnit","handle" to h).flag("grant"));return h
    }
    private fun unit(h:String=driver(),covered:Boolean=true):String {
        val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-R","covered" to covered).text("handle")
        call("enterUnit","handle" to u);return u
    }
    private fun stop(ttl:Long=30000):JSONObject=call("acquireStop","ownerId" to "owner","ttlMs" to ttl)
    private fun bargs(b:JSONObject)=arrayOf<Pair<String,Any?>>("barrierId" to b.text("barrierId"),"ownerId" to "owner","generation" to b.number("generation"))
    private fun plan(h:String,semantic:String="At",due:Long=clock+1000,finish:Boolean=false):JSONObject {
        val p=call("acquirePlanner","handle" to h)
        val a=mutableListOf<Pair<String,Any?>>("handle" to h,"dbUuid" to database,"semantic" to semantic,"sampleNowMs" to clock,"constraints" to obj("batteryNotLow" to false))
        if(semantic=="At")a.add("absDueMs" to due)
        if(finish){a.add("sampleRevision" to p.number("sampleRevision"));a.add("resourcesEnded" to true)}
        return call(if(finish)"finishDriverWithPlan" else "publishPlan",*a.toTypedArray())
    }
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    @Test fun normalWriteStopDrainAndActualEnd() {
        val h=driver();val u=unit(h)
        val p=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId")
        assertTrue(call("enterWrite","permitId" to p).flag("grant"))
        val business=SQLiteDatabase.create(null);business.execSQL("CREATE TABLE business(x)")
        val b=stop();assertEquals("Timeout",call("drain",*bargs(b)).text("code"))
        business.beginTransaction();business.execSQL("INSERT INTO business VALUES(1)");business.setTransactionSuccessful();business.endTransaction()
        assertEquals(1,business.rawQuery("SELECT count(*) FROM business",null).use {it.moveToFirst();it.getInt(0)});business.close()
        call("actualTxnEnd","permitId" to p)
        assertEquals("Fenced",row("participant",u)!!.text("state"))
        assertEquals("DrainedFenced",call("drain",*bargs(b)).text("code"))
        assertEquals("Stopped",call("beginWrite","handle" to u,"dbUuid" to database).text("code"))
        assertEquals("Busy",call("end","handle" to h).text("code"))
        call("end","handle" to u);call("end","handle" to h)
        assertEquals("Drained",call("drain",*bargs(b)).text("code"))
    }
    @Test fun reservedAndUnusedWriteAreRevokedBeforeEnter() {
        val h=driver();val u=unit(h)
        val p=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId")
        val pending=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-M2","covered" to true).text("handle")
        stop()
        assertFalse(call("enterWrite","permitId" to p).flag("grant"))
        assertEquals("Closed",row("permit",p)!!.text("state"))
        assertEquals("Ended",call("enterUnit","handle" to pending).text("code"))
        assertEquals("Stopped",call("enterOrCoalesceDriver","dbUuid" to database).text("code"))
    }
    @Test fun responseLossCannotIssueSecondBodyOrTransactionGrant() {
        val h=call("enterOrCoalesceDriver","dbUuid" to database).text("handle")
        val enter=args("handle" to h)
        assertTrue(l.call("enterUnit",enter,engine).flag("grant"))
        assertFalse(l.call("enterUnit",enter,engine).flag("grant"))
        assertFalse(call("enterUnit","handle" to h).flag("grant"))
        val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId")
        val w=args("permitId" to p)
        assertTrue(l.call("enterWrite",w,engine).flag("grant"))
        assertFalse(l.call("enterWrite",w,engine).flag("grant"))
        error("Invalid"){l.call("actualTxnEnd",w,engine)}
    }
    @Test fun inUseProtectedSurvivesExpiryAndBlocksTakeover() {
        val b=stop(1000)
        val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "personal_destructive").text("permitId")
        assertTrue(call("enterProtected","permitId" to p).flag("grant"))
        clock+=1001
        assertEquals("Busy",stop().text("code"));assertEquals("Busy",call("releaseStop",*bargs(b)).text("code"))
        assertEquals("Stopped",call("enterOrCoalesceDriver","dbUuid" to database).text("code"))
        call("closeProtected","permitId" to p)
        val next=stop();assertNotEquals(b.text("barrierId"),next.text("barrierId"))
        assertTrue(next.number("generation")>b.number("generation"))
    }
    @Test fun unusedProtectedExpiresAndCannotStartAfterTakeover() {
        val b=stop(1000)
        val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "personal_destructive").text("permitId")
        clock+=1001;stop()
        assertFalse(call("enterProtected","permitId" to p).flag("grant"))
        error("InvalidTransition"){call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset")}
    }
    @Test fun fencedDoesNotAuthorizeDestructionOrReset() {
        driver();val b=stop()
        assertEquals("DrainedFenced",call("drain",*bargs(b)).text("code"))
        for(k in listOf("personal_destructive","db_reset")) assertEquals("Busy",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to k).text("code"))
        assertEquals("Granted",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "community_prepare").text("code"))
    }
    @Test fun uncoveredRemainsActiveAndDetachNeverProvesDeath() {
        val h=driver();val u=unit(h,false);l.detached(engine);val b=stop()
        clock+=999999
        assertEquals("Running",row("participant",u)!!.text("state"))
        val notice=call("heartbeat","handle" to u)
        assertEquals("Revoking",notice.text("code"));assertTrue(notice.flag("cancelRequested"))
        assertEquals("Busy",call("end","handle" to h).text("code"))
        val next=stop();assertEquals("Timeout",call("drain",*bargs(next)).text("code"))
        assertNotNull(b)
    }
    @Test fun foreignEngineAndOldDbCannotAlterObligations() {
        val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId")
        error("Foreign"){l.call("actualTxnEnd",args("permitId" to p),other)}
        error("Stale"){call("beginWrite","handle" to h,"dbUuid" to uuid())}
        assertEquals("Granted",row("permit",p)!!.text("state"))
    }
    @Test fun resetRequiresProtectionAndOldDbCloseRemainsPossible() {
        val old=driver();call("end","handle" to old)
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("permitId")
        call("enterProtected","permitId" to p);val newDb=uuid()
        call("dbResetBegin","permitId" to p,"newDbUuid" to newDb)
        error("StorageWait"){call("enterOrCoalesceDriver","dbUuid" to database)}
        call("dbResetComplete","permitId" to p,"newDbUuid" to newDb)
        call("closeProtected","permitId" to p);call("end","handle" to old);call("releaseStop",*bargs(b))
        assertEquals(newDb,l.observe(engine).text("boundDbUuid"))
        error("Stale"){call("enterOrCoalesceDriver","dbUuid" to database)}
    }
    @Test fun writeFailureRollsBackIntentSequenceAndDeliveryTogether() {
        val h=driver();call("acquirePlanner","handle" to h)
        val before=row("control","1")!!.number("nextSeq")
        db.execSQL("CREATE TRIGGER fail_delivery BEFORE INSERT ON delivery BEGIN SELECT RAISE(ABORT,'injected'); END")
        error("Fault"){plan(h)}
        assertEquals(before,row("control","1")!!.number("nextSeq"));assertEquals(0,count("intent"));assertEquals(0,count("delivery"))
        error("Fault"){l.observe(engine)}
    }
    @Test fun onlyRealNewProcessBootstrapClosesOldInUseAndPreservesDue() {
        val h=driver();val t=plan(h).getJSONObject("ticket");val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId")
        call("enterWrite","permitId" to p);l.deliveryForApply(t.number("seq").toString())
        val epoch=l.observe(engine).text("ledgerEpoch");val oldProcess=l.processEpoch
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        assertNull(row("permit",p));assertNull(row("participant",h))
        assertTrue(row("control","1")!!.getJSONObject("lastRecovery").number("permits")>0)
        assertTrue(row("control","1")!!.getJSONObject("lastRecovery").number("participants")>0)
        assertEquals(epoch,l.observe(engine).text("ledgerEpoch"));assertNotEquals(oldProcess,l.processEpoch)
        error("StorageWait"){call("enterOrCoalesceDriver","dbUuid" to database)}
        bind();assertEquals(t.number("absDueMs"),l.deliveryForApply(t.number("seq").toString())!!.number("absDueMs"))
    }
    @Test fun claimBeforeAppliedNeverRegressesOrReenqueues() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");val id=t.number("seq").toString()
        l.deliveryForApply(id);val claimed=l.claim(t,other);assertEquals("Reserved",claimed.text("code"))
        l.applied(id);assertEquals("Claimed",row("delivery",id)!!.text("state"))
        assertEquals("AlreadyClaimed",l.claim(t,engine).text("code"));assertNull(l.deliveryForApply(id))
        assertEquals(0,l.observe(engine).getInt("pendingEffects"))
    }
    @Test fun readyNormalizationAndAtomicFinishAllowNextDriverImmediately() {
        val h=driver();val t=plan(h,"Ready",finish=true).getJSONObject("ticket")
        val r=l.claim(t,other);assertEquals("Reserved",r.text("code"))
        assertEquals("Ended",row("participant",h)!!.text("state"))
        assertEquals(r.text("handle"),row("control","1")!!.text("activeDriver"))
        call("end","handle" to h)
        assertEquals(r.text("handle"),row("control","1")!!.text("activeDriver"))
    }
    @Test fun sameReadyNowAndRequestReplayDoNotIssueNewTicket() {
        val h=driver();val first=plan(h,"Ready").getJSONObject("ticket");clock+=5000
        val second=plan(h,"Ready").getJSONObject("ticket")
        assertEquals(first.number("seq"),second.number("seq"));assertEquals(first.number("absDueMs"),second.number("absDueMs"))
        assertEquals(1,count("intent"));assertEquals(1,count("delivery"))
    }
    @Test fun queryFailureIsNotAbsenceAndRetryGateDoesNotSlide() {
        val h=driver();val t=plan(h).getJSONObject("ticket");val id=t.number("seq").toString();var posts=0
        val bad=object:CampaignWork{override fun observe(t:JSONObject):CampaignWorkState=throw IllegalStateException("unknown");override fun enqueueKeep(t:JSONObject){posts++}}
        CampaignDeliveryAdapter(l,bad).repair(id)
        val at=row("delivery",id)!!.number("retryAfterMs");clock+=1
        CampaignDeliveryAdapter(l,bad).repair(id)
        assertEquals(at,row("delivery",id)!!.number("retryAfterMs"));assertEquals(0,posts)
    }
    @Test fun appliedResponseLossAndWmTerminalUseSameAbsoluteIntent() {
        val h=driver();val t=plan(h).getJSONObject("ticket");val id=t.number("seq").toString();var posts=0;var live=false
        val work=object:CampaignWork{override fun observe(t:JSONObject)=if(live)CampaignWorkState.LIVE else CampaignWorkState.ABSENT;override fun enqueueKeep(t:JSONObject){posts++;live=true}}
        repeat(3){CampaignDeliveryAdapter(l,work).repair(id)}
        assertEquals(1,posts);assertEquals(0,l.observe(engine).getInt("pendingEffects"))
        clock=t.number("absDueMs")+1
        val next=l.terminalUndelivered(id)!!
        assertTrue(next.number("seq")>t.number("seq"));assertNotEquals(next.text("requestUuid"),t.text("requestUuid"));assertEquals(t.text("intentId"),next.text("intentId"));assertEquals(t.number("absDueMs"),next.number("absDueMs"))
    }
    @Test fun wmAwaitDoesNotHoldLedgerAndLateEffectCannotOverwriteNewPlan() {
        val h=driver();val t=plan(h).getJSONObject("ticket");val id=t.number("seq").toString()
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val work=object:CampaignWork{override fun observe(t:JSONObject)=CampaignWorkState.ABSENT;override fun enqueueKeep(t:JSONObject){entered.countDown();assertTrue(release.await(5,TimeUnit.SECONDS))}}
        val thread=Thread {CampaignDeliveryAdapter(l,work).repair(id)};thread.start();assertTrue(entered.await(5,TimeUnit.SECONDS))
        val concurrent=CampaignDeliveryAdapter(l,work).repair(id)
        assertEquals("Busy",concurrent);assertEquals("Busy",campaignDeliveryResult(listOf(concurrent)))
        assertEquals(1,l.observe(engine).getInt("pendingEffects"))
        val latest=plan(h,"None",finish=true).text("intentId")
        release.countDown();thread.join(5000);assertFalse(thread.isAlive)
        assertEquals("Retired",row("delivery",id)!!.text("state"));assertEquals(latest,row("control","1")!!.text("currentIntent"))
    }
    @Test fun evaluationRevisionRaceKeepsDriverAndFixedDue() {
        val h=driver();val p=call("acquirePlanner","handle" to h)
        val event=uuid();call("requestEvaluation","dbUuid" to database,"eventId" to event)
        val due=l.observe(engine).number("evaluationDueMs");clock+=100
        call("requestEvaluation","dbUuid" to database,"eventId" to event)
        assertEquals(due,l.observe(engine).number("evaluationDueMs"))
        val r=call("finishDriverWithPlan","handle" to h,"dbUuid" to database,"semantic" to "None","sampleNowMs" to clock,"constraints" to obj("batteryNotLow" to false),"sampleRevision" to p.number("sampleRevision"),"resourcesEnded" to true)
        assertEquals("RetryPlan",r.text("code"));assertEquals("Running",row("participant",h)!!.text("state"))
    }
    @Test fun noProgressOutcomeAndObserveNeverMoveRetryAt() {
        val u=unit();call("end","handle" to u);val id=uuid()
        val a=arrayOf<Pair<String,Any?>>("handle" to u,"workIdentity" to "attempt-1","outcomeId" to id,"outcome" to "NoProgress","nowMs" to clock)
        val first=call("recordUnitOutcome",*a);clock+=10000
        val second=call("recordUnitOutcome",*a)
        assertEquals(first.number("retryAtMs"),second.number("retryAtMs"));assertEquals(1L,second.number("noProgressCount"))
    }
    @Test fun ownerLossAndOverflowAreStickyFaultNotFreshLedger() {
        val epoch=l.observe(engine).text("ledgerEpoch");ownerAlive=false
        error("Fault"){l.observe(engine)};ownerAlive=true;error("Fault"){l.observe(engine)}
        assertEquals(epoch,row("control","1")!!.text("ledgerEpoch"))
    }
    @Test fun sequenceOverflowNeverWrapsOrCreatesPartialIntent() {
        val h=driver();val c=row("control","1")!!.put("nextSeq",Long.MAX_VALUE)
        db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
        error("Fault"){plan(h)};assertEquals(0,count("intent"));assertEquals(0,count("delivery"))
    }
    @Test fun lostLedgerGetsNewEpochAndRejectsOldToken() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");val epoch=t.text("ledgerEpoch")
        db.close();assertTrue(file.delete());db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        assertNotEquals(epoch,l.observe(engine).text("ledgerEpoch"));assertEquals("RejectedObsolete",l.claim(t,other).text("code"))
    }
    @Test fun unsupportedAndMalformedCallsHaveNoRowsOrEffects() {
        val before=count("operation_receipt")
        for(m in listOf("wakeIssue","wakeSubmit","wakeAck","unresolved"))error("Unsupported"){l.call(m,args(),engine)}
        error("Invalid"){l.call("acquireStop",args("ownerId" to "owner","ttlMs" to "1000"),engine)}
        assertEquals(before,count("operation_receipt"));assertEquals(0,count("barrier"));assertEquals(0,count("delivery"))
    }
    private fun rollbackAt(table:String) {
        val h=driver();call("acquirePlanner","handle" to h)
        val before=row("control","1")!!.number("nextSeq")
        db.execSQL("CREATE TRIGGER injected_failure BEFORE INSERT ON $table BEGIN SELECT RAISE(ABORT,'injected'); END")
        val a=args("handle" to h,"dbUuid" to database,"semantic" to "Ready","sampleNowMs" to clock,"constraints" to obj("batteryNotLow" to false))
        error("Fault"){l.call("publishPlan",a,engine)}
        assertEquals(before,row("control","1")!!.number("nextSeq"));assertEquals(0,count("intent"));assertEquals(0,count("delivery"))
        error("Fault"){l.call("publishPlan",a,engine)}
    }
    @Test fun intentInsertFailureHasNoSequenceOnlyState(){rollbackAt("intent")}
    @Test fun sequenceWriteFailureHasNoPartialIntent(){rollbackAt("control")}
    @Test fun receiptCommitFailureCannotReturnAnUntrackedPublication(){rollbackAt("operation_receipt")}
    @Test fun bootstrapFirstGrantOnlyAndSingleProcessIncarnation() {
        val first=l.observe(engine);val second=l.observe(other)
        assertEquals(first.text("processIncarnation"),second.text("processIncarnation"));assertEquals(l.processEpoch,first.text("processIncarnation"))
        assertNotEquals(first.text("engineId"),second.text("engineId"))
        error("InvalidTransition"){call("beginBootstrap")}
    }
    @Test fun stopConsumesArrivalWithoutAnEngineGrantAndKeepsEvaluation() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");stop()
        val r=l.claim(t,other);assertEquals("Stopped",r.text("code"));assertFalse(r.flag("grant"))
        assertEquals("Finished",row("delivery",t.number("seq").toString())!!.text("state"))
        assertFalse(row("control","1")!!.has("activeDriver"));assertTrue(l.observe(engine).flag("needsEvaluation"))
    }
    @Test fun currentDriverCoalescesDeliveryAndLateEndCannotClearNextDriver() {
        val h=driver();val t=plan(h).getJSONObject("ticket")
        assertEquals("Coalesced",l.claim(t,other).text("code"));assertEquals(h,row("control","1")!!.text("activeDriver"))
        call("end","handle" to h);val next=driver();call("end","handle" to h)
        assertEquals(next,row("control","1")!!.text("activeDriver"))
    }
    @Test fun actualOldDbTransactionCloseAllowedDuringUnexpectedReset() {
        val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        call("dbResetObserved","handle" to h,"observedDbUuid" to uuid())
        assertEquals("InUse",row("permit",p)!!.text("state"));call("actualTxnEnd","permitId" to p)
        assertEquals("Closed",row("permit",p)!!.text("state"));assertEquals("Fenced",row("participant",h)!!.text("state"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"));assertEquals("InProgress",l.observe(engine).text("resetState"))
    }
    @Test fun finishedClaimIsNotReplayedAfterProcessRestart() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");val r=l.claim(t,other)
        assertEquals("Reserved",r.text("code"));db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null)
        l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        assertNull(row("delivery",t.number("seq").toString()))
        assertEquals("RejectedObsolete",l.claim(t,engine).text("code"));assertNull(l.deliveryForApply(t.number("seq").toString()))
    }
    @Test fun applyingBeforeEnqueueRestartsWithSameUuidAndOverdueTarget() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");val id=t.number("seq").toString()
        l.deliveryForApply(id);db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);clock+=999999
        l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        val again=l.deliveryForApply(id)!!
        assertEquals(t.text("requestUuid"),again.text("requestUuid"));assertEquals(t.number("absDueMs"),again.number("absDueMs"));assertTrue(again.number("absDueMs")<clock)
    }

    @Test fun stoppedWorkerKeepsEngineAndPermitUntilRealResourcesFinish() {
        val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        var destroyed=0;val trace=mutableListOf<String>()
        val life=CampaignBodyLifetime({call("revoke","handle" to h)},{call("end","handle" to h)},{destroyed++;trace.add("destroy")})
        life.stopped();assertEquals(0,destroyed);assertEquals("InUse",row("permit",p)!!.text("state"))
        assertFalse(life.resourcesEnded());assertEquals(0,destroyed)
        call("actualTxnEnd","permitId" to p);assertTrue(life.resourcesEnded {trace.add("reply")});assertEquals(1,destroyed)
        assertEquals(listOf("reply","destroy"),trace)
        life.stopped();assertTrue(life.resourcesEnded());assertEquals(1,destroyed)
    }
    @Test fun enqueueReturnLostThenRestartFindsWorkWithoutAnotherPost() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");val id=t.number("seq").toString();var posts=0;var live=false
        val work=object:CampaignWork {
            override fun observe(t:JSONObject)=if(live)CampaignWorkState.LIVE else CampaignWorkState.ABSENT
            override fun enqueueKeep(t:JSONObject){posts++;live=true;throw IllegalStateException("receipt lost")}
        }
        assertEquals("ScheduleWait",CampaignDeliveryAdapter(l,work).repair(id));db.close()
        clock+=30001;db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        assertEquals("Applied",CampaignDeliveryAdapter(l,work).repair(id));assertEquals(1,posts)
        assertEquals(0,l.observe(engine).getInt("pendingEffects"));assertEquals(t.number("absDueMs"),l.deliveryForApply(id)!!.number("absDueMs"))
    }
    @Test fun resetKillWindowCannotBindWrongUuidOrAdmitBeforeBootstrapEnds() {
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("permitId")
        call("enterProtected","permitId" to p);val target=uuid();call("dbResetBegin","permitId" to p,"newDbUuid" to target)
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        val capability=call("beginBootstrap").text("capability")
        error("StorageWait"){call("bootstrapDbVerified","capability" to capability,"dbUuid" to database)}
        error("StorageWait"){call("enterOrCoalesceDriver","dbUuid" to target)}
        call("bootstrapDbVerified","capability" to capability,"dbUuid" to target)
        assertEquals(target,l.observe(engine).text("boundDbUuid"));assertNull(row("permit",p))
    }
    @Test fun bootstrapReturnLostIsObservationAndCannotGrantAnotherEngine() {
        db.close();assertTrue(file.delete());db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        val a=obj("protocol" to 1,"requestId" to uuid());val first=l.call("beginBootstrap",a,engine)
        assertTrue(first.flag("grant"));assertFalse(l.call("beginBootstrap",a,engine).flag("grant"))
        assertEquals("Busy",l.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),other).text("code"))
        error("StorageWait"){call("drain","barrierId" to uuid(),"ownerId" to "owner","generation" to 1L)}
    }

    @Test fun foregroundBootstrapEndIsBoundToTheOriginalCapabilityAndEpochs() {
        // New process with a bound DB (Recovering): the foreground owner fails its bootstrap I/O and ends it.
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        assertEquals("Recovering",l.observe(engine).text("health"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"))
        fun begin(e:String)=l.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),e)
        val s0=l.observe(engine)
        fun endArgs(capability:String,request:String=uuid(),process:String=s0.text("processEpoch"))=
            obj("protocol" to 1,"requestId" to request,"ledgerEpoch" to s0.text("ledgerEpoch"),"processEpoch" to process,"capability" to capability)
        fun end(e:String,capability:String,request:String=uuid())=l.call("bootstrapActualEnd",endArgs(capability,request),e)
        val first=begin(engine);val capA=first.text("capability")
        assertTrue(first.flag("grant"))
        assertEquals("Busy",begin(engine).text("code"))
        assertEquals("Busy",begin(other).text("code"))
        // another engine cannot end it; a different capability id changes nothing either. Both only confirm "gone".
        assertEquals("Ended",end(other,capA).text("code"))
        assertEquals("Busy",begin(engine).text("code"))
        assertEquals("Ended",end(engine,uuid()).text("code"))
        assertEquals("Busy",begin(engine).text("code"))
        // the owner's own capability: removed, nothing bound or created, still Recovering
        val rid=uuid()
        assertEquals("Ended",end(engine,capA,rid).text("code"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"))
        assertEquals("Recovering",l.observe(engine).text("health"))
        val again=begin(engine);val capB=again.text("capability")
        assertTrue(again.flag("grant"))
        // the SAME request re-sent later (lost reply / late arrival) is a receipt replay: B is untouched
        val replay=l.call("bootstrapActualEnd",endArgs(capA,rid),engine)
        assertEquals("Ended",replay.text("code"))
        assertEquals("Busy",begin(engine).text("code"))
        // a re-sent old end with a FRESH requestId and capability A also cannot remove B
        assertEquals("Ended",end(engine,capA).text("code"))
        assertEquals("Busy",begin(engine).text("code"))
        // identity: the original process epoch is checked, never rewritten
        error("Stale"){l.call("bootstrapActualEnd",endArgs(capB,uuid(),uuid()),engine)}
        assertEquals("Busy",begin(engine).text("code"))
        // the old capability is gone and cannot verify; B can
        error("Foreign"){call("bootstrapDbVerified","capability" to capA,"dbUuid" to database)}
        call("bootstrapDbVerified","capability" to capB,"dbUuid" to database)
        assertEquals("Ready",l.observe(engine).text("health"))
        // a Ready ledger is untouched by a late end
        assertEquals("Ended",end(engine,capB).text("code"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"))
        assertEquals("Ready",l.observe(engine).text("health"))
        // the capability argument is required and must be a UUID
        error("Invalid"){l.call("bootstrapActualEnd",obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s0.text("ledgerEpoch"),"processEpoch" to s0.text("processEpoch")),engine)}
        error("Invalid"){end(engine,"not-a-uuid")}
    }

    private fun fillReceiptsToCapacity() {
        db.beginTransaction()
        try {
            val insert=db.compileStatement("INSERT INTO operation_receipt(id,body) VALUES(?,?)")
            try {
                repeat(20000-count("operation_receipt")) {
                    val id=uuid();insert.bindString(1,id)
                    insert.bindString(2,obj("id" to id,"digest" to "retained","processEpoch" to l.processEpoch,
                        "engineId" to engine,"result" to obj("code" to "Ended","grant" to false)).toString())
                    insert.executeInsert();insert.clearBindings()
                }
            } finally {insert.close()}
            db.setTransactionSuccessful()
        } finally {db.endTransaction()}
    }
    @Test fun bootstrapEndResendUnderReceiptCapacityIsIdempotentAndCannotTouchALaterCapability() {
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        val s0=l.observe(engine)
        fun begin()=l.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),engine)
        fun end(capability:String,request:String=uuid())=l.call("bootstrapActualEnd",
            obj("protocol" to 1,"requestId" to request,"ledgerEpoch" to s0.text("ledgerEpoch"),"processEpoch" to s0.text("processEpoch"),"capability" to capability),engine)
        // A is granted and ended BEFORE pressure (receipt stored), B is granted next.
        val capA=begin().text("capability");val ridA=uuid()
        assertEquals("Ended",end(capA,ridA).text("code"))
        val capB=begin().text("capability")
        fillReceiptsToCapacity()
        assertEquals(20000,count("operation_receipt"))
        // Pressure: no receipt is stored, the cleanup still runs. A late/old end of A (fresh and same request id)
        // is a harmless 'Ended' and never removes B.
        val late=end(capA)
        assertEquals("Ended",late.text("code"));assertTrue(late.flag("capacityWait"))
        assertEquals("Ended",end(capA,ridA).text("code"))
        assertEquals(20000,count("operation_receipt"))
        // B is alive: it can still verify (bootstrapDbVerified is a cleanup method, allowed under pressure)
        call("bootstrapDbVerified","capability" to capB,"dbUuid" to database)
        assertEquals("Ready",l.observe(engine).text("health"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"))

        // New process again, grant under no pressure, then pressure: the owner's end of its CURRENT capability is
        // re-sent with the same request id; every send executes (no receipt), is idempotent and releases only it.
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        val s1=l.observe(engine)
        val cap=l.call("beginBootstrap",obj("protocol" to 1,"requestId" to uuid()),engine).text("capability")
        fillReceiptsToCapacity()
        val rid=uuid()
        fun end1(request:String)=l.call("bootstrapActualEnd",
            obj("protocol" to 1,"requestId" to request,"ledgerEpoch" to s1.text("ledgerEpoch"),"processEpoch" to s1.text("processEpoch"),"capability" to cap),engine)
        assertEquals("Ended",end1(rid).text("code"))
        assertEquals("Ended",end1(rid).text("code"))
        assertEquals(20000,count("operation_receipt"))
        error("Foreign"){call("bootstrapDbVerified","capability" to cap,"dbUuid" to database)}
        assertEquals("Recovering",l.observe(engine).text("health"))
        assertEquals(database,l.observe(engine).text("boundDbUuid"))
    }

    @Test fun participantTableAllStatesAndCoreEvents() {
        val h=driver()
        for(state in listOf("Reserved","Running","Revoking","Fenced","Ended"))for(event in listOf("enterUnit","heartbeat","beginWrite","end","revoke")) {
            val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-R","covered" to true).text("handle")
            val r=row("participant",u)!!.put("state",state)
            db.execSQL("UPDATE participant SET body=? WHERE id=?",arrayOf(r.toString(),u))
            if(state=="Revoking") {
                val id=uuid();db.execSQL("INSERT INTO permit(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id,"engineId" to engine,"processEpoch" to l.processEpoch,"holderHandle" to u,"dbUuid" to database,"kind" to "business_write","state" to "InUse").toString()))
            }
            val got=if(event=="beginWrite")call(event,"handle" to u,"dbUuid" to database) else call(event,"handle" to u)
            val expected=when(event) {
                "heartbeat"->state
                "beginWrite"->if(state=="Running")"Granted" else "Stopped"
                "end"->if(state=="Revoking")"Busy" else "Ended"
                "revoke"->when(state){"Reserved"->"Ended";"Running"->"Fenced";else->state}
                else->when(state){"Reserved"->"Running";"Running"->"AlreadyEntered";else->state}
            }
            assertEquals("$state/$event",expected,got.text("code"))
            assertEquals("one-shot $state/$event",event=="enterUnit" && state=="Reserved",got.flag("grant"))
        }
    }
    @Test fun permitTableStatesHaveNoSecondExecutionGrant() {
        val h=driver()
        for(state in listOf("Granted","InUse","Closed"))for(event in listOf("enterWrite","abandonWrite","actualTxnEnd")) {
            val id=uuid();db.execSQL("INSERT INTO permit(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id,"engineId" to engine,"processEpoch" to l.processEpoch,"holderHandle" to h,"dbUuid" to database,"kind" to "business_write","state" to state).toString()))
            if(event=="abandonWrite" && state=="InUse" || event=="actualTxnEnd" && state=="Granted") {
                error("InvalidTransition"){call(event,"permitId" to id)}
            } else {
                val r=call(event,"permitId" to id)
                val code=if(event=="enterWrite")when(state){"Granted"->"InUse";"InUse"->"AlreadyEntered";else->"Closed"}else "Closed"
                assertEquals("$state/$event",code,r.text("code"));assertEquals(event=="enterWrite" && state=="Granted",r.flag("grant"))
            }
        }
    }
    @Test fun corruptStateCannotBeReinterpretedAsEmptyOrClosed() {
        val h=driver();val p=row("participant",h)!!.put("state","mystery")
        db.execSQL("UPDATE participant SET body=? WHERE id=?",arrayOf(p.toString(),h))
        error("Fault"){call("heartbeat","handle" to h)}
        error("Fault"){l.observe(engine)}
    }

    private fun endedUnit(h:String=driver()):String {val u=unit(h);call("end","handle" to u);return u}
    private fun outcome(u:String,kind:String,id:String=uuid(),at:Long=clock)=call("recordUnitOutcome","handle" to u,"workIdentity" to "attempt-1","outcomeId" to id,"outcome" to kind,"nowMs" to at)
    private fun retry():JSONObject {
        val a=args("dbUuid" to database,"unit" to "U-R","workIdentity" to "attempt-1");a.remove("requestId")
        return l.call("unitRetry",a,engine)
    }
    @Test fun endedChildNoProgressPersistsForSameUnitEntryAndPlannerLookup() {
        val u=endedUnit();val id=uuid();val at=clock
        val first=outcome(u,"NoProgress",id,at);clock+=10000
        val replay=outcome(u,"NoProgress",id,at);val lookup=retry()
        assertEquals(at+30000,lookup.number("retryAtMs"));assertEquals(1L,lookup.number("noProgressCount"))
        assertEquals(first.number("retryAtMs"),replay.number("retryAtMs"));assertFalse(replay.flag("grant"))
        error("Invalid"){outcome(u,"NoProgress",id,at+1)}
    }
    @Test fun postEndOutcomesPreserveFixedBoundsWithoutCreatingWaitRetries() {
        val h=driver()
        for(kind in listOf("WaitExternal","Blocked")) {
            outcome(endedUnit(h),kind)
            assertTrue(retry().isNull("retryAtMs"))
        }
        val first=outcome(endedUnit(h),"NoProgress");clock+=1
        for(kind in listOf("WaitExternal","Blocked")) {
            val wait=outcome(endedUnit(h),kind)
            assertEquals(first.number("retryAtMs"),wait.number("retryAtMs"));assertEquals(1L,wait.number("noProgressCount"))
        }
        val yielded=outcome(endedUnit(h),"Yield");assertEquals(clock+30000,yielded.number("retryAtMs"));assertEquals(0L,yielded.number("noProgressCount"))
        val progress=outcome(endedUnit(h),"Progress");assertTrue(progress.isNull("retryAtMs"));assertEquals(0L,progress.number("noProgressCount"))
    }
    @Test fun unfinishedNeverEnteredAndDriverHandlesCannotRecordChildOutcome() {
        val h=driver();error("InvalidTransition"){outcome(h,"NoProgress")}
        val running=unit(h);error("InvalidTransition"){outcome(running,"NoProgress")}
        val never=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-G","covered" to true).text("handle")
        call("end","handle" to never);error("InvalidTransition"){outcome(never,"Yield")}
        assertEquals(0,count("unit_retry"))
    }
    @Test fun endedChildCannotDonateResultToAnotherParentEngineOrBinding() {
        val h=driver();val u=endedUnit(h)
        val a=args("handle" to u,"workIdentity" to "attempt-1","outcomeId" to uuid(),"outcome" to "NoProgress","nowMs" to clock)
        error("Foreign"){l.call("recordUnitOutcome",a,other)}
        call("end","handle" to h);driver()
        error("InvalidTransition"){outcome(u,"NoProgress")}
        val c=row("control","1")!!.put("boundDbUuid",uuid());db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
        error("Stale"){outcome(u,"NoProgress")};assertEquals(0,count("unit_retry"))
    }
    @Test fun claimDuringWmObservationSuppressesNewEnqueue() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket");var posts=0
        val work=object:CampaignWork {
            override fun observe(t:JSONObject):CampaignWorkState {assertEquals("Reserved",l.claim(t,other).text("code"));return CampaignWorkState.ABSENT}
            override fun enqueueKeep(t:JSONObject){posts++}
        }
        assertEquals("Suspended",CampaignDeliveryAdapter(l,work).repair(t.number("seq").toString()));assertEquals(0,posts)
    }

    @Test fun outcomeIdCannotBeReboundToAnotherEndedChild() {
        val h=driver();val first=endedUnit(h);val second=endedUnit(h);val id=uuid()
        outcome(first,"NoProgress",id)
        error("Invalid"){outcome(second,"NoProgress",id)}
        assertEquals(1L,retry().number("noProgressCount"))
    }

    @Test fun duplicateEndCannotPromoteNeverEnteredToActualOutcome() {
        val h=driver();val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-R","covered" to true).text("handle")
        call("end","handle" to u);call("end","handle" to u)
        assertEquals("never_entered",row("participant",u)!!.text("endReason"))
        error("InvalidTransition"){outcome(u,"NoProgress")}
    }
    @Test fun releasedBarrierObservationsDoNotCreateEvaluationAgain() {
        val b=stop();call("releaseStop",*bargs(b));val revision=l.observe(engine).number("evaluationReqSeq")
        call("releaseStop",*bargs(b))
        assertEquals(revision,l.observe(engine).number("evaluationReqSeq"))
        assertEquals("Lost",call("renewStop",*bargs(b),"ttlMs" to 30000L).text("code"))
        assertEquals("NotHeld",call("drain",*bargs(b)).text("code"))
    }
    @Test fun staleBarrierDoesNotYieldFreshDrainProof() {
        val b=stop(1000);clock+=1001
        assertEquals("Lost",call("renewStop",*bargs(b),"ttlMs" to 30000L).text("code"))
        assertEquals("NotHeld",call("drain",*bargs(b)).text("code"));assertEquals("Stopped",call("enterOrCoalesceDriver","dbUuid" to database).text("code"))
    }
    @Test fun lateDbObservationCannotRevokeAnotherCurrentDriver() {
        val old=driver();call("end","handle" to old);val current=driver()
        assertEquals("Ended",call("dbResetObserved","handle" to old,"observedDbUuid" to uuid()).text("code"))
        assertEquals(current,row("control","1")!!.text("activeDriver"));assertEquals("Ready",l.observe(engine).text("resetState"))
    }
    @Test fun unknownDbIdentityStopsWithoutInventingNewBinding() {
        val h=driver();call("dbResetObserved","handle" to h,"observedDbUuid" to null)
        assertEquals("InProgress",l.observe(engine).text("resetState"));assertEquals(database,l.observe(engine).text("boundDbUuid"))
        error("StorageWait"){call("enterOrCoalesceDriver","dbUuid" to database)}
    }
    @Test fun resetPermitCannotChangeItsTargetOrCompleteTwice() {
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("permitId")
        call("enterProtected","permitId" to p);val target=uuid();call("dbResetBegin","permitId" to p,"newDbUuid" to target)
        error("InvalidTransition"){call("dbResetBegin","permitId" to p,"newDbUuid" to uuid())}
        call("dbResetComplete","permitId" to p,"newDbUuid" to target);val revision=l.observe(engine).number("evaluationReqSeq")
        call("dbResetComplete","permitId" to p,"newDbUuid" to target);assertEquals(revision,l.observe(engine).number("evaluationReqSeq"))
    }
    @Test fun terminalOrOldEpochTicketCannotCreateBootstrapBusinessEngine() {
        val h=driver();val t=plan(h,finish=true).getJSONObject("ticket")
        assertEquals("Eligible",l.ticketStatus(t));assertEquals("Reserved",l.claim(t,other).text("code"));assertEquals("AlreadyClaimed",l.ticketStatus(t))
        val foreign=JSONObject(t.toString()).put("ledgerEpoch",uuid());assertEquals("RejectedObsolete",l.ticketStatus(foreign))
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock})
        assertEquals("Recovering",l.observe(engine).text("health"));assertEquals("RejectedObsolete",l.ticketStatus(t))
    }
    @Test fun revokedDriverPersistsEvaluationBeforeItsActualEnd() {
        val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        // consume initial bootstrap's evaluation, preserving a legitimate active driver
        val c=row("control","1")!!;c.put("evaluationDoneSeq",c.number("evaluationReqSeq"));db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
        call("revoke","handle" to h);assertTrue(l.observe(engine).flag("needsEvaluation"));assertEquals("Revoking",row("participant",h)!!.text("state"))
        call("actualTxnEnd","permitId" to p);assertEquals("Fenced",row("participant",h)!!.text("state"));assertTrue(l.observe(engine).getInt("pendingEffects")>0)
    }

    @Test fun receiptCapacityRejectsAdmissionWithoutPartialParticipantOrGrant() {
        db.beginTransaction()
        try {
            val insert=db.compileStatement("INSERT INTO operation_receipt(id,body) VALUES(?,?)")
            try {
                repeat(20000-count("operation_receipt")) {
                    val id=uuid();insert.bindString(1,id)
                    insert.bindString(2,obj("id" to id,"digest" to "retained", "processEpoch" to l.processEpoch,
                        "engineId" to engine,"result" to obj("code" to "Ended","grant" to false)).toString())
                    insert.executeInsert();insert.clearBindings()
                }
            } finally {insert.close()}
            db.setTransactionSuccessful()
        } finally {db.endTransaction()}
        error("CapacityWait"){call("enterOrCoalesceDriver","dbUuid" to database)}
        assertEquals(0,count("participant"));assertFalse(row("control","1")!!.has("activeDriver"))
        assertEquals(20000,count("operation_receipt"));assertEquals("Ready",l.observe(engine).text("health"))
    }

    @Test fun resetCannotReuseTheCurrentDbIncarnation() {
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("permitId")
        call("enterProtected","permitId" to p)
        error("Invalid"){call("dbResetBegin","permitId" to p,"newDbUuid" to database)}
        assertEquals("Ready",l.observe(engine).text("resetState"));assertEquals(database,l.observe(engine).text("boundDbUuid"))
        call("closeProtected","permitId" to p)
    }
    @Test fun unusedProtectedGrantCannotEnterAfterDbBindingChanged() {
        val b=stop()
        val old=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "community_prepare").text("permitId")
        assertEquals("Busy",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("code"))
        // Fault-injection fixture: even an externally changed binding cannot
        // turn the old grant into permission. Legal reset cannot overlap it.
        val c=row("control","1")!!.put("boundDbUuid",uuid())
        db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
        assertFalse(call("enterProtected","permitId" to old).flag("grant"));assertEquals("Closed",row("permit",old)!!.text("state"))
    }

    private fun fillReceipts() {
        db.beginTransaction()
        try {
            val insert=db.compileStatement("INSERT INTO operation_receipt(id,body) VALUES(?,?)")
            try { repeat(20000-count("operation_receipt")) {
                val id=uuid();insert.bindString(1,id);insert.bindString(2,obj("id" to id,"digest" to "retained",
                    "processEpoch" to l.processEpoch,"engineId" to engine,"result" to obj("code" to "Ended","grant" to false)).toString())
                insert.executeInsert();insert.clearBindings()
            } } finally {insert.close()}
            db.setTransactionSuccessful()
        } finally {db.endTransaction()}
    }
    @Test fun fullReplayHistoryStillAllowsActualCloseRevokeAndEndThenColdRecovery() {
        val h=driver();val u=unit(h)
        val p=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        val oldProcess=l.processEpoch
        fillReceipts()
        error("CapacityWait"){call("enterOrCoalesceDriver","dbUuid" to database)}
        call("revoke","handle" to h);assertEquals("Revoking",row("participant",u)!!.text("state"))
        call("actualTxnEnd","permitId" to p);assertEquals("Fenced",row("participant",u)!!.text("state"))
        assertEquals("Ended",call("end","handle" to u).text("code"));assertEquals("Ended",call("end","handle" to h).text("code"))
        assertEquals(20000,count("operation_receipt"));assertTrue(l.observe(engine).flag("capacityWait"))
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        assertNotEquals(oldProcess,l.processEpoch);assertEquals(0,count("participant"));assertEquals(0,count("permit"))
        assertFalse(l.observe(engine).flag("capacityWait"));driver()
    }
    @Test fun fullReplayHistoryDoesNotBlockProtectedCloseOrBarrierRelease() {
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "community_prepare").text("permitId")
        call("enterProtected","permitId" to p);fillReceipts()
        assertEquals("Closed",call("closeProtected","permitId" to p).text("code"))
        assertEquals("Released",call("releaseStop",*bargs(b)).text("code"))
        assertEquals(20000,count("operation_receipt"))
    }
    @Test fun protectedPermitIsSingleFlightAcrossKindsAndRequests() {
        val b=stop();val p=call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "community_prepare").text("permitId")
        for(k in listOf("community_prepare","personal_destructive","db_reset"))assertEquals("Busy",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to k).text("code"))
        call("enterProtected","permitId" to p)
        assertEquals("Busy",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "personal_destructive").text("code"))
        call("closeProtected","permitId" to p)
        assertEquals("Granted",call("beginProtected",*bargs(b),"dbUuid" to database,"kind" to "db_reset").text("code"))
    }
    @Test fun nullParentCannotCreateAnUntrackedRootUnit() {
        error("Invalid"){call("reserveUnit","dbUuid" to database,"parentHandle" to null,"unit" to "U-R","covered" to true)}
        assertEquals(0,count("participant"))
    }
    @Test fun positiveRetryAndLiveDeliverySurviveHistoryCollectionAndReboot() {
        val h=driver();val u=endedUnit(h);val fixed=outcome(u,"NoProgress").number("retryAtMs")
        val ticket=plan(h,finish=true).getJSONObject("ticket");val id=ticket.number("seq").toString()
        l.deliveryForApply(id);val epoch=l.observe(engine).text("ledgerEpoch")
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock});bind()
        assertEquals(epoch,l.observe(engine).text("ledgerEpoch"));assertEquals(fixed,retry().number("retryAtMs"))
        val next=l.deliveryForApply(id)!!;assertEquals(ticket.text("requestUuid"),next.text("requestUuid"));assertEquals(ticket.number("absDueMs"),next.number("absDueMs"))
    }
    @Test(timeout=300000) fun longLifecycleHasNoPermanentHistoryCapacityAcrossProcesses() {
        var maxParticipants=0;var maxEvents=0
        val epoch=l.observe(engine).text("ledgerEpoch")
        for(i in 0 until 3100) {
            if(i>0 && i%32==0) {
                db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{clock},{clock});bind()
                assertEquals(0,count("participant"));assertEquals(0,count("permit"));assertEquals(0,count("evaluation_event"))
                assertEquals(epoch,l.observe(engine).text("ledgerEpoch"))
            }
            call("requestEvaluation","dbUuid" to database,"eventId" to uuid())
            val h=driver()
            for(name in listOf("U-M2","U-N","U-R","U-C.recv","U-C.local","U-G")) {
                val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to name,"covered" to true).text("handle")
                assertTrue(call("enterUnit","handle" to u).flag("grant"));call("end","handle" to u)
            }
            plan(h,"None",finish=true)
            maxParticipants=maxOf(maxParticipants,count("participant"));maxEvents=maxOf(maxEvents,count("evaluation_event"))
            assertFalse(l.observe(engine).flag("capacityWait"))
        }
        assertTrue(maxParticipants<=32*7);assertTrue(maxEvents<=32)
        assertTrue(count("intent")<100);assertTrue(count("delivery")<100)
        assertTrue(row("control","1")!!.number("nextSeq")>3100)
    }

    @Test fun capacityFinishesAnActualDriverAndPreservesReevaluationWithoutPublishing() {
        val h=driver();val planner=call("acquirePlanner","handle" to h);fillReceipts()
        val result=call("finishDriverWithPlan","handle" to h,"dbUuid" to database,"semantic" to "None",
            "sampleNowMs" to clock,"constraints" to obj("batteryNotLow" to false),
            "sampleRevision" to planner.number("sampleRevision"),"resourcesEnded" to true)
        assertEquals("ScheduleWait",result.text("code"));assertTrue(result.flag("ended"))
        assertEquals("Ended",row("participant",h)!!.text("state"));assertFalse(row("control","1")!!.has("activeDriver"))
        assertTrue(l.observe(engine).flag("needsEvaluation"));assertEquals(0,count("delivery"))
    }

    @Test fun twentyThousandPreviousParticipantsCannotPermanentlyBlockColdAdmission() {
        val old=driver();val pending=plan(old,finish=true).getJSONObject("ticket");val epoch=l.observe(engine).text("ledgerEpoch")
        db.beginTransaction()
        try {
            val insert=db.compileStatement("INSERT INTO participant(id,body) VALUES(?,?)")
            try {repeat(20000-count("participant")) {
                val id=uuid();insert.bindString(1,id);insert.bindString(2,obj("id" to id,"engineId" to engine,
                    "processEpoch" to l.processEpoch,"dbUuid" to database,"unit" to "driver","parentHandle" to null,
                    "covered" to true,"state" to "Ended","endReason" to "actual_end").toString())
                insert.executeInsert();insert.clearBindings()
            }} finally {insert.close()};db.setTransactionSuccessful()
        } finally {db.endTransaction()}
        assertEquals(20000,count("participant"));db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null)
        l=CampaignLedger(db,uuid(),{clock},{clock});assertEquals(0,count("participant"));bind()
        assertEquals(epoch,l.observe(engine).text("ledgerEpoch"));assertEquals(20000L,row("control","1")!!.getJSONObject("lastRecovery").number("participants"))
        val kept=l.deliveryForApply(pending.number("seq").toString())!!
        assertEquals(pending.text("requestUuid"),kept.text("requestUuid"));assertEquals(pending.number("absDueMs"),kept.number("absDueMs"))
        driver()
    }

}
