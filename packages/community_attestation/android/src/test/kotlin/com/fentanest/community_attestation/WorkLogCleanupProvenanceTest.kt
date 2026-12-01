package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.StorageSystemCalls
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class WorkLogCleanupProvenanceTest {
    private val app = RuntimeEnvironment.getApplication()
    private val root = File(app.noBackupFilesDir, "work_logs")
    private val stateFile = File(root, "state.json")
    private val codes = JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
    private val owner = uuid()
    private val other = uuid()
    private val login = "a".repeat(64)
    private val start = Calendar.getInstance().apply { clear(); set(2026, Calendar.NOVEMBER, 23, 23, 59, 59) }.timeInMillis
    private var time = start
    private var fault: (String) -> Unit = {}
    private val receiptsKey = "cleanup_provenance"
    private val pendingKey = "pending_cleanup"

    @Before fun installIo() = installStorageHostIo()
    @After fun removeFiles() {
        root.deleteRecursively()
        clearStorageHostIo()
    }

    private fun jump(days: Long) { time = start + TimeUnit.DAYS.toMillis(days) }
    private fun day(at: Long) = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(at))
    private fun appendFile() = File(root, "${day(time)}.jsonl")
    private fun state() = JSONObject(stateFile.readText())
    private fun receipts() = state().getJSONArray(receiptsKey).objects()
    private fun streams() = state().getJSONObject("streams")
    private fun stream(epoch: String) = streams().getJSONObject(epoch)
    private fun store(max: Long = 20L * 1024 * 1024) =
        NativeWorkLogStore(root, codes, { time }, max, fault = { fault(it) }, context = app)
    private fun JSONArray.objects() = (0 until length()).map(::getJSONObject)

    private fun begin(s: NativeWorkLogStore, account: String? = owner, version: String = "2.7.12") =
        s.begin(account, if (account == null) "unbound" else login, if (account == owner) uuid() else null,
            "rating", "upload", version)

    private fun finish(s: NativeWorkLogStore, run: Map<String, Any?>) =
        s.finish(run["execution_id"] as String, "request_failed", obj("failed" to 1))

    private fun complete(s: NativeWorkLogStore, account: String? = owner, version: String = "2.7.12") =
        begin(s, account, version).also { finish(s, it) }

    private fun ack(s: NativeWorkLogStore, batch: JSONObject, seq: Long, received: Int, lost: Int) {
        s.acknowledge(owner, obj("contract_version" to 1, "kind" to "work_log", "batch_id" to batch.getString("batch_id"),
            "ack_seq" to seq, "received_count" to received, "lost_count" to lost))
    }

    private fun ranges(receipt: JSONObject, epoch: String) =
        receipt.getJSONArray("streams").objects().single { it.getString("stream_epoch") == epoch }
            .getJSONArray("ranges").objects()
    private fun interval(range: JSONObject) = range.getLong("from_seq")..range.getLong("to_seq")
    private fun checkIdentity(receipt: JSONObject, file: File, bytes: ByteArray) {
        assertEquals(1, receipt.getInt("schema_version"))
        assertEquals(state().getString("install_id"), receipt.getString("install_id"))
        assertEquals(state().getString("store_generation"), receipt.getString("store_generation"))
        assertEquals(file.name, receipt.getString("file_name"))
        assertEquals(bytes.size, receipt.getInt("byte_length"))
        val expected = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        assertEquals(expected, receipt.getString("sha256"))
    }

    @Test fun retentionRecordsExactMixedStreamRangesAndKeepsWirePrivate() {
        val s = store()
        val old = appendFile()
        val acked = complete(s)
        val epoch = acked["stream_epoch"] as String
        ack(s, JSONObject(s.nextBatch(owner)!!), 2, 2, 0)
        complete(s)
        s.nextBatch(owner)
        s.rejectPending(owner, "invalid_row", 1) // seq 4 is already a gap
        repeat(2) { complete(s) }
        val otherEpoch = complete(s, other)["stream_epoch"] as String
        val unboundEpoch = complete(s, null)["stream_epoch"] as String
        val overnight = begin(s)
        val bytes = old.readBytes()
        time += 2000
        finish(s, overnight)
        val nextDay = appendFile()
        val pending = JSONObject(s.nextBatch(owner)!!)
        val exportDir = File(app.cacheDir, "cleanup-export")
        try {
            jump(13)
            assertEquals(2, s.dates(owner).size)
            assertArrayEquals(bytes, old.readBytes())
            assertFalse(state().has(receiptsKey))
            val read = s.read(owner, day(start), null)
            assertEquals(9, read.size)
            val export = File(s.export(owner, day(start), null, exportDir)).readLines()
            assertEquals(read, export)
            for (row in read + export) assertEquals("rating", JSONObject(row).getString("category"))

            jump(14)
            assertEquals(listOf(day(start + 2000)), s.dates(owner))
            assertFalse(old.exists())
            assertTrue(nextDay.exists())
            assertNull(s.nextBatch(owner))
            val probe = JSONObject(s.pendingProbe(owner)!!)
            assertEquals(pending.getString("batch_id"), probe.getString("batch_id"))
            assertEquals("resolved", s.resolveProbe(owner, epoch, 2, true))
            val batch = JSONObject(s.nextBatch(owner)!!)
            assertEquals(listOf(3L..3L, 4L..4L, 5L..9L), batch.getJSONArray("gaps").objects().map(::interval))
            assertEquals(listOf(10L), batch.getJSONArray("rows").objects().map { it.getLong("seq") })
            assertEquals(pending.keys().asSequence().toSet(), batch.keys().asSequence().toSet())
            assertFalse(batch.toString().contains(receiptsKey))
            val liveDate = day(start + 2000)
            val liveWireRow = batch.getJSONArray("rows").getJSONObject(0)
            assertEquals(canonical(liveWireRow), canonical(JSONObject(s.read(owner, liveDate, null).single())))
            val liveExport = File(s.export(owner, liveDate, null, exportDir)).readLines().single()
            assertEquals(canonical(liveWireRow), canonical(JSONObject(liveExport)))
            assertTrue(File(s.export(owner, day(start), null, exportDir)).readText().isEmpty())

            val receipt = receipts().single()
            checkIdentity(receipt, old, bytes)
            val ownerRanges = ranges(receipt, epoch)
            assertEquals(listOf(3L..3L, 5L..9L), ownerRanges.map(::interval))
            assertEquals(listOf(1, 5), ownerRanges.map { it.getInt("count") })
            val tuples = ownerRanges.last().getJSONArray("tuples").objects().associateBy { it.getString("result_code") }
            assertEquals(3, tuples.getValue("started").getInt("count"))
            for ((code, terminal, count) in listOf(Triple("started", false, 3), Triple("request_failed", true, 2))) {
                assertEquals(canonical(obj("record_version" to 2, "app_version" to "2.7.12", "owner_kind" to "bound",
                    "login_epoch_kind" to "hash", "correlation_kind" to "keyed", "category" to "rating",
                    "stage" to "upload", "result_code" to code, "terminal" to terminal, "count" to count)),
                    canonical(tuples.getValue(code)))
            }
            for ((key, ownerKind, loginKind) in listOf(Triple(otherEpoch, "bound", "hash"), Triple(unboundEpoch, "unbound", "unbound"))) {
                val range = ranges(receipt, key).single()
                assertEquals(1L..2L, interval(range))
                assertTrue(range.getJSONArray("tuples").objects().all {
                    it.getString("owner_kind") == ownerKind && it.getString("login_epoch_kind") == loginKind &&
                        it.getString("correlation_kind") == "unbound"
                })
            }
            assertFalse(receipt.toString().contains(owner))
            assertFalse(receipt.toString().contains(login))
            assertFalse(receipt.toString().contains(overnight["wire_run_id"] as String))
            ack(s, batch, 10, 1, 7)
            assertEquals(canonical(receipt), canonical(receipts().single()))
        } finally { exportDir.deleteRecursively() }
    }

    @Test fun twoCapacityDeletionsCanReuseTheSameDayName() {
        val s = store(10)
        val run = begin(s)
        finish(s, run)
        val epoch = run["stream_epoch"] as String
        val receipts = receipts()
        assertEquals(listOf(1L..1L, 2L..2L), receipts.map { interval(ranges(it, epoch).single()) })
        assertEquals(1, receipts.map { it.getString("file_name") }.distinct().size)
        assertEquals(2, receipts.map { it.getString("sha256") }.distinct().size)
        assertTrue(receipts.all { it.getLong("byte_length") > 10 })
        assertFalse(appendFile().exists())
    }

    @Test fun oldRetentionGapIsNeverBackfilledEvenWhenNewGapMergesWithIt() {
        val s = store()
        val epoch = complete(s)["stream_epoch"] as String
        complete(s)
        // Old writers could have committed gaps while the original still existed.
        val st = state()
        st.getJSONObject("streams").getJSONObject(epoch).getJSONArray("gaps")
            .put(obj("from_seq" to 1, "to_seq" to 2, "reason" to "retention"))
        stateFile.writeText(st.toString())
        jump(14)
        s.metadata(owner)
        assertEquals(1L..4L, interval(stream(epoch).getJSONArray("gaps").getJSONObject(0)))
        assertEquals(3L..4L, interval(ranges(receipts().single(), epoch).single()))
    }

    @Test fun mixedLegacyFileIsValidatedAndCleanedWithoutAReceipt() {
        val s = store()
        val epoch = complete(s)["stream_epoch"] as String
        val file = appendFile()
        val lines = file.readLines()
        val legacy = JSONObject(lines.first()).apply {
            for (key in listOf("record_version", "execution_id", "start_seq", "start_stream_epoch",
                "correlation_kind", "correlation_run_id")) remove(key)
        }
        file.writeText("$legacy\n${lines.last()}\n")
        val mixed = file.readText()
        val prior = stateFile.readText()
        val corrupted = JSONObject(prior)
        corrupted.getJSONObject("streams").getJSONObject(epoch).getJSONArray("gaps")
            .put(obj("from_seq" to 0, "to_seq" to 1, "reason" to "retention"))
        stateFile.writeText(corrupted.toString())
        jump(14)
        assertThrows(IllegalArgumentException::class.java) { s.metadata(owner) }
        assertEquals(mixed, file.readText())
        assertFalse(state().has(receiptsKey))
        stateFile.writeText(prior)
        store().metadata(owner)
        assertFalse(file.exists())
        assertFalse(state().has(receiptsKey))
        assertEquals(1L..2L, interval(stream(epoch).getJSONArray("gaps").getJSONObject(0)))
    }

    @Test fun corruptCleanupCandidatesArePreservedInLiveAndRestartedWriter() {
        val corruptions: List<(ByteArray) -> ByteArray> = listOf(
            { it + "{}\n".toByteArray() },
            { it + it },
            { "{\"terminal\":false,".toByteArray() + it.copyOfRange(1, it.size) },
            { it + "\n".toByteArray() },
            { it + "{".toByteArray() },
            { it + byteArrayOf(0xc3.toByte(), 10) },
            { it.toString(Charsets.UTF_8).replaceFirst("\"terminal\":false", "\"unexpected\":0,\"terminal\":false").toByteArray() },
            { it.toString(Charsets.UTF_8).replaceFirst(state().getString("store_generation") + ":", uuid() + ":").toByteArray() },
        )
        for (change in corruptions) {
            root.deleteRecursively()
            jump(0)
            val s = store()
            complete(s)
            val file = appendFile()
            val corrupted = change(file.readBytes())
            file.writeBytes(corrupted)
            jump(14)
            for (writer in listOf(s, store())) {
                assertThrows(Exception::class.java) { writer.metadata(owner) }
                assertArrayEquals(corrupted, file.readBytes())
                assertFalse(state().has(receiptsKey))
                assertFalse(state().has(pendingKey))
            }
        }
    }

    @Test fun expiredTornPreparedAppendIsRepairedBeforeItsReceiptIsMade() {
        val s = store()
        complete(s)
        fault = { if (it == "append_half") throw IOException("torn append") }
        assertThrows(IOException::class.java) { begin(s) }
        val file = appendFile()
        val bytes = file.readBytes()
        val prepared = state().getJSONObject("pending_append").getJSONObject("record")
        val expected = bytes.copyOfRange(0, bytes.indexOfLast { it == 10.toByte() } + 1) +
            (prepared.toString() + "\n").toByteArray()
        fault = {}
        jump(14)
        s.metadata(owner)
        checkIdentity(receipts().single(), file, expected)
        assertFalse(file.exists())
    }

    @Test fun cleanupFailuresReplayExactlyOnceBeforeAppend() {
        for (restart in listOf(false, true)) for (phase in listOf("cleanup_read", "write_half", "rename", "commit_sync",
            "readback", "cleanup_before_unlink", "unlink_sync", "cleanup_after_unlink", "clear_marker")) {
            root.deleteRecursively()
            jump(0)
            val s = store()
            val epoch = complete(s)["stream_epoch"] as String
            val file = appendFile()
            val bytes = file.readBytes()
            jump(14)
            fault = { if (it == phase) throw IOException(phase) }
            val host = checkNotNull(NativeStorage.systemCallsForTest)
            NativeStorage.systemCallsForTest = object : StorageSystemCalls by host {
                override fun syncDirectory(directory: File) {
                    val marker = state().has(pendingKey)
                    if (marker && phase == if (file.exists()) "commit_sync" else "unlink_sync") throw IOException(phase)
                    host.syncDirectory(directory)
                }
            }
            try {
                NativeStorage.withIoFaultForTest({ point, path ->
                    if ((phase == point && point == "write_half" && path.name == "state.json.new") ||
                        (phase == point && point == "rename" && path == stateFile) ||
                        (phase == point && point == "readback" && path == stateFile && state().has(pendingKey)) ||
                        (phase == "clear_marker" && point == "write_half" && !file.exists())) {
                        throw IOException(if (phase == "write_half") "ENOSPC" else phase)
                    }
                }) { assertThrows("restart=$restart phase=$phase", IOException::class.java) { s.metadata(owner) } }
            } finally {
                fault = {}
                NativeStorage.systemCallsForTest = host
            }
            val committed = state().has(pendingKey)
            if (phase !in listOf("unlink_sync", "cleanup_after_unlink", "clear_marker")) {
                assertArrayEquals(phase, bytes, file.readBytes())
            }
            if (committed) jump(0) // retained again until replay finishes the prior deletion
            val retry = if (restart) store() else s
            val next = complete(retry)
            assertEquals(3L, next["start_seq"])
            assertEquals(1, receipts().size)
            val receipt = receipts().single()
            checkIdentity(receipt, file, bytes)
            assertEquals(1L..2L, interval(ranges(receipt, epoch).single()))
            assertFalse(state().has(pendingKey))
            assertTrue(appendFile().exists())
            if (committed) assertNotEquals(bytes.toList(), file.readBytes().toList())
        }
    }

    @Test fun backupWinsOverUncommittedCandidateAndCleanupRechecksOriginal() {
        val s = store()
        complete(s)
        val file = appendFile()
        val bytes = file.readBytes()
        val before = stateFile.readText()
        fault = { if (it == "cleanup_before_unlink") throw IOException(it) }
        jump(14)
        assertThrows(IOException::class.java) { s.metadata(owner) }
        val candidate = stateFile.readText()
        File(root, "state.json.bak").writeText(before)
        File(root, "state.json.new").writeText(candidate)
        fault = {}
        jump(0)
        store().metadata(owner)
        assertArrayEquals(bytes, file.readBytes())
        assertFalse(state().has(receiptsKey))
        jump(14)
        s.metadata(owner)
        checkIdentity(receipts().single(), file, bytes)
    }

    @Test fun restoredOriginalAfterFailedUnlinkSyncIsRecheckedAndDeleted() {
        val s = store()
        complete(s)
        val file = appendFile()
        val bytes = file.readBytes()
        jump(14)
        NativeStorage.withIoFaultForTest({ point, path ->
            if (point == "directory_sync" && path == root && !file.exists()) throw IOException("unlink fsync")
        }) { assertThrows(IOException::class.java) { s.metadata(owner) } }
        assertFalse(file.exists())
        assertTrue(state().has(pendingKey))
        file.writeBytes(bytes) // Model the pre-unlink directory entry surviving a crash.
        jump(0)
        NativeStorage.withIoFaultForTest({ point, path ->
            if (point == "directory_sync" && path == root && file.exists()) throw IOException("replay fsync")
        }) { assertThrows(IOException::class.java) { store().metadata(owner) } }
        assertArrayEquals(bytes, file.readBytes())
        store().metadata(owner)
        assertFalse(file.exists())
        assertFalse(state().has(pendingKey))
        checkIdentity(receipts().single(), file, bytes)
    }

    @Test fun pendingCleanupRefusesReplacementAndAbsentFileWithConflictingState() {
        val s = store()
        val epoch = complete(s)["stream_epoch"] as String
        val file = appendFile()
        val bytes = file.readBytes()
        jump(14)
        fault = { if (it == "cleanup_before_unlink") throw IOException(it) }
        assertThrows(IOException::class.java) { s.metadata(owner) }
        fault = {}
        val committed = stateFile.readText()
        // Valid rows, same length, same seq and identical aggregate facts.
        val replacement = bytes.toString(Charsets.UTF_8)
            .replaceFirst("\"duration_ms\":0", "\"duration_ms\":1").toByteArray()
        assertEquals(bytes.size, replacement.size)
        assertFalse(bytes.contentEquals(replacement))
        file.writeBytes(replacement)
        for (writer in listOf(s, store())) {
            assertThrows(IllegalArgumentException::class.java) { writer.metadata(owner) }
            assertArrayEquals(replacement, file.readBytes())
            assertEquals(committed, stateFile.readText())
        }
        assertTrue(file.delete())
        val changes: List<(JSONObject) -> Unit> = listOf(
            { it.remove(receiptsKey) },
            { it.getJSONObject("streams").getJSONObject(epoch).put("gaps", JSONArray()) },
            { it.getJSONObject("streams").getJSONObject(epoch).getJSONArray("gaps").getJSONObject(0)
                .put("reason", "oversize") },
        )
        for (change in changes) {
            val broken = JSONObject(committed).also(change).toString()
            stateFile.writeText(broken)
            for (writer in listOf(s, store())) {
                assertThrows(Exception::class.java) { writer.metadata(owner) }
                assertEquals(broken, stateFile.readText())
                assertFalse(file.exists())
            }
        }
        stateFile.writeText(committed)
        store().metadata(owner)
        assertFalse(state().has(pendingKey))
        assertEquals(1, receipts().size)
    }

    @Test fun receiptByteCapLeavesNewLossUnprovedAndStillDeletesTheFile() {
        val s = store()
        val epoch = complete(s)["stream_epoch"] as String
        jump(14)
        s.metadata(owner)
        val st = state()
        val history = st.getJSONArray(receiptsKey)
        val seed = history.getJSONObject(0).toString()
        var last = 2
        var serializedBytes = history.toString().toByteArray().size
        while (true) {
            val next = JSONObject(seed).put("sha256", digest(last.toString()))
            ranges(next, epoch).single().put("from_seq", last + 1).put("to_seq", last + 2)
            val nextSize = next.toString().toByteArray().size + 1
            if (serializedBytes + nextSize > WorkLogCleanupProvenance.MAX_BYTES) break
            history.put(next)
            serializedBytes += nextSize
            last += 2
        }
        val cursor = st.getJSONObject("streams").getJSONObject(epoch)
        cursor.put("ack_seq", last).put("last_seq", last).put("gaps", JSONArray())
        assertTrue(history.length() < WorkLogCleanupProvenance.MAX_RECEIPTS)
        assertTrue(serializedBytes > WorkLogCleanupProvenance.MAX_BYTES - 1024)
        val before = canonical(history)
        stateFile.writeText(st.toString())
        repeat(4) { complete(s, version = "2.7.${it + 1}") }
        val file = appendFile()
        jump(28)
        s.metadata(owner)
        assertFalse(file.exists())
        assertFalse(state().has(pendingKey))
        assertEquals(before, canonical(state().getJSONArray(receiptsKey)))
        assertEquals((last + 1).toLong()..(last + 8).toLong(), interval(stream(epoch).getJSONArray("gaps").getJSONObject(0)))
    }
}
