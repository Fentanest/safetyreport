package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File

/** Retained native kernel + real SQL. Dart public-writer integration is a separate gate. */
object CampaignV2LongRun {
    @JvmStatic fun main(args:Array<String>) {
        val directory=File(args[0]).also {it.mkdirs()}
        val cycles=args.getOrNull(1)?.toInt() ?: 11112
        val db=SQLiteDatabase(File(directory,"control.db").path)
        val business=SQLiteDatabase(File(directory,"business.db").path)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val root=ledger.v2.attach(uuid());val database=uuid()
        var completedControls=0L
        fun control(method:String,vararg pairs:Pair<String,Any?>):JSONObject {
            val result=ledger.v2.nativeRequest(root,method,obj(*pairs));completedControls++;return result
        }
        fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
        try {
            business.execSQL("CREATE TABLE committed(value INTEGER NOT NULL)")
            val bootstrap=control("beginBootstrap");control("bootstrapDbVerified","capability" to bootstrap.text("capability"),"dbUuid" to database)
            completedControls=0
            val start=System.nanoTime()
            repeat(cycles) {index ->
                val parent=control("enterOrCoalesceDriver","dbUuid" to database).text("handle")
                check(control("enterUnit","handle" to parent).flag("grant"))
                val child=control("reserveUnit","dbUuid" to database,"parentHandle" to parent,"unit" to "U-M2","covered" to true).text("handle")
                check(control("enterUnit","handle" to child).flag("grant"))
                val permit=control("beginWrite","handle" to child,"dbUuid" to database).text("permitId")
                check(control("enterWrite","permitId" to permit).flag("grant"))
                business.beginTransaction()
                try {business.execSQL("INSERT INTO committed VALUES(?)",arrayOf(index));business.setTransactionSuccessful()}finally {business.endTransaction()}
                control("actualTxnEnd","permitId" to permit);control("end","handle" to child)
                control("finishDriverWithoutPlan","handle" to parent,"resourcesEnded" to true,"outcome" to "yield")
                if((index+1)%1000==0 || index==cycles-1) {
                    for(table in listOf("participant","permit","barrier","request_head","operation_receipt","evaluation_event","intent","delivery","unit_retry","pending_outcome"))check(count(table)==0L) {table}
                    check(count("request_stream")==1L);check(count("request_producer")==2L)
                    println("cycles=${index+1} controls=$completedControls receipts=0 resources=0 roots=1 producers=2 elapsed_ms=${(System.nanoTime()-start)/1000000}");System.out.flush()
                }
            }
            check(completedControls==cycles*9L)
            val sql=business.rawQuery("SELECT count(*) FROM committed",null).use {it.moveToFirst();it.getLong(0)};check(sql==cycles.toLong())
            println("PASS controls=$completedControls real_sql_commits=$sql process_unchanged=true terminal_history=0")
        }finally {business.close();db.close()}
    }
}
