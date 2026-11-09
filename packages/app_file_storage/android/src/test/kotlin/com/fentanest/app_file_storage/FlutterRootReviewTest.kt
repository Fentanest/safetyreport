// Reviewer(sol) fold209-7060def4 test, brought in unchanged (source: .team/reviews/fold209-7060def4-evidence/FlutterRootReviewTest.kt).
package com.fentanest.app_file_storage
import android.app.Application
import android.content.Context
import android.content.ContextWrapper
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[28],shadows=[RealLstatShadow::class,RealPosixLstatShadow::class])
class FlutterRootReviewTest {
 private val app get()=RuntimeEnvironment.getApplication() as Application
 private fun folder()=File(StoragePaths.flutterDocuments(app),UUID.randomUUID().toString()).apply{mkdirs()}
 private fun refused(block:()->Unit){try{block();fail("must reject")}catch(_:IllegalArgumentException){}}
 @Test fun traversalAndCrossRootLinksStayRejected(){
  val root=folder();val other=File(app.cacheDir,UUID.randomUUID().toString()).apply{mkdirs()};val keep=File(other,"keep").apply{writeText("keep")}
  Files.createSymbolicLink(File(root,"cross").toPath(),other.toPath())
  refused{PrivateFiles.write(app,File(root,"cross/bad").path,byteArrayOf(1),false)}
  val inner=File(root,"inside").apply{mkdirs()};Files.createSymbolicLink(File(root,"inner").toPath(),inner.toPath())
  refused{PrivateFiles.write(app,File(root,"inner/bad").path,byteArrayOf(1),false)}
  refused{PrivateFiles.write(app,File(StoragePaths.flutterDocuments(app),"../app_other/bad").path,byteArrayOf(1),false)}
  val owned=File(root,"owned").apply{mkdirs()};Files.createSymbolicLink(File(owned,"link").toPath(),other.toPath());PrivateFiles.remove(app,owned.path,true)
  assertEquals("keep",keep.readText());assertFalse(File(inner,"bad").exists())
 }
 @Test fun trustedRootAliasAndNestedTrustedRootsKeepAtomicTmpRules(){
  val real=File(app.cacheDir,UUID.randomUUID().toString()).apply{mkdirs()};val alias=File(app.cacheDir,UUID.randomUUID().toString());Files.createSymbolicLink(alias.toPath(),real.toPath())
  val wrapped=object:ContextWrapper(app){override fun getDir(name:String,mode:Int):File=if(name=="flutter")alias else super.getDir(name,mode)}
  val target=File(alias,"record.json");PrivateFiles.write(wrapped,target.path,"{}".toByteArray(),true)
  File(target.path+".tmp").writeText("partial");PrivateFiles.write(wrapped,target.path,"{\"v\":1}".toByteArray(),true)
  assertFalse(File(target.path+".tmp").exists());assertFalse(File(target.path+".file-storage-part").exists());assertEquals("{\"v\":1}",File(real,"record.json").readText())
  refused{PrivateFiles.remove(wrapped,alias.path,true)};assertTrue(real.isDirectory)
 }
 @Test fun checkedStateUnderFlutterRootDoesNotResetCorruptEvidence(){
  val f=File(folder(),"state")
  fun valid(b:ByteArray){require(b.toString(Charsets.UTF_8).matches(Regex("[0-9]+")))}
  val state=CheckedAtomicState(f,{PrivateFiles.path(app,f.path);Unit},JvmStateIo())
  state.write("7".toByteArray(),::valid){f.readBytes()};File(f.path+".bak").writeText("corrupt")
  val before=f.parentFile!!.listFiles()!!.associate{it.name to it.readBytes().toList()}
  try{state.read(::valid){f.readBytes()};fail("must block corruption")}catch(_:IllegalArgumentException){}
  assertEquals(before,f.parentFile!!.listFiles()!!.associate{it.name to it.readBytes().toList()})
 }
 @Test fun quarantineRecoveryUnderFlutterRootPreservesMainAndWal(){
  val f=File(folder(),"campaign_control_v1.db").apply{writeText("main")};File(f.path+"-wal").writeText("wal")
  val plan=QuarantineManifest.capture(f,UUID.randomUUID().toString(),listOf("","-wal","-shm","-journal").map{File(f.path+it+".corrupt."+UUID.randomUUID())},{PrivateFiles.path(app,f.path);Unit})
  File(plan.file.path+".new").writeText(plan.json())
  val r=DatabaseStartupRecovery.recover(f,{PrivateFiles.path(app,f.path);Unit},JvmStateIo())
  assertEquals("needs_recovery",r.status);assertEquals("main",f.readText());assertEquals("wal",File(f.path+"-wal").readText())
 }
}
