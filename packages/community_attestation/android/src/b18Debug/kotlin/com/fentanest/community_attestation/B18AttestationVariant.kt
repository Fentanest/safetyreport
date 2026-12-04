package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import java.io.File

/** Linked by the isolated activity to verify that this library selected b18Debug. */
object B18AttestationVariant {
    fun marker(): String = "SR_B18_ATTESTATION_VARIANT_V1"

    fun observe(step: (String) -> Unit) {
        ControlRecoveryIo.processCutForTest = step
        CampaignLedger.creationStepForTest = step
    }

    fun seedControl(app: Context, damaged: Boolean) {
        val target = File(app.noBackupFilesDir, "campaign_control_v1.db")
        check(target.createNewFile())
        SQLiteDatabase.openDatabase(target.path, null, SQLiteDatabase.OPEN_READWRITE).use { db ->
            if (!damaged) {
                db.disableWriteAheadLogging()
                db.rawQuery("PRAGMA journal_mode=DELETE", null).use {
                    check(it.moveToFirst() && it.getString(0) == "delete")
                }
            }
            val ledger = CampaignLedger(db, uuid(), { 1000L }, { 1000000L })
            // Synthetic bound row; neither this seed nor its damaged auxiliary
            // row supplies an outcome to the real observe path.
            ledger.v2Transaction {
                val row = checkNotNull(ledger.v2Read("control", "1"))
                row.put("boundDbUuid", uuid()).put("health", "Ready")
                ledger.v2Write("control", "1", row)
            }
            if (damaged) {
                db.execSQL("INSERT INTO barrier(id,body) VALUES(?,?)", arrayOf(uuid(), "{broken"))
            }
        }
    }

    fun seedSequence(app: Context) {
        check(AttestationRuntime.get(app).nextSequence("b".repeat(64)) == 1L)
    }
}
