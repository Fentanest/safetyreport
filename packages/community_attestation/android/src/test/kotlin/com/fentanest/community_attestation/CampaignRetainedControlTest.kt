package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignRetainedControlTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var l:CampaignLedger
    private lateinit var a:CampaignAttachment
    private val database=uuid()
    private var now=1000000L
    @Before fun setup(){db=SQLiteDatabase.create(null);l=CampaignLedger(db,uuid(),{now},{now});a=l.v2.attach(uuid());bind()}
    @After fun close(){db.close()}
    private fun bind(){val b=call("beginBootstrap");call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)}
    private fun call(method:String,vararg fields:Pair<String,Any?>)=l.v2.nativeRequest(a,method,obj(*fields))
    private fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getInt(0)}
    private fun row(table:String,id:String)=l.v2Read(table,id)
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    private fun driver():String {val h=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");assertTrue(call("enterUnit","handle" to h).flag("grant"));return h}
    @Test fun actualAuthSqlWriteEndsAndAllConfirmedHistoryIsCollected() {
        val h=driver();val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-M2","covered" to true).text("handle")
        assertTrue(call("enterUnit","handle" to u).flag("grant"))
        val p=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId");assertTrue(call("enterWrite","permitId" to p).flag("grant"))
        db.execSQL("CREATE TABLE business(value INTEGER)");db.beginTransaction();try {db.execSQL("INSERT INTO business VALUES(1)");db.setTransactionSuccessful()}finally {db.endTransaction()}
        call("actualTxnEnd","permitId" to p);assertEquals(0,count("permit"))
        call("end","handle" to u);call("finishDriverWithoutPlan","handle" to h,"resourcesEnded" to true,"outcome" to "yield")
        for(table in listOf("participant","permit","barrier","request_head","operation_receipt","evaluation_event","intent","delivery","unit_retry","pending_outcome"))assertEquals(table,0,count(table))
        assertEquals(1,count("business"));assertEquals(1,count("request_stream"));assertEquals(2,count("request_producer"))
    }
    @Test fun runningChildAndInUseWritePreventParentEndUntilActualClose() {
        val h=driver();val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-C.local","covered" to true).text("handle");call("enterUnit","handle" to u)
        val p=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        assertEquals("Busy",call("end","handle" to u).text("code"));assertEquals("Busy",call("end","handle" to h).text("code"));assertEquals("InUse",row("permit",p)!!.text("state"))
        call("actualTxnEnd","permitId" to p);call("end","handle" to u);call("end","handle" to h);assertEquals(0,count("participant"))
    }
    @Test fun stopFencesCoveredWorkButDoesNotPretendActualIoEnded() {
        val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
        val b=call("acquireStop","ownerId" to "owner","ttlMs" to 1000L)
        val fields=arrayOf<Pair<String,Any?>>("barrierId" to b.text("barrierId"),"ownerId" to "owner","generation" to b.number("generation"))
        assertEquals("Timeout",call("drain",*fields).text("code"));assertEquals("Revoking",row("participant",h)!!.text("state"))
        call("actualTxnEnd","permitId" to p);assertEquals("Fenced",row("participant",h)!!.text("state"));assertEquals("DrainedFenced",call("drain",*fields).text("code"))
        assertEquals("Busy",call("beginProtected",*fields,"dbUuid" to database,"kind" to "personal_destructive").text("code"))
        call("end","handle" to h);assertEquals("Drained",call("drain",*fields).text("code"));call("releaseStop",*fields);assertEquals(0,count("barrier"))
    }
    @Test fun protectedWriteExpiryCannotReleaseInUsePermissionOrAllowTakeover() {
        val b=call("acquireStop","ownerId" to "owner","ttlMs" to 1000L)
        val fields=arrayOf<Pair<String,Any?>>("barrierId" to b.text("barrierId"),"ownerId" to "owner","generation" to b.number("generation"))
        val p=call("beginProtected",*fields,"dbUuid" to database,"kind" to "personal_destructive").text("permitId");call("enterProtected","permitId" to p);now+=1001
        assertEquals("Busy",call("releaseStop",*fields).text("code"));assertEquals("Busy",call("acquireStop","ownerId" to "other","ttlMs" to 1000L).text("code"))
        call("closeProtected","permitId" to p);call("releaseStop",*fields);assertEquals(0,count("permit"));assertEquals(0,count("barrier"))
    }
    @Test fun sameEngineClientsShareOneRootAndDifferentEngineCannotTakeResources() {
        assertSame(a,l.v2.attach(a.engineId));assertEquals(1,count("request_stream"))
        val h=driver();val other=l.v2.attach(uuid())
        error("Foreign"){l.v2.nativeRequest(other,"end",obj("handle" to h))}
        assertEquals("Running",row("participant",h)!!.text("state"))
    }
    @Test fun oldProtocolAndRetiredMethodsHaveNoMutationDispatch() {
        error("Unsupported"){rejectLegacyControlV1()}
        for(method in listOf("requestEvaluation","unitRetry","repairPendingDeliveries","endUnitWithOutcome","closeRoot","decideBusinessBody"))error("Unsupported"){validateControlV2Input(method,JSONObject())}
        assertEquals(0,count("participant"));assertEquals(0,count("operation_receipt"))
    }    @Test fun liveTableCapacityRejectsPartialAdmissionButOriginalSettleRestoresSameProcess() {
        val parent=driver();val permit=call("beginWrite","handle" to parent,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to permit)
        db.beginTransaction()
        try {
            val insert=db.compileStatement("INSERT INTO permit(id,body) VALUES(?,?)")
            try {repeat(19999) {
                val id=uuid();insert.bindString(1,id);insert.bindString(2,obj("id" to id,"engineId" to uuid(),"processEpoch" to l.processEpoch,"holderHandle" to uuid(),"dbUuid" to database,"kind" to "business_write","state" to "InUse").toString());insert.executeInsert();insert.clearBindings()
            }}finally {insert.close()}
            db.setTransactionSuccessful()
        }finally {db.endTransaction()}
        val process=l.processEpoch;val through=l.v2.call(a,"status",obj("protocol" to 2)).getJSONObject("lanes").getJSONObject("work").number("acceptedThrough")
        error("CapacityWait"){call("beginWrite","handle" to parent,"dbUuid" to database)}
        assertEquals(20000,count("permit"));assertEquals(0,count("operation_receipt"));assertEquals(through,l.v2.call(a,"status",obj("protocol" to 2)).getJSONObject("lanes").getJSONObject("work").number("acceptedThrough"))
        call("actualTxnEnd","permitId" to permit);assertEquals(19999,count("permit"))
        val fresh=call("beginWrite","handle" to parent,"dbUuid" to database).text("permitId")
        assertEquals(20000,count("permit"));assertEquals(process,l.processEpoch);call("abandonWrite","permitId" to fresh)
        assertEquals(19999,count("permit"));assertFalse(l.v2.call(a,"status",obj("protocol" to 2)).flag("capacityWait"))
    }
    @Test fun utf8RowByteLimitIsLocalAndNeverLatchesGlobalCapacity() {
        val exact=obj("id" to "byte-fixture","payload" to "")
        val initial=exact.toString().toByteArray(Charsets.UTF_8).size
        exact.put("payload","a".repeat(16384-initial))
        l.v2Transaction {l.v2Write("request_head","byte-fixture",exact)}
        error("CapacityWait"){l.v2Transaction {l.v2Write("request_head","too-large",org.json.JSONObject(exact.toString()).put("payload",exact.getString("payload")+"a"))}}
        l.v2Transaction {l.v2Delete("request_head","byte-fixture")}
        assertFalse(l.v2.call(a,"status",obj("protocol" to 2)).flag("capacityWait"));assertEquals(0,count("request_head"))
    }
    @Test fun releaseRollbackAndLostReplyKeepExactOriginalIntentAndNeverReleaseNewBarrier() {
        val barrier=call("acquireStop","ownerId" to "original","ttlMs" to 30000L)
        val fields=arrayOf<Pair<String,Any?>>("barrierId" to barrier.text("barrierId"),"ownerId" to "original","generation" to barrier.number("generation"))
        l.v2.beforeReceiptForTest={throw ControlError("StorageWait")}
        error("StorageWait"){call("releaseStop",*fields)}
        assertEquals("Held",row("barrier",barrier.text("barrierId"))!!.text("state"))
        assertEquals(1,count("request_head"));assertEquals(0,count("operation_receipt"))
        val pending=a.nativePending.getValue("settle");val originalHandle=pending.getJSONObject("handle").toString()
        l.v2.beforeReceiptForTest=null
        // The same immutable native pending request is retried, not reissued.
        assertEquals("Released",call("releaseStop",*fields).text("code"));assertEquals(0,count("barrier"))
        val next=call("acquireStop","ownerId" to "new-owner","ttlMs" to 30000L)
        try {l.v2.call(a,"executeRequest",obj("handle" to JSONObject(originalHandle)),"nativeDispatcher");fail()}catch(e:ControlError){assertEquals("Retired",e.code)}
        assertEquals("Held",row("barrier",next.text("barrierId"))!!.text("state"))
    }
    @Test fun fullOldControlHistoryRecoversUnderNewProcessWithoutTouchingNormalData() {
        val file=java.io.File.createTempFile("old-control-",".db")
        val normalFile=java.io.File.createTempFile("normal-data-",".db")
        val normal=SQLiteDatabase.openOrCreateDatabase(normalFile,null)
        try {
            normal.execSQL("CREATE TABLE preserved(value TEXT)");normal.execSQL("INSERT INTO preserved VALUES('local-normal-state')")
            db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{now},{now});a=l.v2.attach(uuid());bind()
            val epoch=l.v2Read("control","1")!!.text("ledgerEpoch");val process=l.processEpoch
            db.beginTransaction()
            try {
                val c=l.v2Read("control","1")!!.put("schemaVersion",1);l.v2Write("control","1",c)
                val insert=db.compileStatement("INSERT INTO operation_receipt(id,body) VALUES(?,?)")
                try {repeat(20000) {i ->insert.bindString(1,"legacy-$i");insert.bindString(2,obj("id" to "legacy-$i").toString());insert.executeInsert();insert.clearBindings()}}finally {insert.close()}
                db.setTransactionSuccessful()
            }finally {db.endTransaction()}
            assertTrue(l.v2.call(a,"status",obj("protocol" to 2)).flag("capacityWait"))
            db.close();db=SQLiteDatabase.openOrCreateDatabase(file,null);l=CampaignLedger(db,uuid(),{now},{now});a=l.v2.attach(uuid())
            assertNotEquals(process,l.processEpoch);assertEquals(epoch,l.v2Read("control","1")!!.text("ledgerEpoch"));assertEquals(0,count("operation_receipt"))
            assertEquals("Recovering",l.v2.call(a,"status",obj("protocol" to 2)).text("health"));bind()
            val h=driver();val p=call("beginWrite","handle" to h,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to p)
            normal.execSQL("INSERT INTO preserved VALUES('after-controlled-write')")
            call("actualTxnEnd","permitId" to p);call("finishDriverWithoutPlan","handle" to h,"resourcesEnded" to true,"outcome" to "yield")
            normal.rawQuery("SELECT value FROM preserved ORDER BY rowid",null).use {assertTrue(it.moveToFirst());assertEquals("local-normal-state",it.getString(0));assertTrue(it.moveToNext());assertEquals("after-controlled-write",it.getString(0))}
            assertEquals(0,count("participant"));assertEquals(0,count("permit"));assertFalse(l.v2.call(a,"status",obj("protocol" to 2)).flag("capacityWait"))
        }finally {normal.close();file.delete();normalFile.delete()}
    }
    @Test fun sameRootOtherConsumerCannotEndAnOwnedResourceAndCannotGainAuthorityByCancel() {
        val parent=driver();val status=l.v2.call(a,"status",obj("protocol" to 2),"nativeDispatcher")
        val ticket=l.v2.call(a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to l.processEpoch,"rootId" to a.rootId,
            "producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number("settle"),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "settle"),"nativeDispatcher").getJSONObject("ticket")
        val handle=l.v2.call(a,"stageRequest",obj("ticket" to ticket,"expectedNext" to status.getJSONObject("lanes").getJSONObject("settle").number("nextSeq"),"command" to obj("businessMethod" to "end","payload" to obj("handle" to parent))),"nativeDispatcher").getJSONObject("handle")
        error("IntentOwnerMismatch"){l.v2.call(a,"executeRequest",obj("handle" to handle),"nativeDispatcher")}
        assertEquals("Running",row("participant",parent)!!.text("state"));assertEquals(0,count("operation_receipt"))
        assertEquals("Cancelled",l.v2.call(a,"cancelUnaccepted",obj("handle" to handle),"nativeDispatcher").text("disposition"))
        l.v2.call(a,"consumeRequest",obj("handle" to handle,"consumption" to "observed"),"nativeDispatcher");l.v2.call(a,"ackRequest",obj("handle" to handle),"nativeDispatcher")
        assertEquals("Running",row("participant",parent)!!.text("state"));call("end","handle" to parent);assertEquals(0,count("participant"))
    }
    @Test fun receiptCursorAndAckFaultsKeepOriginalCleanupUntilTheSameRequestCommits() {
        val b=call("acquireStop","ownerId" to "same-owner","ttlMs" to 30000L)
        val fields=arrayOf<Pair<String,Any?>>("barrierId" to b.text("barrierId"),"ownerId" to "same-owner","generation" to b.number("generation"))
        for(point in 0..2) {
            val fault={throw ControlError("StorageWait")}
            when(point){0->l.v2.beforeReceiptForTest=fault;1->l.v2.beforeCursorForTest=fault;2->l.v2.beforeCommitForTest=fault}
            error("StorageWait"){call("releaseStop",*fields)}
            l.v2.beforeReceiptForTest=null;l.v2.beforeCursorForTest=null;l.v2.beforeCommitForTest=null
            assertEquals("Held",row("barrier",b.text("barrierId"))!!.text("state"));assertEquals(0,count("operation_receipt"));assertEquals(1,count("request_head"))
        }
        l.v2.beforeAckCommitForTest={throw ControlError("StorageWait")}
        error("StorageWait"){call("releaseStop",*fields)}
        assertEquals("Released",row("barrier",b.text("barrierId"))!!.text("state"));assertEquals(1,count("operation_receipt"))
        val original=a.nativePending.getValue("settle").getJSONObject("handle").toString()
        l.v2.beforeAckCommitForTest=null
        assertEquals("Released",call("releaseStop",*fields).text("code"));assertEquals(0,count("barrier"));assertEquals(0,count("operation_receipt"))
        assertEquals("AlreadyAcked",l.v2.call(a,"ackRequest",obj("handle" to JSONObject(original)),"nativeDispatcher").text("disposition"))
    }
    @Test fun failedBootstrapEndRequiresOriginalConsumerAndDoesNotVerifyOrEndLaterBootstrap() {
        db.close();db=SQLiteDatabase.create(null);l=CampaignLedger(db,uuid(),{now},{now});a=l.v2.attach(uuid())
        val first=call("beginBootstrap");val status=l.v2.call(a,"status",obj("protocol" to 2),"nativeDispatcher")
        val ticket=l.v2.call(a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to l.processEpoch,"rootId" to a.rootId,
            "producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),"intentOrdinal" to 1L,"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "settle"),"nativeDispatcher").getJSONObject("ticket")
        val handle=l.v2.call(a,"stageRequest",obj("ticket" to ticket,"expectedNext" to 1L,"command" to obj("businessMethod" to "bootstrapActualEnd","payload" to obj("capability" to first.text("capability")))),"nativeDispatcher").getJSONObject("handle")
        error("IntentOwnerMismatch"){l.v2.call(a,"executeRequest",obj("handle" to handle),"nativeDispatcher")}
        assertEquals(first.text("capability"),l.v2Read("control","1")!!.getJSONObject("bootstrap").text("id"))
        l.v2.call(a,"cancelUnaccepted",obj("handle" to handle),"nativeDispatcher");l.v2.call(a,"consumeRequest",obj("handle" to handle,"consumption" to "observed"),"nativeDispatcher");l.v2.call(a,"ackRequest",obj("handle" to handle),"nativeDispatcher")
        call("bootstrapActualEnd","capability" to first.text("capability"));assertEquals("Recovering",l.v2.call(a,"status",obj("protocol" to 2)).text("health"))
        val next=call("beginBootstrap");assertNotEquals(first.text("capability"),next.text("capability"))
        call("bootstrapActualEnd","capability" to first.text("capability"))
        assertEquals(next.text("capability"),l.v2Read("control","1")!!.getJSONObject("bootstrap").text("id"))
    }

}
