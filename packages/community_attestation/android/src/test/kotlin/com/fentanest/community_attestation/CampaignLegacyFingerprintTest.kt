package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File

/** D244 legacy row fingerprint (§5.1). Fail-first: no fingerprint is written yet,
 * every positive requirement below fails. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignLegacyFingerprintTest {
    private val files=mutableListOf<File>()
    private var dbs=mutableListOf<SQLiteDatabase>()
    @After fun close() {
        CampaignLedger.creationStepForTest=null
        dbs.forEach {try {it.close()}catch(_:Exception){}}
        files.forEach {it.delete()}
    }
    private fun seed(extra: Map<String, Any?> = emptyMap(), remove: Set<String> = emptySet(), business: Map<String, Int> = emptyMap()): File {
        val file=File.createTempFile("legacy-v275-",".db");files.add(file)
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        for(t in listOf("control","intent","delivery","unit_retry"))db.execSQL("CREATE TABLE $t(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
        val row=obj("schemaVersion" to 1,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
            "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,"resetState" to "Ready",
            "processEpoch" to uuid(),"health" to "Recovering","lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
        extra.forEach {(k,v) ->row.put(k,v)}
        remove.forEach {row.remove(it)}
        db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",row.toString()))
        business.forEach {(table,n) ->repeat(n) {i ->db.execSQL("INSERT INTO $table(id,body) VALUES(?,?)",arrayOf("$table-$i",obj("id" to "$table-$i").toString()))}}
        db.close();dbs.remove(db)
        return file
    }
    private fun open(file:File):CampaignLedger {
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        return CampaignLedger(db,uuid(),{1000L},{1000000L})
    }
    private fun fp(ledger:CampaignLedger)=ledger.v2Read("control","1")!!.getJSONObject("legacyRowFingerprint")
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}

    @Test fun v275ExactRowRecordsEligibleFingerprint() {
        val ledger=open(seed())
        val f=fp(ledger)
        assertEquals(1L,f.number("fromSchema"));assertEquals("v275_app_start_shape",f.text("shape"))
        assertTrue(f.flag("neverBoundAtFirstOpen"))
        val b=f.getJSONObject("businessRowsAtFirstOpen")
        assertEquals(0L,b.number("intent"));assertEquals(0L,b.number("delivery"));assertEquals(0L,b.number("unit_retry"))
    }
    @Test fun leftoverBootstrapKeyIsExcludedFromShape() {
        val ledger=open(seed(mapOf("bootstrap" to obj("id" to uuid(),"engineId" to uuid()))))
        assertEquals("v275_app_start_shape",fp(ledger).text("shape"))
    }
    @Test fun boundKeysMakeShapeOtherAndNeverBoundFalse() {
        for(extra in listOf(mapOf("boundDbUuid" to uuid()),mapOf("bootstrapVerified" to obj("engineId" to uuid())),mapOf("resetTargetUuid" to uuid()))) {
            val f=fp(open(seed(extra)))
            assertEquals("other",f.text("shape"));assertFalse(f.flag("neverBoundAtFirstOpen"))
        }
    }
    @Test fun foreignKeyMakesShapeOther() {
        val f=fp(open(seed(mapOf("someFutureKey" to 1))))
        assertEquals("other",f.text("shape"))
    }
    @Test fun missingKeyMakesShapeOther() {
        val f=fp(open(seed(remove=setOf("health"))))
        assertEquals("other",f.text("shape"))
    }
    @Test fun businessRowsAreRecorded() {
        val f=fp(open(seed(business=mapOf("intent" to 2,"delivery" to 1))))
        val b=f.getJSONObject("businessRowsAtFirstOpen")
        assertEquals(2L,b.number("intent"));assertEquals(1L,b.number("delivery"));assertEquals(0L,b.number("unit_retry"))
    }
    @Test fun freshRowGetsNoFingerprint() {
        val file=File.createTempFile("fresh-",".db");files.add(file)
        val ledger=open(file)
        assertFalse(ledger.v2Read("control","1")!!.has("legacyRowFingerprint"))
    }
    @Test fun upgradedRowWithoutFingerprintStaysIneligible() {
        val file=seed()
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val c=ledger.v2Read("control","1")!!
        c.remove("legacyRowFingerprint");ledger.v2Transaction {ledger.v2Write("control","1",c)}
        db.close();dbs.remove(db)
        assertFalse(open(file).v2Read("control","1")!!.has("legacyRowFingerprint"))
    }
    @Test fun fingerprintIsImmutableAcrossReopens() {
        val file=seed()
        val first=fp(open(file)).toString()
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val c=ledger.v2Read("control","1")!!
        c.put("boundDbUuid",uuid());ledger.v2Transaction {ledger.v2Write("control","1",c)}
        db.close();dbs.remove(db)
        assertEquals(first,fp(open(file)).toString())
    }
    @Test fun fingerprintNeverRewrittenEvenIfSchemaStillOne() {
        val file=seed()
        val first=fp(open(file)).toString()
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val c=ledger.v2Read("control","1")!!
        c.put("schemaVersion",1);ledger.v2Transaction {ledger.v2Write("control","1",c)}
        db.close();dbs.remove(db)
        assertEquals(first,fp(open(file)).toString())
    }
    @Test fun failedUpgradeLeavesNoPartialFingerprint() {
        val file=seed()
        CampaignLedger.creationStepForTest={point ->if(point=="control_before_write")throw ControlError("StorageWait")}
        error("StorageWait"){open(file)}
        CampaignLedger.creationStepForTest=null
        val f=fp(open(file))
        assertEquals("v275_app_start_shape",f.text("shape"));assertTrue(f.flag("neverBoundAtFirstOpen"))
    }
    @Test fun bindPreservesFingerprintBytes() {
        val file=seed()
        val before=fp(open(file)).toString()
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val session=NativeCompletionSession.engine()
        try {
            val root=ledger.v2.attach(session.engineId,session)
            val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject())
            val database=uuid()
            ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
            assertEquals(before,ledger.v2Read("control","1")!!.getJSONObject("legacyRowFingerprint").toString())
        } finally {session.serial.shutdownNow();db.close();dbs.remove(db)}
    }
}
