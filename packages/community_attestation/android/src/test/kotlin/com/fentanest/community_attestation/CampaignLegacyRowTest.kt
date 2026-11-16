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

/** D244 status legacyRow (contract §5.1 observation). Fail-first: status() has no
 * legacyRow yet, so every positive requirement fails. Null-cases are guards. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignLegacyRowTest {
    private val files=mutableListOf<File>()
    private var dbs=mutableListOf<SQLiteDatabase>()
    @After fun close() {
        dbs.forEach {try {it.close()}catch(_:Exception){}}
        files.forEach {it.delete()}
    }
    private fun seed(extra: Map<String, Any?> = emptyMap(), business: Map<String, Int> = emptyMap()):File {
        val file=File.createTempFile("legacy-v275-",".db");files.add(file)
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        for(t in listOf("control","intent","delivery","unit_retry"))db.execSQL("CREATE TABLE $t(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
        val row=obj("schemaVersion" to 1,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
            "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,"resetState" to "Ready",
            "processEpoch" to uuid(),"health" to "Recovering","lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
        extra.forEach {(k,v) ->row.put(k,v)}
        db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",row.toString()))
        business.forEach {(table,n) ->repeat(n) {i ->db.execSQL("INSERT INTO $table(id,body) VALUES(?,?)",arrayOf("$table-$i",obj("id" to "$table-$i").toString()))}}
        db.close();dbs.remove(db)
        return file
    }
    private fun statusOf(file:File,mutate:((CampaignLedger)->Unit)?=null):JSONObject {
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val session=NativeCompletionSession.engine()
        try {
            val root=ledger.v2.attach(session.engineId,session)
            mutate?.invoke(ledger)
            return ledger.v2.call(root,"status",obj("protocol" to 2))
        } finally {session.serial.shutdownNow()}
    }

    @Test fun eligibleRowReportsNeverBound() {
        val status=statusOf(seed())
        assertEquals("v275_never_bound",status.text("legacyRow"))
    }
    @Test fun boundRowReportsNull() {
        val status=statusOf(seed(mapOf("boundDbUuid" to uuid())))
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun verifiedRowReportsNull() {
        val status=statusOf(seed(mapOf("bootstrapVerified" to obj("engineId" to uuid()))))
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun resetTargetReportsNull() {
        val status=statusOf(seed(mapOf("resetTargetUuid" to uuid())))
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun otherShapeReportsNull() {
        val status=statusOf(seed(mapOf("someFutureKey" to 1)))
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun recoveryCandidateReportsNull() {
        val status=statusOf(seed()) {
            val c=it.v2Read("control","1")!!
            c.put("recoveryCandidate",obj("format" to 1));it.v2Transaction {it.v2Write("control","1",c)}
        }
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun activeBootstrapReportsNull() {
        val status=statusOf(seed()) {
            val c=it.v2Read("control","1")!!
            c.put("bootstrap",obj("id" to uuid()));it.v2Transaction {it.v2Write("control","1",c)}
        }
        assertTrue(status.isNull("legacyRow"))
    }
    @Test fun businessRowsAtFirstOpenReportNull() {
        val status=statusOf(seed(business=mapOf("intent" to 1)))
        assertTrue(status.isNull("legacyRow"))
    }
    private fun mutatedStatus(mutator:(JSONObject)->Unit):JSONObject {
        return statusOf(seed()) {
            val c=it.v2Read("control","1")!!
            mutator(c);it.v2Transaction {it.v2Write("control","1",c)}
        }
    }
    @Test fun currentBarrierActivityReportsNull() {
        assertTrue(mutatedStatus {it.put("barrierGeneration",1)}.isNull("legacyRow"))
    }
    @Test fun resetInProgressReportsNull() {
        assertTrue(mutatedStatus {it.put("resetState","InProgress")}.isNull("legacyRow"))
    }
    @Test fun activeDriverReportsNull() {
        assertTrue(mutatedStatus {it.put("activeDriver",uuid())}.isNull("legacyRow"))
    }
    @Test fun plannerKeyReportsNull() {
        assertTrue(mutatedStatus {it.put("planner",uuid())}.isNull("legacyRow"))
    }
    @Test fun bindFlipsLegacyRowToNullButKeepsFingerprint() {
        val file=seed()
        val db=SQLiteDatabase.openOrCreateDatabase(file,null);dbs.add(db)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val session=NativeCompletionSession.engine()
        try {
            val root=ledger.v2.attach(session.engineId,session)
            assertEquals("v275_never_bound",ledger.v2.call(root,"status",obj("protocol" to 2)).text("legacyRow"))
            val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject())
            val database=uuid()
            ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
            val after=ledger.v2.call(root,"status",obj("protocol" to 2))
            assertTrue(after.isNull("legacyRow"))
            val fp=ledger.v2Read("control","1")!!.getJSONObject("legacyRowFingerprint")
            assertEquals("v275_app_start_shape",fp.text("shape"));assertTrue(fp.flag("neverBoundAtFirstOpen"))
        } finally {session.serial.shutdownNow();db.close();dbs.remove(db)}
    }
}
