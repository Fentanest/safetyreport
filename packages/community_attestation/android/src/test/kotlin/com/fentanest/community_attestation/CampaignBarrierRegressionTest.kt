package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignBarrierRegressionTest {
    private class Fixture:AutoCloseable {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000000L},{1000000L});val a=ledger.v2.attach(uuid());val database=uuid()
        init {val b=call("beginBootstrap");call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)}
        fun call(m:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(a,m,obj(*fields))
        fun row(t:String,id:String)=ledger.v2Read(t,id)
        override fun close(){db.close()}
    }
    @Test fun originalNullOrDifferentObservationFencesAllFourReachableLiveStates() {
        var variants=0
        for(state in listOf("Running","Fenced","Revoking","Reserved"))for(observation in listOf<String?>(null,uuid()))Fixture().use {f ->
            val parent=f.call("enterOrCoalesceDriver","dbUuid" to f.database).text("handle")
            if(state!="Reserved")f.call("enterUnit","handle" to parent)
            if(state=="Revoking") {
                val p=f.call("beginWrite","handle" to parent,"dbUuid" to f.database).text("permitId");f.call("enterWrite","permitId" to p)
            }
            if(state in setOf("Fenced","Revoking")) {
                val other=f.ledger.v2.attach(uuid());f.ledger.v2.nativeRequest(other,"acquireStop",obj("ownerId" to "other-owner","ttlMs" to 30000L))
            }
            assertEquals(state,f.row("participant",parent)!!.text("state"))
            f.call("dbResetObserved","handle" to parent,"observedDbUuid" to observation)
            val control=f.row("control","1")!!
            assertEquals("InProgress",control.text("resetState"));assertEquals(f.database,control.text("boundDbUuid"));assertFalse(control.has("resetTargetUuid"))
            if(state=="Reserved")assertNull(f.row("participant",parent)) // never_entered, actual ACK/terminal GC
            try {f.call("enterOrCoalesceDriver","dbUuid" to f.database);fail("normal admission after mismatch")}catch(e:ControlError){assertEquals("StorageWait",e.code)}
            variants++
        }
        assertEquals(8,variants)
    }
    @Test fun sameObservedUuidPreservesTheFourOriginalStatesAndDoesNotFence() {
        for(state in listOf("Running","Fenced","Revoking","Reserved"))Fixture().use {f ->
            val h=f.call("enterOrCoalesceDriver","dbUuid" to f.database).text("handle")
            if(state!="Reserved")f.call("enterUnit","handle" to h)
            if(state=="Revoking") {val p=f.call("beginWrite","handle" to h,"dbUuid" to f.database).text("permitId");f.call("enterWrite","permitId" to p)}
            if(state in setOf("Fenced","Revoking")) {val b=f.ledger.v2.attach(uuid());f.ledger.v2.nativeRequest(b,"acquireStop",obj("ownerId" to "other","ttlMs" to 30000L))}
            val observed=f.call("dbResetObserved","handle" to h,"observedDbUuid" to f.database)
            assertEquals(state,observed.text("code"));assertEquals(state,f.row("participant",h)!!.text("state"));assertEquals("Ready",f.row("control","1")!!.text("resetState"))
        }
    }
}
