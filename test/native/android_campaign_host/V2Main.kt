package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import java.io.File
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException

/** JSON-lines test facade over the production session, protocol and SQLite. No expected verdicts enter here. */
object CampaignV2Host {
    @JvmStatic fun main(args:Array<String>) {
        require(args.size==1)
        val directory=File(args[0]).also {it.mkdirs()};var now=1000000L
        val state=CampaignHostStorage(File(directory,"android-control.db").path) {now}
        var golden:CampaignV2GoldenDriver?=null
        val progress=CompletionHostPort({state.session},{println(it.toString());System.out.flush()},true)
        try {
            progress.commands().forEach {c ->
                var lifecycle=false
                val response=try {
                    require(!c.has("expect"))
                    val op=if(c.optString("method").startsWith("worker."))c.getString("method") else c.optString("op")
                    when(op) {
                        "new_session"->{state.newSession(c.text("kind"),c.optString("task").takeIf {it.isNotEmpty()});state.snapshot()}
                        "use_session"->{state.useSession(c.text("sessionId"));state.snapshot()}
                        "currentSession","current_session","snapshot"->state.snapshot()
                        "stop_admission"->state.serial {state.session.stopAdmission();state.snapshot()}
                        "worker.ready","worker_ready"->{
                            lifecycle=true
                            val args=c.opt("args") ?: JSONObject.NULL
                            if(!controlV2Matches(controlV2Schemas.getJSONObject("workerReadyArgs"),args))invalid()
                            state.serial {state.session.ready(state.task ?: throw ControlError("CompletionMismatch"))}
                        }
                        "worker.finish","worker_finish"->{lifecycle=true;state.serial {state.session.workerFinish(c.getJSONObject("args"))}}
                        "inject_tx_failure"->{
                            if(c.text("businessMethod")!="releaseStop" || c.text("point")!="before_receipt")throw ControlError("Unsupported")
                            if(!state.initialized)throw ControlError("CompletionUnavailable")
                            state.ledger.v2.failNextReleaseStopForTest=true;obj("ok" to true)
                        }
                        "golden_reset"->{
                            golden?.close();golden=null
                            val vectors=JSONObject(File(System.getProperty("campaign.control.vectors") ?: error("missing vectors")).readText())
                            golden=CampaignV2GoldenDriver(vectors).also {it.reset(c.getJSONObject("seed"))};obj("ok" to true)
                        }
                        "golden_action"->(golden ?: throw ControlError("Unavailable")).act(c.text("action"),c.optJSONObject("args") ?: JSONObject())
                        "golden_snapshot"->(golden ?: throw ControlError("Unavailable")).snapshot()
                        "clock"->{now=Math.addExact(now,c.number("by"));obj("ok" to true)}
                        "restart"->{state.restart();obj("ok" to true,"processEpoch" to state.ledger.processEpoch)}
                        "counts"->state.rows() ?: obj("initialized" to false,"rows" to null)
                        "native_request"->state.serial {
                            val business=c.getJSONObject("args");val method=business.text("businessMethod");val payload=business.getJSONObject("payload")
                            state.session.assertOrdinary("stageRequest",obj("ticket" to obj("lane" to controlV2Lane(method))))
                            val a=state.attachment();val result=state.ledger.v2.nativeRequest(a,method,payload)
                            obj("disposition" to "AcceptedMine","grant" to false,"accepted" to true,"reply" to obj("businessMethod" to method,"result" to result))
                        }
                        else->{
                            val method=if(op in setOf("attach","status"))"status" else c.text("method")
                            val input=if(op in setOf("attach","status"))obj("protocol" to 2) else c.getJSONObject("args")
                            lifecycle=method=="finishOwnedScope"
                            validateControlV2Input(method,input)
                            state.serial {
                                if(method=="finishOwnedScope")state.session.finishOwnedScope(input)
                                else {
                                    state.session.assertOrdinary(method,input)
                                    if(state.session.root==null && method !in setOf("status","processIncarnation"))throw ControlError("CompletionUnavailable")
                                    state.ledger.v2.call(state.attachment(),method,input,c.optString("producer","dartRoot"))
                                }
                            }
                        }
                    }
                }catch(e:Exception) {val code=(e as? ControlError)?.code ?: "Fault";controlV2ErrorEnvelope(code,lifecycle)}
                println(response.toString());System.out.flush()
            }
        }finally {progress.close();golden?.close();state.close()}
    }
}

private class CampaignHostStorage(private val path:String,private val now:()->Long):AutoCloseable {
    private var opened:SQLiteDatabase?=null
    private var current:CampaignLedger?=null
    private val sessions=linkedMapOf<String,NativeCompletionSession>()
    private val tasks=mutableMapOf<String,String>()
    @Volatile var session=NativeCompletionSession.engine()
        private set
    init {sessions[session.sessionId]=session}
    val initialized get()=current!=null
    val task get()=tasks[session.sessionId]
    val db:SQLiteDatabase get()=opened ?: SQLiteDatabase(path).also {opened=it}
    val ledger:CampaignLedger get()=current ?: CampaignLedger(db,uuid(),now,now).also {current=it}
    fun attachment():CampaignAttachment {
        session.root?.let {return it}
        session.markAttachAttempt()
        return ledger.v2.attach(session.engineId,session)
    }
    fun <T> serial(action:()->T):T {
        val result=CompletableFuture<T>()
        session.submit {try {result.complete(action())}catch(e:Exception){result.completeExceptionally(e)}}
        return try {result.get()}catch(e:ExecutionException){throw (e.cause as? Exception ?: e)}
    }
    fun newSession(kind:String,task:String?) {
        if(kind !in setOf("engine","worker"))invalid()
        if(kind=="worker" && (task==null || task.length>256 || isRetiredControlTask(task)))throw ControlError("Unsupported")
        // A closed engine is now torn down; other live engines retain their original sessions.
        if(session.scopeClosed || (session.kind=="engine" && !session.rootWasEverAttached)) {
            sessions.remove(session.sessionId);tasks.remove(session.sessionId);session.serial.shutdown()
        }
        session=if(kind=="worker")NativeCompletionSession.worker(uuid(),task) else NativeCompletionSession.engine()
        sessions[session.sessionId]=session
        if(task!=null)tasks[session.sessionId]=task
    }
    fun useSession(id:String){session=sessions[id] ?: throw ControlError("Foreign")}
    fun rows():JSONObject?=if(!initialized)null else obj(*CampaignLedger.tables.map {table ->table to db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();it.getLong(0)}}.toTypedArray())
    fun snapshot():JSONObject {
        val a=session.root
        val lanes=if(initialized && a!=null && !a.closed)ledger.v2Transaction {
            val stream=ledger.v2Read("request_stream",a.rootId)
            if(stream==null)null else obj(*listOf("work","settle").map {lane ->
                val accepted=stream.number(lane);val slot="${a.rootId}:$lane"
                lane to obj("acceptedThrough" to accepted,"nextSeq" to if(accepted==Long.MAX_VALUE)null else accepted+1,
                    "headState" to when {ledger.v2Read("operation_receipt",slot)!=null->"accepted";ledger.v2Read("request_head",slot)!=null->"prepared";else->"empty"},"sequenceExhausted" to (accepted==Long.MAX_VALUE))
            }.toTypedArray())
        }else null
        return obj("initialized" to initialized,"controlFilePresent" to File(path).exists(),"rows" to rows(),"lanes" to lanes,
            "currentSession" to session.describe(),"controlBinding" to session.currentBinding(),"scopeClosed" to session.scopeClosed,
            "activeSessionCount" to sessions.size,"rootCount" to if(initialized)ledger.v2Count("request_stream") else null,
            "controlState" to session.nativeControlSnapshot())
    }
    fun restart(){close();session=NativeCompletionSession.engine();sessions[session.sessionId]=session}
    override fun close(){sessions.values.forEach {it.serial.shutdownNow()};sessions.clear();tasks.clear();opened?.close();opened=null;current=null}
}
