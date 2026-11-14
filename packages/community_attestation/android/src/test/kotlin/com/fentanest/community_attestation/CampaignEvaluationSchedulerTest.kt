package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import androidx.work.*
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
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
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignEvaluationSchedulerTest {
    private val app get()=RuntimeEnvironment.getApplication()
    private lateinit var file:File
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var root:CampaignAttachment
    private val database=uuid()
    @Before fun setup() {
        WorkManagerTestInitHelper.initializeTestWorkManager(app,Configuration.Builder().setExecutor(SynchronousExecutor()).setTaskExecutor(SynchronousExecutor()).build())
        file=File(app.noBackupFilesDir,"scheduler-${uuid()}.db");db=SQLiteDatabase.openOrCreateDatabase(file,null)
        ledger=CampaignLedger(db,uuid(),{1000L},System::currentTimeMillis);root=ledger.v2.attach(uuid())
        bind()
        ledger.v2Transaction {ledger.v2Write("control","1",ledger.v2Read("control","1")!!.put("evaluationReqSeq",0L).put("evaluationDoneSeq",0L))}
    }
    private fun bind() {
        val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject())
        ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
    }
    private fun control()=ledger.v2Read("control","1")!!
    private fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getInt(0)}
    @After fun cleanup(){db.close();file.delete()}
    @Test fun fixedPeriodicRegistrationExistsBeforeReadyAndDoesNotMultiply() {
        assertFalse(ledger.v2RecoveryRegistered)
        assertTrue(CampaignEvaluationScheduler.register(app,ledger));assertTrue(CampaignEvaluationScheduler.register(app,ledger))
        val infos=WorkManager.getInstance(app).getWorkInfosForUniqueWork(CampaignEvaluationScheduler.RECOVERY).get()
        assertEquals(1,infos.size);assertFalse(infos.single().state.isFinished);assertTrue(ledger.v2RecoveryRegistered)
    }
    @Test fun lastDemandWithNoUiOrWorkerSchedulesRealWmTicketAndDistinctWatermarks() {
        assertTrue(CampaignEvaluationScheduler.register(app,ledger))
        ledger.v2.nativeRequest(root,"requestEvaluation",obj("dbUuid" to database))
        assertEquals(0,count("delivery"));assertEquals(1L,control().number("evaluationReqSeq"));assertEquals(0L,control().number("evaluationDoneSeq"))
        assertTrue(CampaignEvaluationScheduler.drain(app,ledger));assertEquals(1,count("delivery"));assertEquals(1L,control().number("evaluationScheduledThrough"));assertEquals(0L,control().number("evaluationDoneSeq"))
        val delivery=db.rawQuery("SELECT body FROM delivery",null).use {it.moveToFirst();JSONObject(it.getString(0))}
        val work=WorkManager.getInstance(app).getWorkInfosForUniqueWork(delivery.text("uniqueName")).get()
        assertEquals(1,work.size);assertEquals(delivery.text("requestUuid"),work.single().id.toString())
        assertTrue(CampaignEvaluationScheduler.drain(app,ledger));assertEquals(1,count("delivery"))
    }
    @Test fun demandCommittedBeforeKickSurvivesProcessRestartAndRecoveryDrainsIt() {
        ledger.v2.nativeRequest(root,"requestEvaluation",obj("dbUuid" to database));assertEquals(0,count("delivery"))
        val demand=control().number("evaluationReqSeq")
        db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);ledger=CampaignLedger(db,uuid(),{1000L},System::currentTimeMillis);root=ledger.v2.attach(uuid())
        assertEquals("Recovering",control().text("health"));assertTrue(control().number("evaluationReqSeq")>=demand)
        assertTrue(CampaignEvaluationScheduler.register(app,ledger));bind();assertTrue(CampaignEvaluationScheduler.drain(app,ledger))
        assertEquals(1,count("delivery"));assertEquals(control().number("evaluationReqSeq"),control().number("evaluationScheduledThrough"));assertEquals(0L,control().number("evaluationDoneSeq"))
    }
    @Test fun missingRegistrationRejectsNewGrantButNeverActualSettlement() {
        assertTrue(CampaignEvaluationScheduler.register(app,ledger))
        val h=ledger.v2.nativeRequest(root,"enterOrCoalesceDriver",obj("dbUuid" to database)).text("handle")
        ledger.v2.nativeRequest(root,"enterUnit",obj("handle" to h))
        ledger.v2RecoveryRegistered=false
        ledger.v2.nativeRequest(root,"finishDriverWithoutPlan",obj("handle" to h,"resourcesEnded" to true,"outcome" to "yield"))
        assertEquals(0,count("participant"))
        try {ledger.v2.nativeRequest(root,"enterOrCoalesceDriver",obj("dbUuid" to database));fail()}catch(e:ControlError){assertEquals("SchedulerUnavailable",e.code)}
    }
}
