package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.HeldStateLock
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/** Child JVM uses production owner lock/FileChannel and current host native kernel/JDBC, not a process-alive seed. */
object CampaignBarrierOwnerProcess {
    @JvmStatic fun main(args:Array<String>) {
        StorageHostLockIdentity.install()
        val directory=File(args[0]);val mode=args[1]
        val lock=try {CampaignOwnerLock(File(directory,"campaign_owner.lock")) {Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}}
            catch(e:ControlError) {println(e.code);System.out.flush();kotlin.system.exitProcess(2)}
        if(mode=="try") {println("OWNED");System.out.flush();return}
        val sqlite=Class.forName("android.database.sqlite.SQLiteDatabase")
        val db=sqlite.getConstructor(String::class.java).newInstance(File(directory,"control.db").path)
        val ledgerType=Class.forName("com.fentanest.community_attestation.CampaignLedger")
        var now=1000000L
        val ledger=ledgerType.constructors.single {it.parameterCount==5}.newInstance(db,uuid(),{now},{now},{lock.valid()})
        val protocol=ledgerType.methods.single {it.name.startsWith("getV2") && it.parameterCount==0}.invoke(ledger)
        val attachmentType=Class.forName("com.fentanest.community_attestation.CampaignAttachment")
        val sessionType=Class.forName("com.fentanest.community_attestation.NativeCompletionSession")
        val a=protocol.javaClass.getMethod("attach",String::class.java,sessionType).invoke(protocol,uuid(),null)
        fun rpc(method:String,value:JSONObject)=protocol.javaClass.getMethod("call",attachmentType,String::class.java,JSONObject::class.java,String::class.java).invoke(protocol,a,method,value,"nativeDispatcher") as JSONObject
        fun native(method:String,value:JSONObject=JSONObject()):JSONObject=protocol.javaClass.methods.single {it.name=="nativeRequest" && it.parameterCount==4}.invoke(protocol,a,method,value,{_:JSONObject ->Unit}) as JSONObject
        fun count(table:String):Long {
            val cursor=sqlite.getMethod("rawQuery",String::class.java,Array<String>::class.java).invoke(db,"SELECT count(*) FROM $table",null)
            try {cursor.javaClass.getMethod("moveToFirst").invoke(cursor);return cursor.javaClass.getMethod("getLong",Int::class.javaPrimitiveType).invoke(cursor,0) as Long}finally {(cursor as AutoCloseable).close()}
        }
        if(mode=="recover") {
            val old=JSONObject(readLine()!!)
            val oldError=try {rpc("executeRequest",obj("handle" to old));"executed"}catch(e:java.lang.reflect.InvocationTargetException){(e.cause as ControlError).code}
            println(obj("barrierCount" to count("barrier"),"oldError" to oldError,"newEpoch" to rpc("status",obj("protocol" to 2)).text("processEpoch")));System.out.flush()
            (db as AutoCloseable).close();return
        }
        val origin=args[2];val database=uuid();val b=native("beginBootstrap");native("bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
        if(origin=="native_db_reset") {
            val h=native("enterOrCoalesceDriver",obj("dbUuid" to database)).text("handle");native("enterUnit",obj("handle" to h))
            protocol.javaClass.methods.single {it.name.startsWith("beginNativeEffect")}.invoke(protocol,a) // real held native effect, released only by actual process death
            native("dbResetObserved",obj("handle" to h,"observedDbUuid" to null))
        }else {
            val stop=native("acquireStop",obj("ownerId" to "original-owner","ttlMs" to 1000L))
            if(origin=="unknown") {
                val query=sqlite.getMethod("rawQuery",String::class.java,Array<String>::class.java).invoke(db,"SELECT body FROM barrier WHERE id=?",arrayOf(stop.text("barrierId")))
                val body=try {query.javaClass.getMethod("moveToFirst").invoke(query);JSONObject(query.javaClass.getMethod("getString",Int::class.javaPrimitiveType).invoke(query,0) as String).apply {remove("origin")}}finally {(query as AutoCloseable).close()}
                sqlite.getMethod("execSQL",String::class.java,Array<Any?>::class.java).invoke(db,"UPDATE barrier SET body=? WHERE id=?",arrayOf(body.toString(),stop.text("barrierId")))
            }
        }
        val status=rpc("status",obj("protocol" to 2));val ticket=rpc("issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to status.text("processEpoch"),"rootId" to status.text("rootId"),
            "producer" to "nativeDispatcher","producerCapability" to status.getString("producerCapability"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number("work"),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work")).getJSONObject("ticket")
        val handle=rpc("stageRequest",obj("ticket" to ticket,"expectedNext" to status.getJSONObject("lanes").getJSONObject("work").number("nextSeq"),"command" to obj("businessMethod" to "enterOrCoalesceDriver","payload" to obj("dbUuid" to database)))).getJSONObject("handle")
        println(obj("epoch" to status.text("processEpoch"),"barrierCount" to count("barrier"),"oldHandle" to handle));System.out.flush()
        while(true)when(readLine()) {
            "signals"->{
                now+=40000
                protocol.javaClass.getMethod("closeAdmission",attachmentType).invoke(protocol,a)
                ledgerType.getMethod("detached",String::class.java).invoke(ledger,status.text("engineId"))
                rpc("status",obj("protocol" to 2))
                val session=attachmentType.getMethod("getCompletionSession").invoke(a)
                val legacyError=try {session.javaClass.getMethod("workerFinish",JSONObject::class.java).invoke(session,obj("outcome" to "executed","resourcesEnded" to true));"accepted"}catch(e:java.lang.reflect.InvocationTargetException){(e.cause as ControlError).code}
                println(obj("barrierCount" to count("barrier"),"ownerValid" to lock.valid(),"legacyFinishError" to legacyError));System.out.flush()
            }
            "exit",null->{(db as AutoCloseable).close();return}
        }
    }
}

@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk=[28],manifest=org.robolectric.annotation.Config.NONE)
class CampaignBarrierProcessTest {
    @Test fun actualProcessOwnershipAndRecoveryForAllThreeUnconfirmedOrigins() {
        val root=generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}.first {File(it,".agent-runs/control-v2-host/control-v2-host.jar").isFile}
        val host=File(root,".agent-runs/control-v2-host")
        val classDirs=listOf("build/community_attestation/tmp/kotlin-classes/debugUnitTest","build/community_attestation/tmp/kotlin-classes/debug",
            "build/community_attestation/intermediates/javac/debugUnitTest/compileDebugUnitTestJavaWithJavac/classes",
            "build/app_file_storage/intermediates/javac/debug/compileDebugJavaWithJavac/classes","build/app_file_storage/tmp/kotlin-classes/debug").map {File(root,it).path}
        val props=java.util.Properties().apply {File(root,"android/local.properties").inputStream().use(::load)}
        val androidJar=File(props.getProperty("sdk.dir"),"platforms/android-36/android.jar")
        check(androidJar.isFile)
        val cp=(listOf(File(host,"control-v2-host.jar").path)+host.listFiles()!!.filter {it.extension=="jar"}.map {it.path}+classDirs+androidJar.path).distinct().joinToString(File.pathSeparator)
        fun process(dir:File,mode:String,origin:String="ordinary_owner")=ProcessBuilder(File(System.getProperty("java.home"),"bin/java").path,"-cp",cp,CampaignBarrierOwnerProcess::class.java.name,dir.path,mode,origin).redirectErrorStream(true).start()
        var variants=0
        for(origin in listOf("ordinary_owner","native_db_reset","unknown")) {
            val dir=Files.createTempDirectory("barrier-process-$origin-").toFile();val a=process(dir,"hold",origin)
            try {
                val reader=a.inputStream.bufferedReader();val ready=JSONObject(reader.readLine())
                assertEquals(1L,ready.number("barrierCount"));assertTrue(a.isAlive)
                val blocked=process(dir,"try");assertEquals("Unavailable",blocked.inputStream.bufferedReader().readLine());assertTrue(blocked.waitFor(10,TimeUnit.SECONDS));assertEquals(2,blocked.exitValue())
                a.outputStream.write("signals\n".toByteArray());a.outputStream.flush();val live=JSONObject(reader.readLine());assertEquals(1L,live.number("barrierCount"));assertTrue(live.flag("ownerValid"));assertEquals("CompletionRequired",live.text("legacyFinishError"));assertTrue(a.isAlive)
                val stillBlocked=process(dir,"try");assertEquals("Unavailable",stillBlocked.inputStream.bufferedReader().readLine());assertTrue(stillBlocked.waitFor(10,TimeUnit.SECONDS));assertEquals(2,stillBlocked.exitValue())
                a.outputStream.write("exit\n".toByteArray());a.outputStream.flush();assertTrue(a.waitFor(10,TimeUnit.SECONDS));assertEquals(0,a.exitValue())
                val recovered=process(dir,"recover");recovered.outputStream.write((ready.getJSONObject("oldHandle").toString()+"\n").toByteArray());recovered.outputStream.flush()
                val result=JSONObject(recovered.inputStream.bufferedReader().readLine());assertEquals(0L,result.number("barrierCount"));assertEquals("Stale",result.text("oldError"));assertNotEquals(ready.text("epoch"),result.text("newEpoch"))
                assertTrue(recovered.waitFor(10,TimeUnit.SECONDS));assertEquals(0,recovered.exitValue());variants++
            }finally {a.destroyForcibly();a.waitFor();dir.deleteRecursively()}
        }
        assertEquals(3,variants)
    }
}
