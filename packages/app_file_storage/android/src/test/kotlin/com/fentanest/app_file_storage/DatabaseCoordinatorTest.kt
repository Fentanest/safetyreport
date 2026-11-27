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
    // 시험이 연 잠금·연결·자식 프로세스를 모아 둔다. 시험이 중간에 실패해도 @After가
    // 먼저 전부 역순으로 닫고(자식은 종료를 확인하고) 그다음 폴더를 지운다.
    private val openResources = mutableListOf<Closeable>()
    @Before fun setUpTmp() { tmpRoot = Files.createTempDirectory("db-coordinator-").toFile() }
    private fun <T : Closeable> keep(resource: T): T { openResources.add(resource); return resource }
    @After fun tearDownTmp() = releaseAndDelete()
    // 닫기·삭제 오류는 버리지 않고 다시 던진다. 닫지 못한 것이 있으면(자식이 끝났는지
    // 확인하지 못한 경우 포함) 폴더를 지우지 않고 그 사실을 오류에 담는다.
    private fun releaseAndDelete(beforeDelete: () -> Unit = {}) {
        var first: Throwable? = null
        fun record(e: Throwable) { if (first == null) first = e else first!!.addSuppressed(e) }
        for (resource in openResources.asReversed()) {
            try { resource.close() } catch (e: Throwable) { record(e) }
        }
        openResources.clear()
        if (first != null) {
            record(IllegalStateException("db-coordinator tmp kept: a resource did not close: $tmpRoot"))
        } else {
            try {
                beforeDelete()
                check(tmpRoot.deleteRecursively()) { "db-coordinator tmp not deleted: $tmpRoot" }
            } catch (e: Throwable) { record(e) }
        }
        if (first != null) throw first!!
    }
    // 자식에 종료를 요청하고 실제로 끝났는지 확인한다. 끝나지 않으면 던진다.
    private fun stopChild(process: Process) {
        process.destroyForcibly()
        check(process.waitFor(10, TimeUnit.SECONDS)) { "coordinator child did not exit: $process" }
    }
    // 잠금을 잡고 기다리는 자식 프로세스. 시작하자마자 종료 확인을 정리 목록에 넣는다.
    private fun startHoldingChild(file: File, signal: File): Process {
        val cp = childClassPath(DatabaseCoordinator::class.java,CoordinatorProcess::class.java,DatabaseCoordinatorTest::class.java)
        val process = ProcessBuilder("${System.getProperty("java.home")}/bin/java", "-Djava.io.tmpdir=${System.getProperty("java.io.tmpdir")}", "-cp",cp,CoordinatorProcess::class.java.name,file.path,"hold",signal.path).apply { environment().remove("JAVA_TOOL_OPTIONS"); environment().remove("_JAVA_OPTIONS") }.redirectErrorStream(true).start()
        keep(Closeable { stopChild(process) })
        val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
        try { assertEquals("ready",pool.submit<String> { process.inputStream.bufferedReader().readLine() }.get(10,TimeUnit.SECONDS)) }
        finally { pool.shutdownNow() }
        return process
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
        val process = startHoldingChild(file, signal)
        keep(c(file).beginDrain()).use { busy { keep(it.tryExchange()) } }
        process.destroyForcibly(); assertTrue(process.waitFor(10,TimeUnit.SECONDS))
        keep(c(file).beginDrain()).use { keep(it.tryExchange()).close() }
    }
    @Test fun cleanupConfirmsChildExitBeforeDeletingTmp() {
        val file = lock(); val process = startHoldingChild(file, File(file.parentFile, "stop"))
        var aliveAtDelete: Boolean? = null
        releaseAndDelete { aliveAtDelete = process.isAlive }
        assertEquals(false, aliveAtDelete)
        assertFalse(tmpRoot.exists())
    }
    @Test fun cleanupKeepsTmpAndReportsWhenAResourceDidNotClose() {
        lock()
        val injected = IllegalStateException("injected close failure")
        keep(Closeable { throw injected })
        val thrown = try { releaseAndDelete(); null } catch (e: Throwable) { e }
        assertSame(injected, thrown)
        assertTrue(thrown!!.suppressed.single().message!!.startsWith("db-coordinator tmp kept"))
        assertTrue(tmpRoot.exists())
        releaseAndDelete() // 남긴 폴더는 이 시험이 치운다(닫을 것이 남지 않았다).
        assertFalse(tmpRoot.exists())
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
