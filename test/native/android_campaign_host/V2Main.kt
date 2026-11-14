package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File

/** Test-only trusted attachment entry; runs unchanged production v2/ledger against JDBC SQLite.
 * JSON lines use {method,args}. op=snapshot/native_request/clock/restart
 * are harness controls. No expected projections are accepted and no transition is simulated. */
object CampaignV2Host {
    @JvmStatic fun main(args:Array<String>) {
        require(args.size==1)
        val directory=File(args[0]).also {it.mkdirs()}
        val path=File(directory,"android-control.db").path
        var now=1000000L
        var db=SQLiteDatabase(path)
        var ledger=CampaignLedger(db,uuid(),{now},{now})
        var attached:CampaignAttachment?=null
        var golden:CampaignV2GoldenDriver?=null
        fun vectors()=JSONObject(File(System.getProperty("campaign.control.vectors") ?: error("missing contract path")).readText())
        try {
            generateSequence(::readLine).forEach {line ->
                val response=try {
                    val command=JSONObject(line)
                    require(!command.has("expect"))
                    fun attachment()=attached ?: ledger.v2.attach(uuid()).also {attached=it}
                    when(command.optString("op")) {
                        "golden_reset" -> {
                            golden?.close()
                            golden=CampaignV2GoldenDriver(vectors()).also {it.reset(command.getJSONObject("seed"))}
                            obj("ok" to true)
                        }
                        "golden_action" -> (golden ?: error("golden_reset required")).act(command.getString("action"),command.optJSONObject("args") ?: JSONObject())
                        "golden_snapshot" -> (golden ?: error("golden_reset required")).snapshot()
                        "clock" -> {now=Math.addExact(now,command.getLong("by"));obj("ok" to true)}
                        "restart" -> {
                            db.close();db=SQLiteDatabase(path);ledger=CampaignLedger(db,uuid(),{now},{now});attached=null
                            obj("ok" to true,"processEpoch" to ledger.processEpoch)
                        }
                        "counts" -> obj(*CampaignLedger.tables.map {table -> table to db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}}.toTypedArray())
                        "snapshot" -> {
                            val status=ledger.v2.call(attachment(),"status",obj("protocol" to 2))
                            obj("rows" to obj(*CampaignLedger.tables.map {table -> table to db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}}.toTypedArray()),
                                "lanes" to status.getJSONObject("lanes"))
                        }
                        "native_request" -> {
                            val a=attachment();val business=command.getJSONObject("args");val lane=controlV2Lane(business.text("businessMethod"))
                            val status=ledger.v2.call(a,"status",obj("protocol" to 2),"nativeDispatcher")
                            val issued=ledger.v2.call(a,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,
                                "rootId" to a.rootId,"producer" to "nativeDispatcher","producerCapability" to a.capabilities.getValue("nativeDispatcher"),
                                "intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to (ledger.v2Transaction {ledger.nativeConsumer(a,business.getJSONObject("payload"))} ?: uuid()),"lane" to lane),"nativeDispatcher")
                            val staged=ledger.v2.call(a,"stageRequest",obj("ticket" to issued.getJSONObject("ticket"),"expectedNext" to status.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to business),"nativeDispatcher")
                            val handle=staged.getJSONObject("handle")
                            val value=ledger.v2.call(a,"executeRequest",obj("handle" to handle),"nativeDispatcher")
                            ledger.v2.call(a,"consumeRequest",obj("handle" to handle,"consumption" to "metadata_registered"),"nativeDispatcher")
                            ledger.v2.call(a,"ackRequest",obj("handle" to handle),"nativeDispatcher")
                            value
                        }
                        "attach","status" -> ledger.v2.call(attachment(),"status",obj("protocol" to 2),command.optString("producer","dartRoot"))
                        else -> ledger.v2.call(attachment(),command.getString("method"),command.getJSONObject("args"),command.optString("producer","dartRoot"))
                    }
                }catch(e:Exception) {
                    val code=(e as? ControlError)?.code ?: "Fault"
                    controlV2ErrorEnvelope(code)
                }
                println(response.toString());System.out.flush()
            }
        }finally {golden?.close();db.close()}
    }
}
