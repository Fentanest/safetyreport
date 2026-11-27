package com.fentanest.community_attestation

import org.junit.Test
import org.junit.Before
import org.junit.After
import com.fentanest.app_file_storage.NativeFileLocks
import org.junit.Assert.*
import java.io.File
import java.nio.file.Files

/** Executed in a real child JVM, not a mocked process-alive boolean. */
object CampaignOwnerProbe {
    @JvmStatic fun main(args:Array<String>) {
        StorageHostLockIdentity.install()
        try {
            val lock=CampaignOwnerLock(File(args[0])) {Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            println("OWNED");System.out.flush()
            if(args.getOrNull(1)=="hold")System.`in`.read()
            check(lock.valid())
        } catch(e:ControlError) {println(e.code);System.out.flush();kotlin.system.exitProcess(2)}
    }
}
class CampaignOwnerLockTest {
    @Before fun identity(){StorageHostLockIdentity.install()}
    @After fun identityDone(){StorageHostLockIdentity.clear()}
    private fun process(file:File,hold:Boolean=false):Process {
        val classes=listOf(CampaignOwnerProbe::class.java,CampaignOwnerLock::class.java,NativeFileLocks::class.java,StorageHostLockIdentity::class.java,kotlin.jvm.internal.Intrinsics::class.java,android.content.Context::class.java)
        val cp=classes.map {it.protectionDomain.codeSource.location.toURI().path}.distinct().joinToString(File.pathSeparator)
        return ProcessBuilder(File(System.getProperty("java.home"),"bin/java").path,"-Djava.io.tmpdir=${System.getProperty("java.io.tmpdir")}","-cp",cp,CampaignOwnerProbe::class.java.name,file.path,if(hold)"hold" else "once").apply { environment().remove("JAVA_TOOL_OPTIONS"); environment().remove("_JAVA_OPTIONS") }.redirectErrorStream(true).start()
    }
    @Test fun liveOwnerBlocksOtherProcessAndOnlyActualDeathReleasesLock() {
        val dir=Files.createTempDirectory("campaign-owner").toFile();val file=File(dir,"campaign_owner.lock")
        val owner=process(file,true)
        try {
            assertEquals("OWNED",owner.inputStream.bufferedReader().readLine())
            val second=process(file)
            assertEquals("Unavailable",second.inputStream.bufferedReader().readLine());assertEquals(2,second.waitFor())
            assertTrue(owner.isAlive)
            owner.destroyForcibly();owner.waitFor()
            val next=process(file)
            assertEquals("OWNED",next.inputStream.bufferedReader().readLine());assertEquals(0,next.waitFor())
        } finally {owner.destroyForcibly();dir.deleteRecursively()}
    }
    @Test fun pathReplacementIsDetectedWithoutReacquiring() {
        val dir=Files.createTempDirectory("campaign-owner-replaced").toFile();val file=File(dir,"campaign_owner.lock")
        val lock=CampaignOwnerLock(file) {Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        assertTrue(lock.valid());assertTrue(file.renameTo(File(dir,"old.lock")));file.writeText("")
        assertFalse(lock.valid())
        // No production close/release exists; the test JVM retains the lock until exit.
        dir.deleteRecursively()
    }
}
