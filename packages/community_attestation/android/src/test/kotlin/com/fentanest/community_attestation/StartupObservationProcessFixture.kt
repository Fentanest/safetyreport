package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File
import java.lang.reflect.InvocationTargetException

/** Observation only. Desired recovery behavior is intentionally not asserted here. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class StartupObservationProcessFixture {
    @Test fun recordActualStartup() {
        org.junit.Assume.assumeNotNull(System.getProperty("p2.startup.dir"))
        val dir=File(requireNotNull(System.getProperty("p2.startup.dir")))
        val output=File(requireNotNull(System.getProperty("p2.startup.output")))
        val version=System.getProperty("p2.startup.version","current");val cut=System.getProperty("p2.startup.cut","")
        val app=RuntimeEnvironment.getApplication();val context=object:ContextWrapper(app) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=dir
        }
        installStorageHostIo();ShadowApplication.setProcessName(context.packageName)
        // Host-only JKS as every recovery fixture uses: Robolectric has no AndroidKeyStore, and an unreadable key
        // history is never proof of a new install (D274 §2.5 shared rule). A phone reads its keystore.
        if(version=="current")AttestationRuntime.get(context).inspectionKeyStoreForTest={java.security.KeyStore.getInstance("JKS").apply {load(null,null)}}
        val control=Class.forName("com.fentanest.community_attestation.CampaignControl")
        val ledger=Class.forName("com.fentanest.community_attestation.CampaignLedger")
        check(ledger.methods.any {it.name.startsWith("getV2")}==(version=="current")) {"wrong native source loaded for $version"}
        val instance=control.getField("INSTANCE").get(null)
        val get=control.getMethod("get",Context::class.java)
        var opens=0
        fun files()=JSONObject().apply {dir.listFiles()?.filter {it.isFile}?.sortedBy {it.name}?.forEach {put(it.name,it.length())}}
        fun halt(point:String) {
            if(point==cut) {
                output.writeText(obj("cutReached" to point,"writeOpens" to opens,"pid" to File("/proc/self/stat").readText().substringBefore(' ').toLong(),"files" to files()).toString())
                Runtime.getRuntime().halt(0) // actual OS process termination, no SQLite close/transaction completion
            }
        }
        control.getDeclaredField("afterOpenForTest").apply {isAccessible=true}.set(null,{_:SQLiteDatabase ->opens++;halt("opened")})
        if(version=="current") {
            control.getDeclaredField("afterOwnerForTest").apply {isAccessible=true}.set(null,{halt("owner")})
            ledger.getDeclaredField("creationStepForTest").apply {isAccessible=true}.set(null,{point:String ->halt(point)})
        }
        val before=files();val attempts=org.json.JSONArray();var result:Any?=null
        repeat(2) {
            val fact=try {
                result=get.invoke(instance,context);halt("startup_returned")
                val db=ledger.getDeclaredField("db").apply {isAccessible=true}.get(result) as SQLiteDatabase
                val c=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}
                val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",null).use {cursor ->org.json.JSONArray().apply {while(cursor.moveToNext())put(cursor.getString(0))}}
                obj("code" to "Opened","health" to c.optString("health"),"resetState" to c.optString("resetState"),"schemaVersion" to c.optLong("schemaVersion"),"tables" to tables)
            }catch(error:InvocationTargetException) {
                val cause=error.targetException
                val code=runCatching {cause.javaClass.getMethod("getCode").invoke(cause) as String}.getOrDefault(cause.javaClass.simpleName)
                obj("code" to code,"exception" to cause.javaClass.name)
            }
            attempts.put(fact)
        }
        check(cut.isEmpty()) {"requested creation cut was not reached: $cut"}
        output.writeText(obj("version" to version,"pid" to File("/proc/self/stat").readText().substringBefore(' ').toLong(),"writeOpens" to opens,"beforeFiles" to before,"afterFiles" to files(),"attempts" to attempts).toString())
    }
}
