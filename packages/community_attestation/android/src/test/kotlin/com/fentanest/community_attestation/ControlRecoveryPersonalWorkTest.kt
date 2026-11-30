package com.fentanest.community_attestation

import android.content.Context
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.work.impl.WorkDatabase
import androidx.work.impl.model.WorkName
import androidx.work.impl.model.WorkSpec
import androidx.work.impl.model.WorkTag
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryPersonalWorkTest {
    private data class WorkRow(val name:String,val worker:String,val tags:Set<String>)

    private val notification="com.fentanest.mysafetyreport.NotificationWork"
    private val community="com.fentanest.community_attestation.CommunityBackgroundWorker"
    private val loginTask="standaloneDailyLoginCheck"
    private val loginName="standalone-daily-login-check"
    private val loginDefinition="fixed-entry-v1|standaloneDailyLoginCheck|86400000|21600000|true"
    private val login=WorkRow(loginName,community,setOf("community-task:$loginTask",community))
    private val personal=listOf(
        WorkRow("notification-processing",notification,setOf(notification)),
        WorkRow("notification-processing-recovery",notification,setOf(notification)),
        login,
    )
    private val oldCatalog="1d15cdbb45429cec5a69fdd267947c8df52ccfc9f1d1ed64ede7883516cb45ed"

    private fun world()=K1aWorld(withOwner=false).also {
        ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)
    }
    private fun io(w:K1aWorld)=ControlRecoveryIo(w.app,w.root){}
    private fun prefs(w:K1aWorld)=w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
    private fun capture(w:K1aWorld):NativeRecoveryAudit {
        val storage=io(w)
        return ControlRecoveryInventory(w.app,storage,ControlRecoveryProbe(storage).inspect()).capture()
    }
    private fun seedWork(w:K1aWorld,rows:List<WorkRow> = personal) {
        val name="androidx.work.workdb"
        val regular=w.app.getDatabasePath(name)
        regular.parentFile!!.mkdirs()
        val db=Room.databaseBuilder(w.app,WorkDatabase::class.java,name)
            .allowMainThreadQueries().setJournalMode(RoomDatabase.JournalMode.TRUNCATE).build()
        try {
            rows.forEach {row ->
                val id=uuid()
                db.workSpecDao().insertWorkSpec(WorkSpec(id,row.worker))
                db.workNameDao().insert(WorkName(row.name,id))
                row.tags.forEach {db.workTagDao().insert(WorkTag(it,id))}
            }
        }finally {db.close()}
        // WorkManager's existing database lives in the no-backup root.
        regular.copyTo(File(w.root,name),overwrite=true)
        assertTrue(prefs(w).edit()
            .putString("definition:$loginName",loginDefinition)
            .putInt("schema:$loginName",1)
            .commit())
        CommunityBackgroundWorker.record(w.app,loginTask,uuid(),"executed")
    }

    private fun retainOldBlock(
        w:K1aWorld,
        extraSource:String?=null,
        origin:RecoveryOrigin=RecoveryOrigin.NONE,
        phase:RecoveryJournalPhase=RecoveryJournalPhase.PLANNED,
        legacyRow:String?=null,
        producerWorkLogs:NativeHistoryRead=NativeHistoryRead.ABSENT,
    ) {
        val storage=io(w)
        var audit=capture(w).withSourceRead("native.shared_work",NativeHistoryRead.PRESENT)
        if(extraSource!=null)audit=audit.withSourceRead(extraSource,NativeHistoryRead.PRESENT)
        audit=NativeRecoveryAudit(canonical(audit.json().put("catalogSha256",oldCatalog)))
        val pin=ControlRecoveryOriginAudit(storage).store(OriginAuditPin(audit,legacyRow,producerWorkLogs))
        val planned=RecoveryPlan.planned(storage.inventory(),null,origin).copy(nativeAudit=pin.audit.encoded)
        val journal=ControlRecoveryJournal(storage)
        journal.commit(planned)
        if(phase!=RecoveryJournalPhase.PLANNED)journal.commit(planned.copy(phase=phase))
    }

    private fun assertFreshPin(w:K1aWorld) {
        val pin=ControlRecoveryOriginAudit(io(w)).load()!!
        val statuses=pin.audit.json().getJSONObject("sources")
        assertEquals(12,statuses.length())
        statuses.keys().forEach {assertEquals(it,"absent",statuses.text(it))}
        assertEquals(NativeHistoryRead.ABSENT,pin.producerWorkLogs)
        assertNotEquals(oldCatalog,pin.audit.json().text("catalogSha256"))
        assertNull(w.journal())
    }

    @Test fun actualPrivateStartupWorkersPermitFreshGenesis()=world().use {w ->
        seedWork(w)
        assertNotNull(CampaignControl.get(w.app))
        assertFreshPin(w)
    }

    @Test fun historicalPlanRecoversAndTheNextProcessOpensHealthy()=world().use {w ->
        retainOldBlock(w)
        seedWork(w)
        assertNotNull(CampaignControl.get(w.app))
        assertFreshPin(w)
        val original=w.bytes(ORIGIN_PIN)
        resetCampaignControlForTest()
        assertEquals(RecoveryProbeKind.HEALTHY,ControlRecoveryProbe(io(w)).inspect().kind)
        assertNotNull(CampaignControl.get(w.app))
        assertEquals(original,w.bytes(ORIGIN_PIN))
    }

    @Test fun observeUsesTheSameProofAndDoesNotPlanLegacyRecovery()=world().use {w ->
        retainOldBlock(w)
        seedWork(w)
        val session=NativeCompletionSession.engine()
        try {
            val reply=CampaignControl.recover(w.app,session,obj("protocol" to 2,"action" to "observe"))
            assertEquals("idle",reply.text("state"))
            assertFreshPin(w)
            assertNotNull(CampaignControl.get(w.app))
        }finally {session.serial.shutdownNow()}
    }

    private class ProcessCut:Error()

    @Test fun removalOfJournalBeforePinCanResumeAfterProcessDeath()=world().use {w ->
        retainOldBlock(w)
        seedWork(w)
        val pin=w.bytes(ORIGIN_PIN)
        ControlRecoveryIo.processCutForTest={if(it=="personal_work_plan_removed")throw ProcessCut()}
        assertThrows(ProcessCut::class.java){CampaignControl.get(w.app)}
        assertNull(w.journal())
        assertEquals(pin,w.bytes(ORIGIN_PIN))
        assertFalse(w.control.exists())
        ControlRecoveryIo.processCutForTest=null
        resetCampaignControlForTest()
        assertNotNull(CampaignControl.get(w.app))
        assertFreshPin(w)
    }

    @Test fun oldCatalogPinOfHealthyInstallIsReadAndPreserved()=world().use {w ->
        val audit=capture(w)
        val old=NativeRecoveryAudit(canonical(audit.json().put("catalogSha256",oldCatalog)))
        ControlRecoveryOriginAudit(io(w)).store(OriginAuditPin(old,null))
        val before=w.bytes(ORIGIN_PIN)
        w.ledger()
        assertNotNull(CampaignControl.get(w.app))
        assertEquals(before,w.bytes(ORIGIN_PIN))
    }

    private fun assertPreserved(w:K1aWorld) {
        val plan=w.bytes(ControlRecoveryJournal.FILE_NAME)
        val pin=w.bytes(ORIGIN_PIN)
        assertNotNull(plan)
        assertNotNull(pin)
        assertEquals("BootstrapRequired",assertThrows(ControlError::class.java){CampaignControl.get(w.app)}.code)
        assertEquals(plan,w.bytes(ControlRecoveryJournal.FILE_NAME))
        assertEquals(pin,w.bytes(ORIGIN_PIN))
    }

    @Test fun mismatchedRowsAndSharedWorkNeverClearThePlans() {
        val invalid=listOf(
            personal+WorkRow("community-upload-wake-v3",community,setOf(community,"community-task:community-upload-periodic")),
            listOf(personal.first().copy(worker=community,tags=login.tags)),
            listOf(login.copy(worker=notification,tags=setOf(notification))),
            listOf(personal.first().copy(tags=login.tags)),
            listOf(login.copy(tags=setOf(notification))),
            listOf(login.copy(tags=setOf(community))),
            listOf(personal.first().copy(tags=emptySet())),
            listOf(login.copy(name="standalone-daily-login-check-unknown")),
        )
        for(rows in invalid)world().use {w ->
            retainOldBlock(w)
            seedWork(w,rows)
            assertPreserved(w)
        }
    }

    @Test fun changedPrefsAndExecutedSharedChecksNeverClearThePlans() {
        val faults:List<(K1aWorld)->Unit> = listOf(
            {w -> assertTrue(prefs(w).edit().putString("definition:$loginName","wrong").commit())},
            {w -> assertTrue(prefs(w).edit().putInt("schema:$loginName",2).commit())},
            {w -> assertTrue(prefs(w).edit().putBoolean("unknown",true).commit())},
            {w -> assertTrue(prefs(w).edit().putString("last:$loginTask",
                obj("task" to loginTask,"outcome" to "executed","at_ms" to 0).toString()).commit())},
            {w -> CommunityBackgroundWorker.record(w.app,CommunityBackgroundWorker.STATUS_TASK,uuid(),"executed")},
            {w -> CommunityBackgroundWorker.record(w.app,CommunityBackgroundWorker.DIAGNOSTICS_TASK,uuid(),"executed")},
        )
        for(fault in faults)world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            fault(w)
            assertPreserved(w)
        }
    }

    @Test fun nonemptyOriginalOrDifferentHistoricalSourcesNeverClearThePlans() {
        world().use {w ->
            retainOldBlock(w,extraSource="native.issuance_probe")
            seedWork(w)
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w,origin=RecoveryOrigin.LEGACY_EXCEPTION)
            seedWork(w)
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w,phase=RecoveryJournalPhase.AWAITING_PENDING)
            seedWork(w)
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            w.ledger()
            val control=w.bytes("campaign_control_v1.db")
            assertPreserved(w)
            assertEquals(control,w.bytes("campaign_control_v1.db"))
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            File(w.app.filesDir,"attestation_spike.config.json").writeText("{}")
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            File(w.root,D370AliasReceipt.FILE_NAME).writeText("{}")
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w,legacyRow="v275_never_bound")
            seedWork(w)
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w,producerWorkLogs=NativeHistoryRead.PRESENT)
            seedWork(w)
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            File(w.root,"campaign_control_v1.db-wal").writeBytes(byteArrayOf(1))
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            File(w.root,ORIGIN_PIN).writeText("{")
            assertPreserved(w)
        }
        world().use {w ->
            retainOldBlock(w)
            seedWork(w)
            val plan=w.journal()!!
            val currentCatalog=controlV2SourceEvidenceRules.getJSONObject("coverage").text("catalogSha256")
            ControlRecoveryJournal(io(w)).commit(plan.copy(
                nativeAudit=canonical(NativeRecoveryAudit(plan.nativeAudit!!).json().put("catalogSha256",currentCatalog)),
            ))
            assertPreserved(w)
        }
    }
}
