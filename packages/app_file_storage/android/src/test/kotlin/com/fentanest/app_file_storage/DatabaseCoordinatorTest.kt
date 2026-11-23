package com.fentanest.app_file_storage

import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.Closeable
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
    private val openResources = mutableListOf<Closeable>()
    @Before fun setUpTmp() { tmpRoot = Files.createTempDirectory("db-coordinator-").toFile() }
    // 시험이 연 잠금·연결을 모아 둔다. 시험이 중간에 실패해도 @After가 먼저 전부 닫고
    // 그다음 폴더를 지운다. 닫기·삭제 오류는 버리지 않고 다시 던진다.
    private fun <T : Closeable> keep(resource: T): T { openResources.add(resource); return resource }
    @After fun tearDownTmp() {
        var first: Throwable? = null
        for (resource in openResources.asReversed()) {
            try { resource.close() } catch (e: Throwable) { if (first == null) first = e else first.addSuppressed(e) }
        }
        openResources.clear()
        try {
            check(tmpRoot.deleteRecursively()) { "db-coordinator tmp not deleted: $tmpRoot" }
        } catch (e: Throwable) { if (first == null) first = e else first.addSuppressed(e) }
        if (first != null) throw first!!
    }
    private fun lock() = File(File(tmpRoot, "db-coordinator"), "personal.db.file-storage-connection.lock").also { it.parentFile!!.mkdirs() }
    private fun c(file: File) = DatabaseCoordinator(file, ::jvmIdentity)
    private fun busy(body: () -> Unit) { try { body(); fail("must stop without waiting") } catch (_: DatabaseCoordinator.Busy) {} }
    @Test fun connectionRegistrySharesOneOsRangeAndDrainDoesNotWaitOnItself() {
        val file = lock(); val a = keep(c(file).openConnection()); val b = keep(c(file).openConnection())
        val inode = jvmIdentity(file)
        keep(c(file).beginDrain()).use { drain ->
            busy { keep(c(file).openConnection()) }
            busy { keep(drain.tryExchange()) } // same actor still has a connection
            a.close(); busy { keep(drain.tryExchange()) }
            b.close(); keep(drain.tryExchange()).use { busy { keep(c(file).openConnection()) } }
        }
        keep(c(file).openConnection()).close(); assertEquals(inode, jvmIdentity(file))
    }
    @Test fun sqlWriteFenceIsSeparateFromConnectionLifetimeAndNeverEvictsOwner() {
        val file = lock(); val a = keep(c(file).openConnection()); val b = keep(c(file).openConnection())
        val write = keep(a.beginWrite()); busy { keep(b.exclusiveWrites()) }
        try { a.close(); fail() } catch (_: IllegalStateException) {}
        write.close()
        keep(b.exclusiveWrites()).use { busy { keep(b.beginWrite()) }; keep(c(file).openConnection()).close() }
        keep(b.beginWrite()).close(); a.close(); b.close()
    }
    @Test fun independentProcessConnectionBlocksExchangeAndDeathReleasesIt() {
        val file = lock(); val signal = File(file.parentFile, "stop")
        val cp = childClassPath(DatabaseCoordinator::class.java,CoordinatorProcess::class.java,DatabaseCoordinatorTest::class.java)
        val process = ProcessBuilder("${System.getProperty("java.home")}/bin/java", "-cp",cp,CoordinatorProcess::class.java.name,file.path,"hold",signal.path).redirectErrorStream(true).start()
        try {
            val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
            try { assertEquals("ready",pool.submit<String> { process.inputStream.bufferedReader().readLine() }.get(10,TimeUnit.SECONDS)) }
            finally { pool.shutdownNow() }
            keep(c(file).beginDrain()).use { busy { keep(it.tryExchange()) } }
            process.destroyForcibly(); assertTrue(process.waitFor(10,TimeUnit.SECONDS))
            keep(c(file).beginDrain()).use { keep(it.tryExchange()).close() }
        } finally { process.destroyForcibly(); signal.delete(); file.delete(); file.parentFile!!.delete() }
    }
    @Test fun changedLockInodeNeverLetsANewActorJoinTheOldLock() {
        val file = lock(); val connection = keep(c(file).openConnection())
        try {
            val other = File(file.parentFile,"replacement").apply { writeText("replacement") }
            check(other.renameTo(file))
            try { keep(c(file).openConnection()); fail() } catch (_: IllegalStateException) {}
        } finally { connection.close() }
    }
}
