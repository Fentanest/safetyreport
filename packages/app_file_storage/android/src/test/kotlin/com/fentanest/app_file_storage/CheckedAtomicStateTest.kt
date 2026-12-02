package com.fentanest.app_file_storage

import android.app.Application
import android.util.AtomicFile
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.channels.FileChannel
import java.nio.file.StandardOpenOption
import java.util.concurrent.Executors

internal class JvmStateIo(private val fault: (String) -> Unit = {}) : StateIo {
    override fun write(file: File, bytes: ByteArray) {
        FileOutputStream(file).use {
            it.write(bytes, 0, bytes.size / 2); fault("write_half")
            it.write(bytes, bytes.size / 2, bytes.size - bytes.size / 2)
            fault("sync"); it.fd.sync(); fault("close")
        }
    }
    override fun syncFile(file: File) { fault("read_sync"); RandomAccessFile(file, "r").use { it.fd.sync() } }
    override fun syncDirectory(directory: File) {
        fault("directory_sync")
        FileChannel.open(directory.toPath(), StandardOpenOption.READ).use { it.force(true) }
    }
    override fun rename(from: File, to: File) { fault("rename"); check(from.renameTo(to)); fault("renamed") }
    override fun remove(file: File) { fault("remove"); check(file.delete()) }
}

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 29, 33, 35])
class CheckedAtomicStateTest {
    private val max = 9007199254740991L
    private fun valid(bytes: ByteArray) {
        val text = bytes.toString(Charsets.US_ASCII)
        require(Regex("0|[1-9][0-9]*").matches(text)); require(text.toLong() in 0..max)
    }
    private fun root() = File(RuntimeEnvironment.getApplication().cacheDir, java.util.UUID.randomUUID().toString()).apply { mkdirs() }
    private fun read(file: File) = AtomicFile(file).openRead().use { it.readBytes() }
    @Test fun allAbsentIsTheOnlyFirstCreationAndOldReaderSeesExactBytes() {
        val file = File(root(), "sequence")
        val state = CheckedAtomicState(file, {}, JvmStateIo())
        assertNull(state.read(::valid) { read(file) })
        state.write("1".toByteArray(), ::valid) { read(file) }
        assertEquals("1", read(file).toString(Charsets.US_ASCII))
        assertFalse(File(file.path + ".new").exists()); assertFalse(File(file.path + ".bak").exists())
    }
    @Test fun backupWinsMixedCandidatesAndNewOnlyOrCorruptionNeverReset() {
        for (base in listOf(false, true)) {
            val file = File(root(), "sequence")
            if (base) file.writeText("8")
            File(file.path + ".bak").writeText("7"); File(file.path + ".new").writeText("9")
            assertEquals("7", CheckedAtomicState(file, {}, JvmStateIo()).read(::valid) { read(file) }!!.toString(Charsets.US_ASCII))
        }
        for (kind in listOf("new_only", "bad_base", "bad_backup", "overflow")) {
            val file = File(root(), "sequence")
            when (kind) {
                "new_only" -> File(file.path + ".new").writeText("1")
                "bad_base" -> file.writeText("bad")
                "bad_backup" -> { file.writeText("8"); File(file.path + ".bak").writeText("bad") }
                else -> file.writeText("9007199254740992")
            }
            val before = file.parentFile!!.listFiles()!!.associate { it.name to it.readBytes().toList() }
            try { CheckedAtomicState(file, {}, JvmStateIo()).read(::valid) { read(file) }; fail(kind) } catch (_: IllegalArgumentException) {} catch (_: IllegalStateException) {}
            assertEquals(before, file.parentFile!!.listFiles()!!.associate { it.name to it.readBytes().toList() })
        }
    }
    @Test fun failedCommitNeverReturnsSuccessAndSuccessOracleStrictlyIncreases() {
        for (point in listOf("write_half", "sync", "close", "rename", "directory_sync", "readback")) {
            val file = File(root(), "sequence").apply { writeText("3") }
            var armed = false; var fired = false; var renamed = false
            val io = JvmStateIo { if (armed && it == "rename") renamed = true; if (armed && !fired && it == point && (point != "directory_sync" || renamed)) { fired = true; throw java.io.IOException(point) } }
            val successes = mutableListOf<Long>(3)
            fun next(fault: Boolean): Long {
                val state = CheckedAtomicState(file, {}, io)
                val previous = state.read(::valid) { read(file) }!!.toString(Charsets.US_ASCII).toLong()
                check(previous < max)
                armed = fault
                val value = previous + 1
                // State.write checks the previous candidate first; a directory
                // failure there must also be reported, not counted successful.
                state.write(value.toString().toByteArray(), ::valid) {
                    if (armed && point == "readback" && !fired && file.readText() != previous.toString()) { fired = true; throw java.io.IOException(point) }
                    read(file)
                }
                return value
            }
            try { successes.add(next(true)); fail(point) } catch (_: java.io.IOException) {}
            assertTrue(point, fired); armed = false
            repeat(4) { successes.add(next(false)) }
            assertTrue(point, successes.zipWithNext().all { (a,b) -> b > a })
        }
    }
    @Test fun maximumAndUuidJsonVectorsKeepCallerSerialization() {
        val file = File(root(), "sequence").apply { writeText((max - 1).toString()) }
        CheckedAtomicState(file, {}, JvmStateIo()).write(max.toString().toByteArray(), ::valid) { read(file) }
        assertEquals(max.toString(), read(file).toString(Charsets.US_ASCII))
        val uuid = "b70d3b00-8580-4bcf-87c4-7ae4bccfb995".toByteArray()
        val id = File(root(), "community_install.id")
        CheckedAtomicState(id, {}, JvmStateIo()).write(uuid, { java.util.UUID.fromString(it.toString(Charsets.UTF_8)) }) { read(id) }
        assertArrayEquals(uuid, read(id))
        for (version in 1..2) {
            val json = "{\"format_version\":$version,\"pending_append\":{\"row\":{\"seq\":1}}}".toByteArray()
            val state = File(root(), "state.json")
            CheckedAtomicState(state, {}, JvmStateIo()).write(json, { org.json.JSONObject(it.toString(Charsets.UTF_8)) }) { read(state) }
            assertArrayEquals(json, read(state))
        }
    }
    @Test fun fixedRecordV1V2Utf8LfAndPendingTailRepairKeepExactCallerBytes() {
        for(version in 1..2) {
            val directory=root();val file=File(directory,"2026-11-08.jsonl")
            val row=org.json.JSONObject().put("seq",1).put("occurred_at_client","2026-11-08T00:00:00.000Z")
                .put("run_id","22222222-2222-4222-8222-222222222222").put("category","upload").put("stage","upload")
                .put("result_code","started").put("counts",org.json.JSONObject()).put("duration_ms",0).put("app_version","2.7.0")
            val record=org.json.JSONObject().put("owner","33333333-3333-4333-8333-333333333333").put("login_epoch","a".repeat(64))
                .put("install_id","44444444-4444-4444-8444-444444444444").put("stream_epoch","55555555-5555-4555-8555-555555555555")
                .put("row",row).put("terminal",false)
            if(version==2)record.put("record_version",2).put("execution_id","11111111-1111-4111-8111-111111111111:1")
                .put("correlation_run_id","22222222-2222-4222-8222-222222222222").put("correlation_kind","keyed")
                .put("start_seq",1).put("start_stream_epoch","55555555-5555-4555-8555-555555555555")
            val json=record.toString()+"\n"
            val bytes=json.toByteArray(Charsets.UTF_8)
            val append=CheckedAppendFile(file,{},JvmStateIo()::syncDirectory)
            append.append(0,bytes);assertArrayEquals(bytes,file.readBytes());assertEquals(1,file.readLines().size)
            org.json.JSONObject(file.readLines().single()) // old line reader projection
            try { append.append(0,bytes);fail("must not duplicate committed row") } catch (_: IllegalStateException) {}
            val fault=CheckedAppendFile(file,{},JvmStateIo()::syncDirectory) { if(it=="append_half")throw java.io.IOException("tail") }
            try { fault.append(file.length(),bytes);fail() } catch (_: java.io.IOException) {}
            val partial=file.length();assertTrue(partial>bytes.size)
            append.truncate(partial,bytes.size.toLong());append.append(bytes.size.toLong(),bytes)
            assertArrayEquals(bytes+bytes,file.readBytes())
            // Multibyte IO is a separate byte vector, not an invalid app_version
            // in the business work-log wire contract (which requires semver).
            val unicode=File(directory,"utf8.bytes");val unicodeBytes="한글\n".toByteArray(Charsets.UTF_8)
            CheckedAppendFile(unicode,{},JvmStateIo()::syncDirectory).append(0,unicodeBytes)
            assertArrayEquals(unicodeBytes,unicode.readBytes())
        }
    }
    @Test fun appendSliceReadsExactBytesAndRejectsStaleLength() {
        val bytes = "line\n한글".toByteArray(Charsets.UTF_8)
        val file = File(root(), "2026-11-08.jsonl").apply { writeBytes(bytes) }
        val append = CheckedAppendFile(file, {}, JvmStateIo()::syncDirectory)
        val length = bytes.size.toLong()

        assertArrayEquals(bytes.copyOfRange(5, 8), append.readSlice(length, 5, 3))
        val error = assertThrows(IllegalStateException::class.java) {
            append.readSlice(length - 1, 5, 3)
        }
        assertEquals("append_length_changed", error.message)
        assertArrayEquals(bytes, file.readBytes())
    }
    @Test fun facadeUsesBorrowedActualLockOnWorkerThreadWithoutEngine() {
        val app = RuntimeEnvironment.getApplication()
        val directory = PrivateFiles.ensureDirectory(app,File(app.noBackupFilesDir,"community_attestation").path); val lockFile = File(directory, "runtime.lock")
        val name = "sequence-" + "a".repeat(64)
        val worker = Executors.newSingleThreadExecutor()
        try { worker.submit {
            RandomAccessFile(lockFile, "rw").use { handle -> handle.channel.lock().use { lock ->
                val proof = NativeStorage.borrowStateLock(app, lockFile.path, handle, lock)
                val state = NativeStorage.checkedState(app, File(directory, name).path, proof)
                // Construction/read of absent state needs no Activity, channel,
                // plugin or Flutter engine. Android directory fsync is tested
                // separately; the failure backend cannot turn it into success.
                assertNull(state.read(::valid) { read(File(directory, name)) })
                lock.release()
                try { state.read(::valid) { byteArrayOf() }; fail() } catch (_: IllegalStateException) {}
            } }
        }.get() } finally { worker.shutdownNow() }
    }
    @Test @Config(sdk = [28,33]) fun checkedStateRejectsCreationScopeRecordFamily() {
        // F8(c): the creation-scope record has its own fixed file transition
        // (tmp write + fsync + rename), never CheckedAtomicState. Any record
        // family path through checkedState is refused.
        val app = RuntimeEnvironment.getApplication()
        val directory = PrivateFiles.ensureDirectory(app, File(app.noBackupFilesDir, "creation-scope").path)
        val lockFile = File(directory, "writer.lock")
        RandomAccessFile(lockFile, "rw").use { handle ->
            handle.channel.lock().use { lock ->
                val held = NativeStorage.borrowStateLock(app, lockFile.path, handle, lock)
                val record = CreationScopeRecord.fileFor(
                    CreationScopeRecord.root(app),
                    "/d/community.db",
                )
                try {
                    NativeStorage.checkedState(app, record.path, held)
                    fail(record.path)
                } catch (e: IllegalArgumentException) {
                    assertEquals("checked_state_scope", e.message)
                }
            }
        }
    }

    @Test @Config(sdk = [28,33]) fun facadeBindsStateToItsExistingLockAndRejectsDatabaseRoots() {        val app=RuntimeEnvironment.getApplication()
        val directory=PrivateFiles.ensureDirectory(app,File(app.noBackupFilesDir,"community_attestation").path)
        val lockFile=File(directory,"runtime.lock")
        RandomAccessFile(lockFile,"rw").use { handle -> handle.channel.lock().use { lock ->
            val held=NativeStorage.borrowStateLock(app,lockFile.path,handle,lock)
            for(path in listOf(File(app.noBackupFilesDir,"community_install.id").path,
                app.getDatabasePath("standalone_reports.db").path,File(app.cacheDir,"state.json").path)) {
                try { NativeStorage.checkedState(app,path,held);fail(path) } catch (_: IllegalArgumentException) {}
            }
        } }
    }
    @Test @Config(sdk = [33]) fun oldFinishWriteReturnsNormallyWhenRenameFails() {
        val directory = root(); val file = File(directory, "sequence").apply { writeText("3") }
        val atomic = AtomicFile(file); val out = atomic.startWrite(); out.write("4".toByteArray())
        check(directory.setWritable(false, false))
        try { atomic.finishWrite(out); assertEquals("3", file.readText()) }
        finally { directory.setWritable(true, true) }
        // Old allocator returned 4 despite base still 3; retry would return 4.
        assertEquals(4, file.readText().toInt() + 1)
    }
}
