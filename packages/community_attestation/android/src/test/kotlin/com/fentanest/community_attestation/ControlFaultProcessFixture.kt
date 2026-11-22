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
import java.io.IOException

/** Invoked only by a separate JVM. No reconstruction or parent-process singleton reset substitutes for restart. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlFaultProcessFixture {
    @Test fun inspectPreservedFault() {
        org.junit.Assume.assumeNotNull(System.getProperty("control.fault.dir")) // launched only by the independent-process runner
        val directory=File(System.getProperty("control.fault.dir") ?: throw IllegalStateException("fixture path required"))
        val output=File(requireNotNull(System.getProperty("control.fault.output")));val cut=System.getProperty("control.fault.cut","none")
        if(System.getProperty("control.fault.mode")=="seed_wal") {
            val file=File(directory,"campaign_control_v1.db")
            val db=SQLiteDatabase.openOrCreateDatabase(file,null)
            check(db.enableWriteAheadLogging())
            db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)",null).use {it.moveToFirst();check(it.getLong(0)==0L)}
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();JSONObject(it.getString(0))}.put("resetState","unrecognized_corrupt_state")
            db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(body.toString()))
            val wal=File(file.path+"-wal");check(wal.length()>32L)
            output.writeText(obj("uncheckpointedWalBytes" to wal.length()).toString())
            Runtime.getRuntime().halt(0) // actual process exit without SQLite.close()/checkpoint
        }
        val app=RuntimeEnvironment.getApplication()
        val context=object:ContextWrapper(app) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=directory
        }
        installStorageHostIo();ShadowApplication.setProcessName(context.packageName)
        if(System.getProperty("control.fault.mode")=="seed_manifest") {
            com.fentanest.app_file_storage.NativeFileLocks.acquire(directory,"campaign_owner.lock").use {lock ->
                com.fentanest.app_file_storage.NativeStorage.withIoFaultForTest({point,_ ->
                    if(point=="quarantine_prepared") {
                        output.writeText(obj("manifestPrepared" to true).toString())
                        Runtime.getRuntime().halt(0) // existing production prepared-manifest crash, no move
                    }
                }) {com.fentanest.app_file_storage.NativeStorage.quarantineFiles(context,File(directory,"campaign_control_v1.db").path).quarantineForOwner(lock.stateProof())}
            }
            error("prepared manifest boundary was not reached")
        }
        var writeOpens=0;var closeCuts=0;var unsafeMoves=0;var ownerCuts=0;var held:SQLiteDatabase?=null
        CampaignControl.afterOpenForTest={writeOpens++}
        CampaignControl.afterOwnerForTest=if(cut=="owner_loss")({
            val lock=File(directory,"campaign_owner.lock")
            check(lock.renameTo(File(directory,"displaced-owner.lock")));lock.writeText("");ownerCuts++
        }) else null
        CampaignControl.closeForTest=if(cut=="close_failure")({db ->held=db;closeCuts++;throw IOException("injected no close acknowledgment")}) else null
        try {
            val codes=mutableListOf<String>()
            com.fentanest.app_file_storage.NativeStorage.withIoFaultForTest({point,_ ->
                if(point.contains("quarantine") || point.contains("rename") || point.contains("fsync") || point.contains("manifest")) {unsafeMoves++;throw IOException("unexpected unsafe recovery boundary $point")}
            }) {
                repeat(2) {
                    val code=try {CampaignControl.get(context);"Ready"}catch(e:ControlError){e.code}
                    codes.add(code)
                }
            }
            output.writeText(obj("first" to codes[0],"second" to codes[1],"writeOpens" to writeOpens,"closeCutReached" to closeCuts,"ownerCutReached" to ownerCuts,"unsafeRecoveryBoundaryReached" to unsafeMoves).toString())
            check(codes.all {it=="Fault"});check(writeOpens==0);check(unsafeMoves==0)
        }finally {held?.close();CampaignControl.closeForTest=null;CampaignControl.afterOpenForTest=null;CampaignControl.afterOwnerForTest=null;clearStorageHostIo()}
    }
}

internal object ControlFaultProcessRunner {
    fun invoke(directory:File,cut:String="none",mode:String="inspect"):JSONObject {
        val root=generateSequence(File(System.getProperty("user.dir")!!)) {it.parentFile}.first {File(it,"packages/community_attestation/android").isDirectory}
        val paths=linkedSetOf<String>()
        requireNotNull(System.getProperty("java.class.path")).split(File.pathSeparator).filter {it.isNotEmpty()}.forEach(paths::add)
        var loader:ClassLoader?=ControlFaultProcessFixture::class.java.classLoader
        while(loader!=null) {
            if(loader is java.net.URLClassLoader)loader.urLs.filter {it.protocol=="file"}.forEach {paths.add(File(it.toURI()).path)}
            loader=loader.parent
        }
        listOf("build/community_attestation/tmp/kotlin-classes/debugUnitTest","build/community_attestation/tmp/kotlin-classes/debug",
            "build/community_attestation/intermediates/javac/debugUnitTest/compileDebugUnitTestJavaWithJavac/classes",
            "build/app_file_storage/intermediates/javac/debug/compileDebugJavaWithJavac/classes","build/app_file_storage/tmp/kotlin-classes/debug").forEach {paths.add(File(root,it).path)}
        val facts=File.createTempFile("control-fault-facts-",".json");facts.delete()
        val log=File.createTempFile("control-fault-child-",".log")
        // seed_wal and seed_manifest halt the child, so Robolectric's native runtime (about 200 MB) is never removed by
        // the child itself. It goes into a folder of the child's own that is removed once the child has ended.
        try {
            return ChildJvmTmp.use(ChildJvmTmp.owner(root)) {childTmp ->
                val command=listOf(File(System.getProperty("java.home"),"bin/java").path,"--add-opens=java.base/java.io=ALL-UNNAMED","-XX:ActiveProcessorCount=2","-Xmx512m",ChildJvmTmp.javaTmpdirArg(childTmp),"-Dcontrol.fault.dir=${directory.path}","-Dcontrol.fault.output=${facts.path}","-Dcontrol.fault.cut=$cut","-Dcontrol.fault.mode=$mode",
                    "-cp",paths.joinToString(File.pathSeparator),"org.junit.runner.JUnitCore",ControlFaultProcessFixture::class.java.name)
                val process=ProcessBuilder(command).redirectErrorStream(true).redirectOutput(log).start()
                try {
                    check(process.waitFor(60,java.util.concurrent.TimeUnit.SECONDS)) {"cold fault child timed out; log ${log.path}"}
                    check(process.exitValue()==0 && facts.isFile) {"cold fault child failed: ${log.readText().take(5000)}"}
                }finally {process.destroyForcibly().waitFor()}
                // A halted child cannot remove its Robolectric folders; finding them here shows they went to its own folder.
                if(mode!="inspect")check(childTmp.list().orEmpty().any {it.startsWith("robolectric-")}) {"halted $mode child left nothing in its own java.io.tmpdir"}
                JSONObject(facts.readText())
            }
        }finally {facts.delete();log.delete()}
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class ControlFaultActualProcessTest {
    @Test fun actualIndependentRestartsPreserveAnExistingPreparedManifestAndOriginalFamily() {
        val directory=java.nio.file.Files.createTempDirectory("control-manifest-cold-").toFile()
        File(directory,"campaign_control_v1.db").writeText("original corrupt bytes with an interrupted prepared manifest")
        try {
            check(ControlFaultProcessRunner.invoke(directory,mode="seed_manifest").flag("manifestPrepared"))
            fun files()=directory.walkTopDown().filter {it.isFile && it.name!="campaign_owner.lock"}.associate {it.relativeTo(directory).path to it.readBytes().toList()}
            val before=files();check(before.keys.any {it.contains("quarantine") || it.contains("manifest")})
            repeat(3) {
                val facts=ControlFaultProcessRunner.invoke(directory)
                check(facts.text("first")=="Fault" && facts.text("second")=="Fault" && facts.number("writeOpens")==0L)
                check(files()==before)
            }
        }finally {directory.deleteRecursively()}
    }
    @Test fun actualIndependentRestartPreservesCorruptBytesAndNeverCreatesAFreshControl() {
        val directory=java.nio.file.Files.createTempDirectory("control-fault-cold-").toFile()
        val file=File(directory,"campaign_control_v1.db");file.writeText("synthetic unsupported corrupt control")
        val bytes=file.readBytes()
        try {
            repeat(2) {val facts=ControlFaultProcessRunner.invoke(directory);check(facts.text("first")=="Fault");check(facts.number("writeOpens")==0L);check(file.readBytes().contentEquals(bytes))}
        }finally {directory.deleteRecursively()}
    }
}
