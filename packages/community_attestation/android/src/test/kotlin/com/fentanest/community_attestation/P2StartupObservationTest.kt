package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** P2-1 facts at 0e910d60 + no-op creation trace, not a recovery policy specification. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class P2StartupObservationTest {
    private val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2").isDirectory}
    private fun buildDir()=File(root,"build").canonicalFile
    private val evidence=File(buildDir(),"community_attestation/test-outputs/p2-startup").canonicalFile.also {
        check(it.toPath().startsWith(buildDir().toPath())){"test output escapes build dir: $it"}
        it.mkdirs()
    }
    private fun childOwner():File {
        val scratch=System.getenv("SR_CI_SCRATCH")
        return if(scratch.isNullOrEmpty())File(buildDir(),"community_attestation/test-outputs/p2-startup-child-tmp") else File(scratch,"child-jvm-tmp")
    }
    private fun paths():List<String> {
        val result=linkedSetOf<String>();requireNotNull(System.getProperty("java.class.path")).split(File.pathSeparator).filter {it.isNotEmpty()}.forEach(result::add)
        var loader:ClassLoader?=javaClass.classLoader
        while(loader!=null){if(loader is java.net.URLClassLoader)loader.urLs.filter {it.protocol=="file"}.forEach {result.add(File(it.toURI()).path)};loader=loader.parent}
        listOf("build/community_attestation/tmp/kotlin-classes/debugUnitTest","build/community_attestation/tmp/kotlin-classes/debug","build/community_attestation/intermediates/javac/debugUnitTest/compileDebugUnitTestJavaWithJavac/classes","build/app_file_storage/intermediates/javac/debug/compileDebugJavaWithJavac/classes","build/app_file_storage/tmp/kotlin-classes/debug").forEach {result.add(File(root,it).path)}
        return result.toList()
    }
    private fun legacy():File {
        val out=File(buildDir(),"community_attestation/test-outputs/p2-startup-v275-work").also {it.mkdirs()};val source=File(out,"source").also {it.mkdirs()}
        val prefix="packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/"
        val sources=listOf("CampaignLedger.kt","CampaignInput.kt","CampaignControl.kt","CampaignDelivery.kt").map {name ->
            val ref = "refs/tags/v2.7.5:$prefix$name"
            val process = ProcessBuilder("git", "show", ref).directory(root).start()
            val bytes = process.inputStream.readBytes()
            val gitError = process.errorStream.bufferedReader().use { it.readText().trim() }
            check(process.waitFor() == 0) {
                "Required legacy source $ref is unavailable. Fetch Git tag v2.7.5 before running P2StartupObservationTest. $gitError"
            }
            File(source,name).also {it.writeBytes(bytes)}
        }
        val hashes=JSONObject().apply {sources.forEach {put(it.name,sha(it))}}
        File(evidence,"v275-original-sources.json").writeText(hashes.toString(2))
        val jar=File(out,"startup-v275.jar");val marker=File(out,"source-hashes.json")
        if(jar.isFile && marker.isFile && marker.readText()==canonical(hashes))return jar
        val toolchain=File(root,".agent-runs/control-v2-host").listFiles()!!.filter {it.extension=="jar" && it.name!="control-v2-host.jar"}
        // Match the current Android/Gradle dependency metadata, not the older pure-JVM host compiler.
        val gradleHome = System.getenv("GRADLE_USER_HOME")?.takeIf { it.isNotBlank() }?.let { File(it) }
            ?: File(System.getProperty("user.home"), ".gradle")
        val compilerVersion = "2.4.0"
        val compilerCache = File(gradleHome, "caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-compiler-embeddable/$compilerVersion")
        val compilerJar = compilerCache.walkTopDown().firstOrNull {
            it.isFile && it.name == "kotlin-compiler-embeddable-$compilerVersion.jar"
        } ?: error("Kotlin compiler $compilerVersion was not found in ${compilerCache.absolutePath}")
        val compiler=(listOf(compilerJar.path)+paths()+toolchain.filter {it.name!="compiler.jar"}.map {it.path}).distinct().joinToString(File.pathSeparator)
        val cp=(paths()+toolchain.filter {it.name!="compiler.jar"}.map {it.path}).distinct().joinToString(File.pathSeparator)
        val command=listOf(File(System.getProperty("java.home"),"bin/java").path,"-XX:ActiveProcessorCount=2","-Xmx768m","-cp",compiler,"org.jetbrains.kotlin.cli.jvm.K2JVMCompiler","-no-stdlib","-no-reflect","-jvm-target","17","-module-name","startup_v275","-classpath",cp,"-Xfriend-paths=${File(root,"build/community_attestation/tmp/kotlin-classes/debug").path}","-d",jar.path)+sources.map {it.path}
        val log=File(evidence,"v275-compile.log");val process=ProcessBuilder(command).redirectErrorStream(true).redirectOutput(log).start()
        check(process.waitFor(90,TimeUnit.SECONDS) && process.exitValue()==0){"v2.7.5 original-source compilation failed: ${log.readText().take(6000)}"}
        marker.writeText(canonical(hashes));return jar
    }
    private fun sha(file:File)=MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString(""){"%02x".format(it)}
    private fun run(dir:File,version:String,label:String,legacy:File,cut:String=""):JSONObject {
        // One line per real child process: these tests run for minutes, and verify's stall watcher reads test
        // progress from lines starting with "progress: " (tool/gradle_test_progress.init.gradle).
        println("progress: P2 startup child $label ($version)")
        dir.mkdirs();val facts=File(evidence,"$label-$version-facts.json");facts.delete();val log=File(evidence,"$label-$version-child.log")
        val cp=(if(version=="v275")listOf(legacy.path)+paths() else paths()).joinToString(File.pathSeparator)
        // The child halts at its cut, so Robolectric's native runtime (about 200 MB) is never removed by the child
        // itself. It goes into a folder of the child's own that is removed once the child has ended.
        return ChildJvmTmp.use(childOwner()) {childTmp ->
            val command=listOf(File(System.getProperty("java.home"),"bin/java").path,"--add-opens=java.base/java.io=ALL-UNNAMED","-XX:ActiveProcessorCount=2","-Xmx512m",ChildJvmTmp.javaTmpdirArg(childTmp),"-Dp2.startup.dir=${dir.path}","-Dp2.startup.output=${facts.path}","-Dp2.startup.version=$version","-Dp2.startup.cut=$cut","-cp",cp,"org.junit.runner.JUnitCore",StartupObservationProcessFixture::class.java.name)
            val child=ProcessBuilder(command).redirectErrorStream(true).redirectOutput(log).start()
            try {
                check(child.waitFor(60,TimeUnit.SECONDS) && child.exitValue()==0 && facts.isFile){"startup observation child failed $label/$version: ${log.readText().take(6000)}"}
            }finally {child.destroyForcibly().waitFor()}
            // A halted child cannot remove its Robolectric folders; finding them here shows they went to its own folder.
            if(cut.isNotEmpty())check(childTmp.list().orEmpty().any {it.startsWith("robolectric-")}) {"halted child $label/$version left nothing in its own java.io.tmpdir"}
            JSONObject(facts.readText())
        }
    }
    private fun compare(seed:File,name:String,legacy:File):JSONObject {
        val result=obj("case" to name,"desiredBehavior" to "NOT_SPECIFIED_CONTRACT_PENDING","initialFamily" to JSONObject().apply {seed.listFiles()?.filter {it.isFile}?.forEach {put(it.name,obj("bytes" to it.length(),"sha256" to sha(it)))}})
        for(version in listOf("current","v275")) {
            val dir=File(seed.parentFile,"$name-$version");check(seed.copyRecursively(dir))
            val starts=JSONArray();repeat(3){starts.put(run(dir,version,"$name-start${it+1}",legacy))};result.put(version,starts)
        }
        File(evidence,"$name-comparison.json").writeText(result.toString(2))
        println("P2 observed $name current=${result.getJSONArray("current").let {a ->(0 until a.length()).map {a.getJSONObject(it).getJSONArray("attempts").getJSONObject(0).text("code")}}} v275=${result.getJSONArray("v275").let {a ->(0 until a.length()).map {a.getJSONObject(it).getJSONArray("attempts").getJSONObject(0).text("code")}}}")
        return result
    }
    private fun compareAll(seeds:List<Pair<String,File>>,legacy:File,summary:String) {
        val pool=Executors.newFixedThreadPool(2)
        try {
            val jobs=seeds.map {(name,dir)->pool.submit<JSONObject>{compare(dir,name,legacy).also {println("progress: P2 compared $name")}}}
            val all=JSONArray();jobs.forEach {all.put(it.get(20,TimeUnit.MINUTES))}
            File(evidence,summary).writeText(obj("observationOnly" to true,"automaticRecoveryImplemented" to false,"cases" to all).toString(2))
        }finally {pool.shutdownNow();check(pool.awaitTermination(60,TimeUnit.SECONDS))}
    }
    @Test fun recordConstructedEmptyAndPartialFilesWithoutChangingRecoveryPolicy() {
        val legacy=legacy();val temporary=Files.createTempDirectory("p2-constructed-").toFile()
        try {
            val seeds=listOf("zero_bytes","sqlite_header_zero_tables","partial_participant_only","partial_control_no_row","partial_control_valid_v1").map {kind ->
                val dir=File(temporary,"seed-$kind").also {it.mkdirs()};val file=File(dir,"campaign_control_v1.db")
                if(kind=="zero_bytes")file.writeBytes(byteArrayOf()) else SQLiteDatabase.openOrCreateDatabase(file,null).use {db ->
                    db.disableWriteAheadLogging();db.execSQL("PRAGMA user_version=7")
                    if(kind=="partial_participant_only")db.execSQL("CREATE TABLE participant(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                    if(kind.startsWith("partial_control")) {
                        db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                        if(kind=="partial_control_valid_v1")db.execSQL("INSERT INTO control VALUES('1',?)",arrayOf(obj("schemaVersion" to 1,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,"evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,"resetState" to "Ready").toString()))
                    }
                    // Android opens create android_metadata automatically. Remove it
                    // so "zero tables" and "one partial table" are literal catalog facts.
                    db.execSQL("DROP TABLE IF EXISTS android_metadata")
                    val catalog=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",null).use {c ->JSONArray().apply {while(c.moveToNext())put(c.getString(0))}}
                    check(catalog.length()==if(kind=="sqlite_header_zero_tables")0 else 1)
                    File(evidence,"$kind-initial-catalog.json").writeText(obj("allSqliteTableCount" to catalog.length(),"tables" to catalog).toString(2))
                }
                kind to dir
            }
            compareAll(seeds,legacy,"constructed-summary.json")
        }finally {temporary.deleteRecursively()}
    }
    @Test fun recordActualCreationProcessTerminationAtEveryStartupStage() {
        val legacy=legacy();val temporary=Files.createTempDirectory("p2-creation-cuts-").toFile()
        try {
            val points=listOf("owner","opened","synchronous")+CampaignLedger.tables.map {"table_$it"}+listOf("control_before_write","control_after_write","creation_committed","startup_returned")
            val seeds=points.mapIndexed {index,point ->
                val dir=File(temporary,"seed-$index").also {it.mkdirs()};val result=run(dir,"current","creation-cut-$index-$point",legacy,point)
                check(result.text("cutReached")==point)
                "creation_${index}_$point" to dir
            }.toMutableList()
            // Also preserve original v2.7.5-produced files; a committed schema2 file
            // cannot be used to infer how v2.7.5's own schema1 first creation behaved.
            for(point in listOf("opened","startup_returned")) {
                val dir=File(temporary,"legacy-seed-$point").also {it.mkdirs()}
                check(run(dir,"v275","legacy-creation-cut-$point",legacy,point).text("cutReached")==point)
                seeds.add("legacy_creation_$point" to dir)
            }
            compareAll(seeds,legacy,"creation-cuts-summary.json")
        }finally {temporary.deleteRecursively()}
    }
}
