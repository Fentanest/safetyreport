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
        var now=1000000L;val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{now},{now});val a=ledger.v2.attach(uuid());val database=uuid()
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
            if(state=="Reserved") {
                assertEquals("Ended",f.row("participant",parent)!!.text("state"))
                assertFalse(f.row("participant",parent)!!.flag("originalEndConfirmed"))
                assertEquals("Ended",f.call("end","handle" to parent).text("code"))
                assertNull(f.row("participant",parent)) // only the original cleanup and its ACK permit GC
            }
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
    }    @Test fun ordinaryRetirementRequiresOriginalConfirmationAndAckBeforeCollection() = Fixture().use {f ->
        val barrier=f.call("acquireStop","ownerId" to "A","ttlMs" to 1000L)
        f.now+=2000L
        val other=f.ledger.v2.attach(uuid())
        f.ledger.v2.nativeRequest(other,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L))
        val retired=f.row("barrier",barrier.text("barrierId"))!!
        assertEquals("Released",retired.text("state"));assertEquals("ordinary_owner",retired.text("origin"));assertFalse(retired.flag("actualReleaseConfirmed"))
        val status=f.ledger.v2.call(f.a,"status",obj("protocol" to 2),"nativeDispatcher")
        val ticket=f.ledger.v2.call(f.a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to f.ledger.processEpoch,"rootId" to f.a.rootId,
            "producer" to "nativeDispatcher","producerCapability" to f.a.capabilities.getValue("nativeDispatcher"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number("settle"),"intentNonce" to uuid(),"consumerOwner" to retired.text("consumerOwner"),"lane" to "settle"),"nativeDispatcher").getJSONObject("ticket")
        val h=f.ledger.v2.call(f.a,"stageRequest",obj("ticket" to ticket,"expectedNext" to status.getJSONObject("lanes").getJSONObject("settle").number("nextSeq"),
            "command" to obj("businessMethod" to "releaseStop","payload" to obj("barrierId" to barrier.text("barrierId"),"ownerId" to "A","generation" to barrier.number("generation")))),"nativeDispatcher").getJSONObject("handle")
        val executed=f.ledger.v2.call(f.a,"executeRequest",obj("handle" to h),"nativeDispatcher")
        assertEquals("Released",executed.getJSONObject("reply").getJSONObject("result").text("code"));assertTrue(f.row("barrier",barrier.text("barrierId"))!!.flag("actualReleaseConfirmed"))
        f.ledger.v2Transaction {f.ledger.v2Collect()};assertNotNull(f.row("barrier",barrier.text("barrierId")))
        f.ledger.v2.call(f.a,"consumeRequest",obj("handle" to h,"consumption" to "cleanup_confirmed"),"nativeDispatcher");assertNotNull(f.row("barrier",barrier.text("barrierId")))
        f.ledger.v2.call(f.a,"ackRequest",obj("handle" to h),"nativeDispatcher");assertNull(f.row("barrier",barrier.text("barrierId")))
    }
    @Test fun publicSpecialNameAndHistoricalMissingOriginNeverBecomeInternal() {
        for(legacy in listOf(false,true))Fixture().use {f ->
            val b=f.call("acquireStop","ownerId" to "db_reset_observed","ttlMs" to 1000L)
            if(legacy) {
                val serialized=f.row("barrier",b.text("barrierId"))!!;serialized.remove("origin")
                f.db.execSQL("UPDATE barrier SET body=? WHERE id=?",arrayOf(serialized.toString(),b.text("barrierId")))
            }
            f.now+=40000
            f.ledger.v2Transaction {f.ledger.v2Collect()}
            val row=f.row("barrier",b.text("barrierId"))!!
            assertEquals(if(legacy)"unknown" else "ordinary_owner",row.text("origin"));assertFalse(row.flag("actualReleaseConfirmed"));assertEquals("Stale",row.text("state"))
            f.call("releaseStop","barrierId" to b.text("barrierId"),"ownerId" to "db_reset_observed","generation" to b.number("generation"));assertNull(f.row("barrier",b.text("barrierId")))
        }
    }
    @Test fun internalReleaseWaitsForActualBusinessPermitAndNativeEffectReductionWithoutStatusPoll() {
        for(hold in listOf("business","native_effect"))Fixture().use {f ->
            val h=f.call("enterOrCoalesceDriver","dbUuid" to f.database).text("handle");f.call("enterUnit","handle" to h)
            val permit=if(hold=="business")f.call("beginWrite","handle" to h,"dbUuid" to f.database).text("permitId").also {f.call("enterWrite","permitId" to it)} else null
            val effect=if(hold=="native_effect")f.ledger.v2.beginNativeEffect(f.a) else null
            f.call("dbResetObserved","handle" to h,"observedDbUuid" to null)
            assertEquals(1L,f.ledger.v2Count("barrier"))
            val row=f.db.rawQuery("SELECT body FROM barrier",null).use {it.moveToFirst();JSONObject(it.getString(0))}
            assertEquals("native_db_reset",row.text("origin"));assertFalse(row.flag("actualReleaseConfirmed"))
            if(permit!=null) {
                f.db.execSQL("CREATE TABLE actual_sql(value INTEGER)");f.db.beginTransaction();try {f.db.execSQL("INSERT INTO actual_sql VALUES(1)");f.db.setTransactionSuccessful()}finally {f.db.endTransaction()}
                f.call("actualTxnEnd","permitId" to permit)
            }else f.ledger.v2.endNativeEffect(effect!!)
            assertEquals(0L,f.ledger.v2Count("barrier")) // decrement path, no owner/status/TTL trigger
            assertEquals("Fenced",f.row("participant",h)!!.text("state"));assertEquals("InProgress",f.row("control","1")!!.text("resetState"));assertEquals(f.database,f.row("control","1")!!.text("boundDbUuid"))
            f.call("end","handle" to h)
        }
    }
    @Test fun retiredInternalStopStillWaitsForProtectedInUseAndCanCollectAfterItsActualClose() = Fixture().use {f ->
        val h=f.call("enterOrCoalesceDriver","dbUuid" to f.database).text("handle");f.call("enterUnit","handle" to h)
        val effect=f.ledger.v2.beginNativeEffect(f.a)
        f.call("dbResetObserved","handle" to h,"observedDbUuid" to null);f.call("end","handle" to h)
        val internal=f.db.rawQuery("SELECT body FROM barrier",null).use {it.moveToFirst();JSONObject(it.getString(0))}
        f.now+=40000L
        val other=f.ledger.v2.attach(uuid())
        fun call(m:String,vararg fields:Pair<String,Any?>)=f.ledger.v2.nativeRequest(other,m,obj(*fields))
        val b=call("acquireStop","ownerId" to "original-recovery","ttlMs" to 30000L)
        val fields=arrayOf<Pair<String,Any?>>("barrierId" to b.text("barrierId"),"ownerId" to "original-recovery","generation" to b.number("generation"))
        val permit=call("beginProtected",*fields,"dbUuid" to f.database,"kind" to "db_reset").text("permitId")
        assertTrue(call("enterProtected","permitId" to permit).flag("grant"))
        f.ledger.v2.endNativeEffect(effect)
        val held=f.row("barrier",internal.text("id"))!!;assertEquals("Released",held.text("state"));assertFalse(held.flag("actualReleaseConfirmed"))
        assertEquals("InUse",f.row("permit",permit)!!.text("state"))
        call("closeProtected","permitId" to permit)
        assertNull(f.row("barrier",internal.text("id")))
        call("releaseStop",*fields);assertEquals(0L,f.ledger.v2Count("barrier"))
        assertEquals("InProgress",f.row("control","1")!!.text("resetState"));assertEquals(f.database,f.row("control","1")!!.text("boundDbUuid"))
    }

}
