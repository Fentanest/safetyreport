package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import java.io.File

/** Intentional v2.7.5 defect baseline, not the post-B product requirement.
 * B must replace the sticky-pressure assertion with same-process recovery.
 * Actual unchanged CampaignLedger/Input + real JDBC SQLite; not Android JNI. */
object CapacityBaseline {
    @JvmStatic fun main(args:Array<String>) {
        val path=File(args[0],"capacity-v275.db").path
        var db=SQLiteDatabase(path)
        val engine=uuid();val database=uuid();var now=1000000L
        var ledger=CampaignLedger(db,uuid(),{now},{now})
        fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
        fun call(method:String,vararg fields:Pair<String,Any?>):org.json.JSONObject {
            val s=ledger.observe(engine)
            val a=if(method=="beginBootstrap") obj("protocol" to 1,"requestId" to uuid()) else obj("protocol" to 1,"requestId" to uuid(),"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),*fields)
            if(method=="unitRetry")a.remove("requestId")
            return ledger.call(method,a,engine)
        }
        fun bind() {val b=call("beginBootstrap");call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)}
        fun rejectsAdmission() {
            val before=count("participant")
            try {call("enterOrCoalesceDriver","dbUuid" to database);error("CapacityWait required")}
            catch(e:ControlError){check(e.code=="CapacityWait")}
            check(count("participant")==before)
        }
        try {
            bind()
            val h=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");check(call("enterUnit","handle" to h).flag("grant"))
            val u=call("reserveUnit","dbUuid" to database,"parentHandle" to h,"unit" to "U-R","covered" to true).text("handle");call("enterUnit","handle" to u)
            val permit=call("beginWrite","handle" to u,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to permit)
            db.beginTransaction()
            try {
                val missing=19999L-count("operation_receipt")
                for(i in 0 until missing) {
                    val id="baseline-$i"
                    db.execSQL("INSERT INTO operation_receipt(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id,"digest" to "baseline","engineId" to engine,"processEpoch" to ledger.processEpoch,"result" to obj("code" to "Closed","grant" to false)).toString()))
                }
                db.setTransactionSuccessful()
            } finally {db.endTransaction()}
            check(count("operation_receipt")==19999L)
            check(call("heartbeat","handle" to h).text("code")=="Running")
            check(count("operation_receipt")==20000L)
            rejectsAdmission();check(ledger.observe(engine).flag("capacityWait"))
            for(method in listOf("heartbeat","beginWrite")) {
                try {
                    if(method=="heartbeat")call(method,"handle" to h) else call(method,"handle" to u,"dbUuid" to database)
                    error("non-cleanup call must wait")
                } catch(e:ControlError) {check(e.code=="CapacityWait")}
            }
            check(count("permit")==1L)
            check(ledger.observe(engine).text("health")=="Ready")
            check(call("unitRetry","dbUuid" to database,"unit" to "U-R","workIdentity" to "baseline").text("code")=="Ready")
            check(count("operation_receipt")==20000L)
            println("PASS v275 boundary: 19999 -> 20000 accepted; next admission rejected atomically")
            // Fault/measurement-only deletion proves the v1 latch, not a repair.
            db.execSQL("DELETE FROM operation_receipt WHERE id LIKE 'baseline-%'")
            check(count("operation_receipt")<20000L)
            rejectsAdmission();check(ledger.observe(engine).flag("capacityWait"))
            println("PASS v275 defect: pressure remains after actual row count drops")
            val retained=count("operation_receipt")
            check(call("actualTxnEnd","permitId" to permit).text("code")=="Closed")
            call("revoke","handle" to h)
            check(call("end","handle" to u).text("code")=="Ended")
            check(call("end","handle" to h).text("code")=="Ended")
            check(count("operation_receipt")==retained)
            println("PASS v275 full/latched pressure: real close/revoke/end still confirm without new receipts")
            val old=ledger.processEpoch
            db.close();db=SQLiteDatabase(path);ledger=CampaignLedger(db,uuid(),{now},{now})
            check(old!=ledger.processEpoch);check(count("participant")==0L);check(count("permit")==0L);check(count("operation_receipt")==0L)
            bind();check(!ledger.observe(engine).flag("capacityWait"))
            val newHandle=call("enterOrCoalesceDriver","dbUuid" to database).text("handle")
            check(call("enterUnit","handle" to newHandle).flag("grant"))
            println("PASS v275 new process: old control history removed, bootstrap and admission recover")
        } finally {db.close()}
    }
}
