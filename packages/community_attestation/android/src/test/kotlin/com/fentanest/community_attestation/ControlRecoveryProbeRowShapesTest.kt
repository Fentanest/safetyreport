package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/** D221 plan v2 §3.4: routing CONTROL_ONLY into recovery must not catch a healthy phone. Every row shape
 * the current writer leaves behind, and every shape the v2.7.5 writer wrote (copied from its source,
 * `git show v2.7.5:…/CampaignLedger.kt`, cited per row), probes HEALTHY. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryProbeRowShapesTest {
    private fun probe(w:K1aWorld)=ControlRecoveryProbe(ControlRecoveryIo(w.app,w.root){w.owner!!.storageProof().check()}).inspect()
    @Test fun currentWriterRowsProbeHealthy():Unit=K1aWorld(withOwner=true).use {w ->
        SQLiteDatabase.openOrCreateDatabase(w.control,null).use {db ->
            db.disableWriteAheadLogging()
            val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val a=ledger.v2.attach(uuid())
            try {
                val boot=ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject());val d=uuid()
                ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to d))
                val driver=ledger.v2.nativeRequest(a,"enterOrCoalesceDriver",obj("dbUuid" to d)).text("handle")
                ledger.v2.nativeRequest(a,"dbResetObserved",obj("handle" to driver,"observedDbUuid" to uuid()))
                ledger.v2.nativeRequest(a,"end",obj("handle" to driver))
                ledger.v2.nativeRequest(a,"acquireStop",obj("ownerId" to "row-shapes","ttlMs" to 30000L))
                val counts=CampaignLedger.tables.associateWith {ledger.v2Count(it)}
                check(counts.getValue("barrier")>0 && counts.getValue("request_stream")>0 && counts.getValue("request_producer")>0){counts} // ended participants are collected; their shapes are in the v2.7.5 matrix below
            }finally {a.completionSession.serial.shutdownNow()}
        }
        assertEquals(RecoveryProbeKind.HEALTHY,probe(w).kind)
    }
    @Test fun v275WriterRowShapesProbeHealthy():Unit=K1aWorld(withOwner=true).use {w ->
        w.ledger()
        val e=uuid();val p=uuid();val epoch=uuid();val rows=listOf(
            // v2.7.5 CampaignLedger.kt:229-231 reserve(), :388 Running, :200/:216 Revoking/Fenced, :236 Ended
            "participant" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"unit" to "U-C.local","parentHandle" to uuid(),"covered" to true,"state" to "Reserved"),
            "participant" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"unit" to "U-M2","parentHandle" to uuid(),"covered" to false,"state" to "Running","evaluationRequested" to true),
            "participant" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"unit" to "U-N","parentHandle" to uuid(),"covered" to true,"state" to "Revoking"),
            "participant" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"unit" to "U-N","parentHandle" to uuid(),"covered" to true,"state" to "Fenced"),
            "participant" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"unit" to "U-R","parentHandle" to uuid(),"covered" to true,"state" to "Ended","endReason" to "process_gone"),
            // :400 business_write Granted, :409 InUse, :233 Closed; :448 protected kinds with barrier/generation
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"holderHandle" to uuid(),"dbUuid" to uuid(),"kind" to "business_write","state" to "Granted"),
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"holderHandle" to uuid(),"dbUuid" to uuid(),"kind" to "business_write","state" to "InUse"),
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"holderHandle" to uuid(),"dbUuid" to uuid(),"kind" to "business_write","state" to "Closed"),
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"barrierId" to uuid(),"generation" to 3,"kind" to "community_prepare","state" to "Granted"),
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"barrierId" to uuid(),"generation" to 3,"kind" to "personal_destructive","state" to "Closed"),
            "permit" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"dbUuid" to uuid(),"barrierId" to uuid(),"generation" to 3,"kind" to "db_reset","state" to "InUse"),
            // :426 Held (no origin field in v2.7.5), :180 Stale, :424/:438 Released
            "barrier" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"ownerId" to "owner","generation" to 2,"state" to "Held","deadlineElapsedMs" to 31000L),
            "barrier" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"ownerId" to "owner","generation" to 1,"state" to "Stale","deadlineElapsedMs" to 1000L),
            "barrier" to obj("id" to uuid(),"engineId" to e,"processEpoch" to p,"ownerId" to "owner","generation" to 0,"state" to "Released","deadlineElapsedMs" to 1000L),
            // :327 receipt, :246 delivery, :263/:266 intent, :535 unit_retry/evaluation_event, :276 evaluation id-only
            "operation_receipt" to obj("id" to uuid(),"digest" to digest("x"),"result" to obj("code" to "Ready"),"processEpoch" to p,"engineId" to e),
            "delivery" to obj("id" to "7","ledgerEpoch" to epoch,"seq" to 7,"intentId" to uuid(),"requestUuid" to uuid(),"uniqueName" to "ccw:${epoch.replace("-","")}:7","state" to "Finished","finishReason" to "process_gone"),
            "intent" to obj("id" to uuid(),"dbUuid" to uuid(),"semantic" to "Ready","absDueMs" to 1000L,"constraints" to obj(),"state" to "Obsolete"),
            "unit_retry" to obj("id" to "U-N:${uuid()}","count" to 1,"code" to "Ready"),
            "evaluation_event" to obj("id" to "outcome:${uuid()}","digest" to digest("y"),"result" to obj("count" to 1)),
            "evaluation_event" to obj("id" to "revoke:${uuid()}"))
        SQLiteDatabase.openDatabase(w.control.path,null,SQLiteDatabase.OPEN_READWRITE).use {db ->
            for((table,row) in rows)db.execSQL("INSERT INTO $table(id,body) VALUES(?,?)",arrayOf(row.text("id"),row.toString()))
        }
        assertEquals(RecoveryProbeKind.HEALTHY,probe(w).kind)
    }
}
