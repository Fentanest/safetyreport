package com.fentanest.community_attestation

import android.app.Application
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.system.Os
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/** Deliberately has no release/delete API. Only process death releases ownership. */
internal class CampaignOwnerLock(private val file:File, private val identity:(File)->String) {
    private val handle=RandomAccessFile(file,"rw")
    private val lock:FileLock
    private val inode:String
    init {
        try { lock=handle.channel.tryLock() ?: throw ControlError("Unavailable");inode=identity(file) }
        catch(e:Exception) {handle.close();throw ControlError("Unavailable")}
    }
    fun valid():Boolean=lock.isValid && file.exists() && runCatching {identity(file)==inode}.getOrDefault(false)
}

/** One application-process instance, shared by every Flutter engine. Sticky boot failure. */
internal object CampaignControl {
    val io=Executors.newCachedThreadPool()
    val engineIdentity=ThreadLocal<String>()
    private var instance:CampaignLedger?=null
    private var owner:CampaignOwnerLock?=null
    private var failed:String?=null
    val runningWorkers=ConcurrentHashMap<String,Any>()
    @Synchronized fun get(context:Context):CampaignLedger {
        // No directory, SQLite, WM or owner-lock access before this check.
        if(android.os.Build.VERSION.SDK_INT<28 || Application.getProcessName()!=context.applicationContext.packageName) throw ControlError("UnsupportedProcess")
        failed?.let {throw ControlError(it)}
        instance?.let {return it}
        try {
            val app=context.applicationContext
            val lock=CampaignOwnerLock(File(app.noBackupFilesDir,"campaign_owner.lock")) { f -> Os.stat(f.path).let {"${it.st_dev}:${it.st_ino}"} }
            owner=lock
            val file=File(app.noBackupFilesDir,"campaign_control_v1.db")
            val db=try { SQLiteDatabase.openOrCreateDatabase(file,null) } catch(corrupt:android.database.sqlite.SQLiteDatabaseCorruptException) {
                // Only this new lock-owning process can quarantine a corrupt ledger.
                // Do not reuse an epoch/sequence from untrusted bytes.
                for(suffix in listOf("","-wal","-shm","-journal")) {
                    val old=File(file.path+suffix)
                    if(old.exists() && !old.renameTo(File(old.path+".corrupt."+uuid())))throw ControlError("Unavailable")
                }
                SQLiteDatabase.openOrCreateDatabase(file,null)
            }
            val inode=Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}
            val ledger=CampaignLedger(db,uuid(),SystemClock::elapsedRealtime,System::currentTimeMillis) {
                lock.valid() && file.exists() && runCatching {Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}==inode}.getOrDefault(false)
            }
            instance=ledger;return ledger
        } catch(e:Exception) {failed=(e as? ControlError)?.code ?: "Unavailable";throw ControlError(failed!!)}
    }
    @Synchronized fun detached(engine:String) { instance?.detached(engine) }
    fun repair(context:Context,l:CampaignLedger,engine:String):List<String> {
        val s=l.observe(engine)
        val request=uuid()
        val pending=l.call("repairPendingDeliveries",obj("protocol" to 1,"requestId" to request,"limit" to 20,
        "ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch")),engine)
        val ids=pending.getJSONArray("tickets")
        val adapter=CampaignDeliveryAdapter(l,AndroidCampaignWork(context.applicationContext))
        val effects=(0 until ids.length()).map {adapter.repair(ids.getString(it))}
        pending.put("effects",org.json.JSONArray(effects)).put("code",campaignDeliveryResult(effects))
        l.completeRepair(request,pending)
        return effects
    }
    fun legacyWake(context:Context):Boolean = try {
        val l=get(context);val s=l.observe("legacy")
        if(s.text("health")!="Ready") false else {
            l.call("requestEvaluation",obj("protocol" to 1,"requestId" to uuid(),"eventId" to uuid(),
                "ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),"dbUuid" to s.text("boundDbUuid")),"legacy")
            val effects=repair(context,l,"legacy")
            !effects.contains("ScheduleWait")
        }
    } catch(e:Exception) {false}

}

internal class CampaignControlChannel(private val app:Context, messenger:BinaryMessenger) {
    val engineId=CampaignControl.engineIdentity.get() ?: uuid()
    private val channel=MethodChannel(messenger,"com.fentanest.mysafetyreport/campaign_control_v1")
    private val main=Handler(Looper.getMainLooper())
    init { channel.setMethodCallHandler { call,result ->
        if(call.method !in CampaignLedger.methods) {result.error("Unsupported","Unsupported",null);return@setMethodCallHandler}
        val args=call.arguments as? Map<*,*>
        if(args==null || (args["protocol"] !is Int && args["protocol"] !is Long || (args["protocol"] as Number).toLong()!=1L) || args.keys.any {it !is String}) {result.error("Invalid","Invalid",null);return@setMethodCallHandler}
        CampaignControl.io.execute {
            try {
                val input=JSONObject(args)
                validateControlInput(call.method,input)
                val ledger=CampaignControl.get(app)
                val value=ledger.call(call.method,input,engineId)
                if(call.method=="repairPendingDeliveries" && !value.optBoolean("replayed")) {
                    val tickets=value.getJSONArray("tickets")
                    val adapter=CampaignDeliveryAdapter(ledger,AndroidCampaignWork(app))
                    val effects=(0 until tickets.length()).map {adapter.repair(tickets.getString(it))}
                    value.put("code",campaignDeliveryResult(effects))
                    value.put("effects",org.json.JSONArray(effects))
                    ledger.completeRepair(input.text("requestId"),value)
                }
                main.post {result.success(codec(value))}
            } catch(e:Exception) {val code=(e as? ControlError)?.code ?: "Fault";main.post {result.error(code,code,null)}}
        }
    } }
    fun detach() {
        channel.setMethodCallHandler(null)
        CampaignControl.io.execute {runCatching {CampaignControl.detached(engineId)}}
    }
}
internal fun codec(v:Any?):Any?=when(v) {
    null,JSONObject.NULL -> null
    is JSONObject -> v.keys().asSequence().associateWith {codec(v.get(it))}
    is org.json.JSONArray -> (0 until v.length()).map {codec(v.get(it))}
    else -> v
}
