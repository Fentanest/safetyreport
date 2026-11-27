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
        val facade=Class.forName("com.fentanest.community_attestation.CampaignNativeTestFacadeKt")
        fun native(method:String,value:JSONObject=JSONObject()):JSONObject=facade.methods.single {it.name=="nativeRequest" && it.parameterCount==5}.invoke(null,protocol,a,method,value,{_:JSONObject ->Unit}) as JSONObject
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
            facade.methods.single {it.name=="beginNativeEffect"}.invoke(null,protocol,a) // real held native effect, released only by actual process death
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

/** Stepwise actual OS-process fixture used by case38 and the standalone regression. */
internal class BarrierProcessScenario:AutoCloseable {
    private data class Run(val dir:File,val a:Process,val reader:java.io.BufferedReader,val ready:JSONObject)
    private val runs=mutableListOf<Run>()
    private val root=generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}.first {File(it,"test/native/android_campaign_host/build_v2.py").isFile}
    private val host=File(root,".agent-runs/control-v2-host")
    private val cp:String
    init {
        CampaignHostArtifact.requireCurrent(root,host)
        val classDirs=listOf("build/community_attestation/tmp/kotlin-classes/debugUnitTest","build/community_attestation/tmp/kotlin-classes/debug",
            "build/community_attestation/intermediates/javac/debugUnitTest/compileDebugUnitTestJavaWithJavac/classes",
            "build/app_file_storage/intermediates/javac/debug/compileDebugJavaWithJavac/classes","build/app_file_storage/tmp/kotlin-classes/debug").map {File(root,it).path}
        val props=java.util.Properties().apply {File(root,"android/local.properties").inputStream().use(::load)}
        val androidJar=File(props.getProperty("sdk.dir"),"platforms/android-36/android.jar");check(androidJar.isFile)
        cp=(listOf(File(host,"control-v2-host.jar").path)+host.listFiles()!!.filter {it.extension=="jar"}.map {it.path}+classDirs+androidJar.path).distinct().joinToString(File.pathSeparator)
    }
    private fun process(dir:File,mode:String,origin:String="ordinary_owner")=ProcessBuilder(File(System.getProperty("java.home"),"bin/java").path,"-Djava.io.tmpdir=${System.getProperty("java.io.tmpdir")}","-cp",cp,CampaignBarrierOwnerProcess::class.java.name,dir.path,mode,origin).apply { environment().remove("JAVA_TOOL_OPTIONS"); environment().remove("_JAVA_OPTIONS") }.redirectErrorStream(true).start()
    fun act(action:String,args:JSONObject):JSONObject=when(action) {
        "barrier_start_actual_process_A_unconfirmed_owners"->{
            val origins=args.getJSONArray("origins")
            for(i in 0 until origins.length()) {
                val origin=origins.getString(i);val dir=Files.createTempDirectory("barrier-process-$origin-").toFile();val a=process(dir,"hold",origin)
                val reader=a.inputStream.bufferedReader();val ready=JSONObject(reader.readLine());check(a.isAlive);runs.add(Run(dir,a,reader,ready))
            }
            obj("unconfirmedBarrierCount" to runs.sumOf {it.ready.number("barrierCount")})
        }
        "barrier_second_OS_process_tries_owner_while_A_alive"->{
            var acquired=false
            for(run in runs) {
                check(run.a.isAlive);val blocked=process(run.dir,"try");val result=blocked.inputStream.bufferedReader().readLine()
                check(blocked.waitFor(10,TimeUnit.SECONDS));if(result=="OWNED")acquired=true else check(result=="Unavailable" && blocked.exitValue()==2)
            }
            obj("newOwnerAcquired" to acquired,"oldRowRecoveryCount" to 0L) // no failed owner enters/open SQLite at all
        }
        "barrier_engine_detach_ttl_worker_success_in_live_A"->{
            var reclaimed=0L
            for(run in runs) {
                run.a.outputStream.write("signals\n".toByteArray());run.a.outputStream.flush();val live=JSONObject(run.reader.readLine())
                check(live.flag("ownerValid"));check(live.text("legacyFinishError")=="CompletionRequired");check(run.a.isAlive)
                reclaimed+=run.ready.number("barrierCount")-live.number("barrierCount")
                val blocked=process(run.dir,"try");check(blocked.inputStream.bufferedReader().readLine()=="Unavailable");check(blocked.waitFor(10,TimeUnit.SECONDS) && blocked.exitValue()==2)
            }
            obj("oldRowRecoveryCount" to reclaimed)
        }
        "barrier_exit_A_start_actual_process_B_recover"->{
            var remaining=0L;var executed=0L;var newEpoch=true
            for(run in runs) {
                run.a.outputStream.write("exit\n".toByteArray());run.a.outputStream.flush();check(run.a.waitFor(10,TimeUnit.SECONDS) && run.a.exitValue()==0)
                val recovered=process(run.dir,"recover");recovered.outputStream.write((run.ready.getJSONObject("oldHandle").toString()+"\n").toByteArray());recovered.outputStream.flush()
                val result=JSONObject(recovered.inputStream.bufferedReader().readLine());remaining+=result.number("barrierCount")
                if(result.text("oldError")=="executed")executed++ else check(result.text("oldError")=="Stale")
                newEpoch=newEpoch && run.ready.text("epoch")!=result.text("newEpoch")
                check(recovered.waitFor(10,TimeUnit.SECONDS) && recovered.exitValue()==0)
            }
            obj("oldUnconfirmedBarrierCount" to remaining,"oldEpochExecuteCount" to executed,"newEpochIssued" to newEpoch)
        }
        else->throw ControlError("Unsupported")
    }
    override fun close(){runs.forEach {it.a.destroyForcibly();it.a.waitFor();it.dir.deleteRecursively()}}
}

@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk=[28],manifest=org.robolectric.annotation.Config.NONE)
class CampaignBarrierProcessTest {
    @Test fun actualProcessOwnershipAndRecoveryForAllThreeUnconfirmedOrigins() {
        BarrierProcessScenario().use {scenario ->
            assertEquals(3L,scenario.act("barrier_start_actual_process_A_unconfirmed_owners",obj("origins" to org.json.JSONArray(listOf("ordinary_owner","native_db_reset","unknown")))).number("unconfirmedBarrierCount"))
            assertFalse(scenario.act("barrier_second_OS_process_tries_owner_while_A_alive",JSONObject()).flag("newOwnerAcquired"))
            assertEquals(0L,scenario.act("barrier_engine_detach_ttl_worker_success_in_live_A",JSONObject()).number("oldRowRecoveryCount"))
            val recovered=scenario.act("barrier_exit_A_start_actual_process_B_recover",JSONObject())
            assertEquals(0L,recovered.number("oldUnconfirmedBarrierCount"));assertEquals(0L,recovered.number("oldEpochExecuteCount"));assertTrue(recovered.flag("newEpochIssued"))
        }
    }
}
