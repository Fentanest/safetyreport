package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File

/** Literal 100k completed requests on one live native root; no fake transition/capacity model. */
object CampaignV2LongRun {
    @JvmStatic fun main(args:Array<String>) {
        val directory=File(args[0]).also {it.mkdirs()}
        val iterations=args.getOrNull(1)?.toInt() ?: 100000
        val db=SQLiteDatabase(File(directory,"long-run.db").path)
        val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L})
        val attachment=ledger.v2.attach(uuid())
        fun count(table:String)=db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}
        fun call(m:String,v:JSONObject)=ledger.v2.call(attachment,m,v)
        var workSeq=1L;var settleSeq=1L;var workOrdinal=1L;var settleOrdinal=1L
        val initial=call("status",obj("protocol" to 2))
        val base=obj("protocol" to 2,"ledgerEpoch" to initial.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to attachment.rootId,
            "producer" to "dartRoot","producerCapability" to attachment.capabilities.getValue("dartRoot"))
        fun execute(method:String,payload:JSONObject):JSONObject {
            val lane=controlV2Lane(method);val seq=if(lane=="work")workSeq else settleSeq
            val ordinal=if(lane=="work")workOrdinal else settleOrdinal
            val issued=call("issueIntentTicket",JSONObject(base.toString()).put("lane",lane).put("intentOrdinal",ordinal).put("intentNonce",uuid()).put("consumerOwner",uuid()))
            val staged=call("stageRequest",obj("ticket" to issued.getJSONObject("ticket"),"expectedNext" to seq,"command" to obj("businessMethod" to method,"payload" to payload)))
            val handle=staged.getJSONObject("handle")
            val value=call("executeRequest",obj("handle" to handle)).getJSONObject("reply").getJSONObject("result")
            call("consumeRequest",obj("handle" to handle,"consumption" to "metadata_registered"));call("ackRequest",obj("handle" to handle))
            if(lane=="work") {workSeq++;workOrdinal++}else {settleSeq++;settleOrdinal++}
            return value
        }
        try {
            val b=execute("beginBootstrap",JSONObject());val database=uuid()
            execute("bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
            val start=System.nanoTime();val demand=call("status",obj("protocol" to 2)).number("evaluationReqSeq")
            repeat(iterations) {i ->
                execute("requestEvaluation",obj("dbUuid" to database))
                if((i+1)%1000==0 || i==iterations-1) {
                    check(count("operation_receipt")==0L);check(count("request_head")==0L);check(count("evaluation_event")==0L)
                    check(count("request_stream")==3L);check(count("request_producer")==6L)
                }
                if((i+1)%10000==0 || i==iterations-1) {
                    println("progress=${i+1} elapsed_ms=${(System.nanoTime()-start)/1000000} receipts=${count("operation_receipt")} streams=${count("request_stream")} producers=${count("request_producer")}");System.out.flush()
                }
            }
            val final=call("status",obj("protocol" to 2));check(final.number("evaluationReqSeq")==demand+iterations)
            check(final.getJSONObject("lanes").getJSONObject("work").number("acceptedThrough")==workSeq-1)
            println("PASS real SQLite $iterations completed requests one process/root; receipts=0 heads=0 evaluation_events=0; demand exact; protocol cursor exact")
        }finally {db.close()}
    }
}
