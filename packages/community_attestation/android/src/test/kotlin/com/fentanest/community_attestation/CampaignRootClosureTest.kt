package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/** Native closure kernel. Real Dart gateway/manager integration is a separate adapter gate. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignRootClosureTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})}
    @After fun cleanup(){db.close()}
    private fun count(table:String)=ledger.v2Count(table)
    private class JoinedOwner(override val attachment:CampaignAttachment):CampaignOriginalCompletionSource {
        private val lock=Any();var relatedFutureOutstanding=true;var sealed=false
        override fun withConfirmedOwnerClosure(closeNative:()->Boolean)=synchronized(lock) {sealed=true;if(relatedFutureOutstanding)false else closeNative()}
        fun actuallyComplete()=synchronized(lock) {relatedFutureOutstanding=false}
        fun enrollNewFinalizer()=synchronized(lock) {!sealed}
    }
    @Test fun originalFutureAndNativeCallbackMustBothEndBeforeAtomicRemoval() {
        val a=ledger.v2.attach(uuid());val owner=JoinedOwner(a)
        assertFalse(ledger.v2.closeActualRoot(a,owner));assertEquals(1,count("request_stream"));assertFalse(owner.enrollNewFinalizer())
        owner.actuallyComplete();ledger.v2.beginCallback(a)
        assertFalse(ledger.v2.closeActualRoot(a,owner));ledger.v2.endCallback(a)
        assertTrue(ledger.v2.closeActualRoot(a,owner));assertTrue(a.closed);assertEquals(0,count("request_stream"));assertEquals(0,count("request_producer"))
        try {ledger.v2.call(a,"status",obj("protocol" to 2));fail()}catch(e:ControlError){assertEquals("Foreign",e.code)}
    }
    @Test fun oneThousandCompletedNativeRootLifetimesLeaveNoRegistryRows() {
        val database=uuid();db.execSQL("CREATE TABLE actual_business(value INTEGER)")
        repeat(1000) {index ->
            val a=ledger.v2.attach(uuid());val owner=JoinedOwner(a)
            fun call(method:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(a,method,obj(*fields))
            if(index==0) {val bootstrap=call("beginBootstrap");call("bootstrapDbVerified","capability" to bootstrap.text("capability"),"dbUuid" to database)}
            val parent=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");call("enterUnit","handle" to parent)
            val child=call("reserveUnit","dbUuid" to database,"parentHandle" to parent,"unit" to "U-M2","covered" to true).text("handle");call("enterUnit","handle" to child)
            val permit=call("beginWrite","handle" to child,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to permit)
            db.beginTransaction();try {db.execSQL("INSERT INTO actual_business VALUES(?)",arrayOf(index));db.setTransactionSuccessful()}finally {db.endTransaction()}
            call("actualTxnEnd","permitId" to permit);call("end","handle" to child);call("finishDriverWithoutPlan","handle" to parent,"resourcesEnded" to true,"outcome" to "yield")
            owner.actuallyComplete();assertTrue(ledger.v2.closeActualRoot(a,owner))
        }
        assertEquals(1000,count("actual_business"))
        assertEquals(0,count("request_stream"));assertEquals(0,count("request_producer"));assertEquals(0,count("operation_receipt"));assertEquals(0,count("request_head"))
    }
}
