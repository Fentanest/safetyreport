package com.fentanest.app_file_storage

import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/** Independent JVM fixture using the same stable OS lock and exact ASCII bytes.
 * The legacy branch models API24-29's .bak protocol; platform reader behavior is
 * independently exercised by CheckedAtomicStateTest's SDK matrix.
 */
class SequenceProcess {
    companion object {
        @JvmStatic fun main(args: Array<String>) {
            val root=File(args[0]);val file=File(root,"sequence");val mode=args[1];val point=args.getOrElse(3){""}
            repeat(args[2].toInt()) {
                RandomAccessFile(File(root,"runtime.lock"),"rw").use { handle -> handle.channel.lock().use {
                    val valid:(ByteArray)->Unit = { bytes -> val text=bytes.toString(Charsets.US_ASCII);require(Regex("0|[1-9][0-9]*").matches(text)); require(text.toLong() in 0..9007199254740991L) }
                    val io=JvmStateIo { if (it==point) Runtime.getRuntime().halt(71) }
                    val state=CheckedAtomicState(file,{check(handle.channel.isOpen)},io,{check(!Files.isSymbolicLink(it.toPath()))})
                    val previous=if(mode=="legacy") {
                        val backup=File(file.path+".bak");if(backup.exists())check(backup.renameTo(file))
                        if(file.exists())file.readBytes().also(valid).toString(Charsets.US_ASCII).toLong() else 0L
                    } else state.read(valid){file.readBytes()}?.toString(Charsets.US_ASCII)?.toLong()?:0L
                    check(previous<9007199254740991L);val next=previous+1;val bytes=next.toString().toByteArray(Charsets.US_ASCII)
                    if(mode=="legacy") {
                        val backup=File(file.path+".bak")
                        if(file.exists())check(file.renameTo(backup))
                        FileOutputStream(file).use { out -> out.write(bytes);out.fd.sync() }
                        if(backup.exists())check(backup.delete())
                        check(file.readBytes().contentEquals(bytes))
                    } else state.write(bytes,valid){file.readBytes()}
                    // Independent success oracle is recorded at the caller's
                    // successful-response linearization point, under its lock.
                    FileOutputStream(File(root,"success-oracle"),true).use { out -> out.write("$next\n".toByteArray());out.fd.sync() }
                } }
            }
        }
    }
}
class SequenceProcessTest {
    private fun root()=Files.createTempDirectory("sequence-process-").toFile()
    private fun process(root:File,mode:String,count:Int,point:String=""):Process = ProcessBuilder(
        "${System.getProperty("java.home")}/bin/java","-cp",childClassPath(SequenceProcess::class.java,CheckedAtomicState::class.java,JvmStateIo::class.java),
        SequenceProcess::class.java.name,root.path,mode,"$count",point).redirectErrorStream(true).start()
    private fun wait(process:Process):Int {
        try { assertTrue(process.waitFor(20,TimeUnit.SECONDS)); val output=process.inputStream.bufferedReader().readText(); if(process.exitValue()!=0&&process.exitValue()!=71)System.err.println(output);return process.exitValue() }
        finally { process.destroyForcibly() }
    }
    private fun oracle(root:File)=File(root,"success-oracle").readLines().map(String::toLong)
    @Test fun twoProcessesOldAndNewWriterSerializeAndEverySuccessfulResponseStrictlyIncreases() {
        val root=root()
        try {
            val a=process(root,"checked",30);val b=process(root,"legacy",30)
            assertEquals(0,wait(a));assertEquals(0,wait(b))
            val oracle=oracle(root);assertEquals((1L..60L).toList(),oracle)
            assertEquals("60",File(root,"sequence").readText())
        } finally { root.deleteRecursively() }
    }
    @Test fun actualProcessDeathAtHalfWriteAndAfterRenameNeverDuplicatesSuccessfulSequence() {
        val root=root();File(root,"sequence").writeText("7")
        try {
            assertEquals(71,wait(process(root,"checked",1,"write_half")))
            assertEquals("7",File(root,"sequence").readText())
            assertEquals(0,wait(process(root,"legacy",2)))
            assertEquals(0,wait(process(root,"checked",2)))
            assertEquals(71,wait(process(root,"checked",1,"renamed")))
            assertEquals(0,wait(process(root,"checked",2)))
            val results=oracle(root);assertEquals(listOf(8L,9L,10L,11L,13L,14L),results)
            assertTrue(results.zipWithNext().all { (a,b)->b>a })
        } finally { root.deleteRecursively() }
    }
    @Test fun interruptedFirstCreationLeavesNewOnlyAndDoesNotBecomeZeroOrNewInstallId() {
        val root=root()
        try {
            assertEquals(71,wait(process(root,"checked",1,"write_half")))
            val fresh=File(root,"sequence.new");assertTrue(fresh.exists())
            val before=fresh.readBytes()
            assertNotEquals(0,wait(process(root,"checked",1)))
            assertArrayEquals(before,fresh.readBytes());assertFalse(File(root,"success-oracle").exists())
        } finally { root.deleteRecursively() }
    }
}
