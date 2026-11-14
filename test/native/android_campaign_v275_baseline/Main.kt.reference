package com.fentanest.community_attestation
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File
/** JSON-lines transport only. No replacement grant, capacity or retry logic. */
fun main(args:Array<String>) {
    val db=SQLiteDatabase(File(args[0],"android-control.db").path)
    var now=1000000L
    val ledger=CampaignLedger(db,uuid(),{now},{now})
    try {
        generateSequence(::readLine).forEach { line ->
            val reply=try {
                val cmd=JSONObject(line)
                when(cmd.optString("op")) {
                    "capacity" -> {
                        val count=db.rawQuery("SELECT count(*) FROM operation_receipt",null).use {it.moveToFirst();it.getInt(0)}
                        db.beginTransaction()
                        try {
                            repeat(20000-count) { i ->
                                val id="fixture-$i"
                                db.execSQL("INSERT INTO operation_receipt(id,body) VALUES(?,?)",arrayOf(id,obj("id" to id).toString()))
                            }
                            db.setTransactionSuccessful()
                        } finally {db.endTransaction()}
                        obj("ok" to true)
                    }
                    "clock" -> {now+=cmd.getLong("by");obj("ok" to true)}
                    else -> ledger.call(cmd.getString("method"),cmd.getJSONObject("args"),cmd.getString("engine"))
                }
            }catch(e:Exception){obj("error" to ((e as? ControlError)?.code ?: "Fault"))}
            println(reply.toString());System.out.flush()
        }
    } finally {db.close()}
}
