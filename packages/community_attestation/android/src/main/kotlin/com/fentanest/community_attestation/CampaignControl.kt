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
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.HeldStateLock
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/** Deliberately has no release/delete API. Only process death releases ownership. */
internal class CampaignOwnerLock(private val file:File, private val identity:(File)->String) {
    private val descriptor:NativeFileLocks.Handle
    private val inode:String
    init {
        val held=try {NativeFileLocks.tryAcquire(file.parentFile!!,file.name)}catch(_:Exception){null}
            ?:throw ControlError("Unavailable")
        try {inode=identity(file);descriptor=held}
        catch(e:Exception){held.close();throw ControlError("Unavailable")}
    }
    fun valid():Boolean=descriptor.valid() && file.exists() && runCatching {identity(file)==inode}.getOrDefault(false)
    fun storageProof():HeldStateLock {check(valid());return descriptor.stateProof()}

}

/** One application-process instance, shared by every Flutter engine. Sticky boot failure. */
internal object CampaignControl {
    val io=Executors.newCachedThreadPool()
    val engineIdentity=ThreadLocal<String>()
    private var instance:CampaignLedger?=null
    private var owner:CampaignOwnerLock?=null
    private var failed:String?=null
    internal var afterOpenForTest:((SQLiteDatabase)->Unit)?=null
    internal var closeForTest:((SQLiteDatabase)->Unit)?=null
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
            val quarantine=NativeStorage.quarantineFiles(app,file.path)
            val proof=lock.storageProof()
            quarantine.resumeForOwner(proof) // before any SQLite open/create
            var opened:SQLiteDatabase?=null
            fun openLedger():CampaignLedger {
                check(lock.valid())
                // Android's default corruption handler deletes the family
                // before its caller can preserve it. Only our owner-proven
                // closed-family manifest workflow may move these bytes.
                val db=SQLiteDatabase.openOrCreateDatabase(file.path,null,android.database.DatabaseErrorHandler { })
                opened=db
                afterOpenForTest?.invoke(db)
                val inode=Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}
                return CampaignLedger(db,uuid(),SystemClock::elapsedRealtime,System::currentTimeMillis) {
                    lock.valid() && file.exists() && runCatching {Os.stat(file.path).let {"${it.st_dev}:${it.st_ino}"}==inode}.getOrDefault(false)
                }
            }
            val ledger=try {openLedger()}catch(corrupt:android.database.sqlite.SQLiteDatabaseCorruptException) {
                opened?.let {db -> closeForTest?.invoke(db) ?: db.close()}
                opened=null // a failed close must never reach quarantine/fresh open
                check(lock.valid())
                quarantine.quarantineForOwner(proof)
                openLedger()
            }
            instance=ledger
            CampaignEvaluationScheduler.install(app,ledger)
            return ledger
        } catch(e:Exception) {failed=(e as? ControlError)?.code ?: "Unavailable";throw ControlError(failed!!)}
    }
    @Synchronized fun detached(engine:String) { instance?.detached(engine) }
    internal fun repairV2(context:Context,l:CampaignLedger,a:CampaignAttachment,h:JSONObject):JSONObject {
        val ids=l.v2.takeRepair(a,h) ?: throw ControlError("StorageWait")
        try {
            val adapter=CampaignDeliveryAdapter(l,AndroidCampaignWork(context.applicationContext))
            val effects=ids.map {id ->
                l.retainDeliveryEffect(id)
                try {
                    val effect=adapter.repair(id)
                    if(effect in setOf("Busy","Suspended")) {
                        val terminal=l.v2Transaction {l.v2Read("delivery",id)?.optString("state") in setOf("Retired","Finished")}
                        if(terminal)"RejectedObsolete" else throw ControlError("StorageWait")
                    }else effect
                }finally {l.releaseDeliveryEffect(id)}
            }
            val value=obj("code" to when {effects.isEmpty()->"Ready";effects.all {it=="Applied"}->"Applied";else->"ScheduleWait"},
                "grant" to false,"replayed" to false,"tickets" to org.json.JSONArray(ids),"effects" to org.json.JSONArray(effects))
            return l.v2.completeRepair(a,h,value)
        }finally {l.v2.releaseRepair(a,h)}
    }
    fun repair(context:Context,l:CampaignLedger,engine:String):List<String> {
        val owner=if(engine=="legacy")l.v2.legacyAttachment else l.v2.attach(engine)
        val result=l.v2.nativeRequest(owner,"repairPendingDeliveries",obj("limit" to 20),finalize={handle,_ ->repairV2(context,l,owner,handle)})
        val effects=result.optJSONArray("effects") ?: org.json.JSONArray()
        return (0 until effects.length()).map {effects.getString(it)}
    }
    fun legacyWake(context:Context):Boolean {
        val l=get(context);val a=l.v2.legacyAttachment
        val status=l.v2.call(a,"status",obj("protocol" to 2),"nativeDispatcher")
        if(status.text("health")!="Ready")return false
        l.v2.nativeRequest(a,"requestEvaluation",obj("dbUuid" to status.text("boundDbUuid")))
        CampaignEvaluationScheduler.kick(context,l)
        return CampaignEvaluationScheduler.drain(context,l)
    }

}

internal class CampaignControlChannel(private val app:Context, messenger:BinaryMessenger) {
    val engineId=CampaignControl.engineIdentity.get() ?: uuid()
    private val legacyChannel=MethodChannel(messenger,"com.fentanest.mysafetyreport/campaign_control_v1")
    private val channel=MethodChannel(messenger,"com.fentanest.mysafetyreport/campaign_control_v2")
    private val main=Handler(Looper.getMainLooper())
    @Volatile private var detached=false
    private var attachment:CampaignAttachment?=null
    private val serial=Executors.newSingleThreadExecutor()
    internal var ledgerForTest:(()->CampaignLedger)?=null
    private fun ledger()=ledgerForTest?.invoke() ?: CampaignControl.get(app)
    init {
        legacyChannel.setMethodCallHandler { _,result ->
            try {rejectLegacyControlV1()}catch(e:ControlError) {result.error(e.code,e.code,codec(controlV2ErrorEnvelope(e.code)))}
        }
        channel.setMethodCallHandler { call,result ->
        val input=try {
            val args=call.arguments as? Map<*,*> ?: invalid()
            if(args.keys.any {it !is String})invalid()
            JSONObject(args).also {validateControlV2Input(call.method,it)}
        }catch(e:Exception) {
            val code=(e as? ControlError)?.code ?: "Invalid"
            result.error(code,code,codec(controlV2ErrorEnvelope(code)));return@setMethodCallHandler
        }
        serial.execute {
            try {
                if(detached)throw ControlError("Foreign")
                val ledger=ledger()
                val owner=attachment ?: ledger.v2.attach(engineId).also {attachment=it}
                val value=ledger.v2.call(owner,call.method,input)
                if(call.method=="executeRequest" && value.optJSONObject("reply")?.optString("businessMethod")=="repairPendingDeliveries") {
                    val handle=input.getJSONObject("handle")
                    CampaignControl.io.execute {
                        try {CampaignControl.repairV2(app,ledger,owner,handle)}catch(e:ControlError) {
                            if(e.code!="StorageWait")throw e // uncertainty remains pinned and visible; never synthesize final success
                        }
                    }
                }
                main.post {result.success(codec(value))}
            }catch(e:Exception) {
                val code=(e as? ControlError)?.code ?: "Fault"
                main.post {result.error(code,code,codec(controlV2ErrorEnvelope(code)))}
            }
        }
    } }
    fun detach() {
        detached=true
        channel.setMethodCallHandler(null)
        legacyChannel.setMethodCallHandler(null)
        serial.execute {
            attachment?.let {a -> runCatching {ledger().v2.closeAdmission(a)}}
            runCatching {CampaignControl.detached(engineId)}
        }
        serial.shutdown()
    }
}

internal fun codec(v:Any?):Any?=when(v) {
    null,JSONObject.NULL -> null
    is JSONObject -> v.keys().asSequence().associateWith {codec(v.get(it))}
    is org.json.JSONArray -> (0 until v.length()).map {codec(v.get(it))}
    else -> v
}
