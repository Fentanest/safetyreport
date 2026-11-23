package com.fentanest.app_file_storage

import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.concurrent.TimeUnit

internal fun jvmIdentity(file: File): String = Files.readAttributes(file.toPath(), "unix:dev,ino", LinkOption.NOFOLLOW_LINKS).let { "${it["dev"]}:${it["ino"]}" }
internal fun childClassPath(vararg types: Class<*>): String = (types.toList() + kotlin.Unit::class.java).map { it.protectionDomain!!.codeSource!!.location.toURI().path }.distinct().joinToString(File.pathSeparator)

class CoordinatorProcess {
    companion object {
        @JvmStatic fun main(args: Array<String>) {
            val c = DatabaseCoordinator(File(args[0]), ::jvmIdentity)
            when (args[1]) {
                "hold" -> c.openConnection().use { println("ready"); System.out.flush(); while (!File(args[2]).exists()) Thread.sleep(5) }
                "exchange" -> try { c.beginDrain().use { it.tryExchange().use { println("acquired") } } } catch (_: DatabaseCoordinator.Busy) { println("busy") }
            }
        }
    }
}
class DatabaseCoordinatorTest {
    private lateinit var tmpRoot: File
    // 시험이 중간에 실패해도 @After가 폴더를 지운다.
    @Before fun setUpTmp() { tmpRoot = Files.createTempDirectory("db-coordinator-").toFile() }
    @After fun tearDownTmp() { tmpRoot.deleteRecursively() }
    private fun lock() = File(File(tmpRoot, "db-coordinator"), "personal.db.file-storage-connection.lock").also { it.parentFile!!.mkdirs() }
    private fun c(file: File) = DatabaseCoordinator(file, ::jvmIdentity)
    private fun busy(body: () -> Unit) { try { body(); fail("must stop without waiting") } catch (_: DatabaseCoordinator.Busy) {} }
    @Test fun connectionRegistrySharesOneOsRangeAndDrainDoesNotWaitOnItself() {
        val file = lock(); val a = c(file).openConnection(); val b = c(file).openConnection()
        val inode = jvmIdentity(file)
        c(file).beginDrain().use { drain ->
            busy { c(file).openConnection() }
            busy { drain.tryExchange() } // same actor still has a connection
            a.close(); busy { drain.tryExchange() }
            b.close(); drain.tryExchange().use { busy { c(file).openConnection() } }
        }
        c(file).openConnection().close(); assertEquals(inode, jvmIdentity(file))
    }
    @Test fun sqlWriteFenceIsSeparateFromConnectionLifetimeAndNeverEvictsOwner() {
        val file = lock(); val a = c(file).openConnection(); val b = c(file).openConnection()
        val write = a.beginWrite(); busy { b.exclusiveWrites() }
        try { a.close(); fail() } catch (_: IllegalStateException) {}
        write.close()
        b.exclusiveWrites().use { busy { b.beginWrite() }; c(file).openConnection().close() }
        b.beginWrite().close(); a.close(); b.close()
    }
    @Test fun independentProcessConnectionBlocksExchangeAndDeathReleasesIt() {
        val file = lock(); val signal = File(file.parentFile, "stop")
        val cp = childClassPath(DatabaseCoordinator::class.java,CoordinatorProcess::class.java,DatabaseCoordinatorTest::class.java)
        val process = ProcessBuilder("${System.getProperty("java.home")}/bin/java", "-cp",cp,CoordinatorProcess::class.java.name,file.path,"hold",signal.path).redirectErrorStream(true).start()
        try {
            val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
            try { assertEquals("ready",pool.submit<String> { process.inputStream.bufferedReader().readLine() }.get(10,TimeUnit.SECONDS)) }
            finally { pool.shutdownNow() }
            c(file).beginDrain().use { busy { it.tryExchange() } }
            process.destroyForcibly(); assertTrue(process.waitFor(10,TimeUnit.SECONDS))
            c(file).beginDrain().use { it.tryExchange().close() }
        } finally { process.destroyForcibly(); signal.delete(); file.delete(); file.parentFile!!.delete() }
    }
    @Test fun changedLockInodeNeverLetsANewActorJoinTheOldLock() {
        val file = lock(); val connection = c(file).openConnection()
        try {
            val other = File(file.parentFile,"replacement").apply { writeText("replacement") }
            check(other.renameTo(file))
            try { c(file).openConnection(); fail() } catch (_: IllegalStateException) {}
        } finally { connection.close() }
    }
}
