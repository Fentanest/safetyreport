package com.fentanest.community_attestation

import org.json.JSONArray
import org.json.JSONObject

/** Private state.json metadata. Neither receipt validation nor replay assigns a share verdict. */
internal object WorkLogCleanupProvenance {
    const val RECEIPTS = "cleanup_provenance"
    const val PENDING = "pending_cleanup"

    // The array grows by at most 256 KiB and 512 entries over the lifetime of a
    // generation. A candidate that cannot fit is left unproved, without evicting
    // history. The independent, fixed-size deletion marker still protects its unlink.
    const val MAX_BYTES = 256 * 1024
    const val MAX_RECEIPTS = 512
    private val dayFile = Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}[.]jsonl")
    private val hash = Regex("[0-9a-f]{64}")
    private val parentKeys = setOf("format_version", "install_id", "store_generation", "execution_high_water",
        "streams", "current", "active", "pending_append", RECEIPTS, PENDING)
    private val identityKeys = setOf("schema_version", "install_id", "store_generation", "file_name",
        "byte_length", "sha256")
    private val recordKeys = setOf("owner", "login_epoch", "install_id", "stream_epoch", "row", "terminal")
    private val v2Keys = recordKeys + setOf("record_version", "execution_id", "start_stream_epoch",
        "start_seq", "correlation_run_id", "correlation_kind")
    private val tupleKeys = setOf("record_version", "app_version", "owner_kind", "login_epoch_kind",
        "correlation_kind", "category", "stage", "result_code", "terminal")

    data class Row(val epoch: String, val seq: Long, val tuple: JSONObject?)

    private fun JSONArray.objects() = (0 until length()).map(::getJSONObject)
    private fun JSONObject.keysAre(expected: Set<String>) =
        require(keys().asSequence().toSet() == expected)

    private fun JSONObject.string(key: String): String =
        (get(key) as? String) ?: throw IllegalArgumentException("work_log_cleanup_string")

    fun readRows(codes: JSONObject, state: JSONObject, bytes: ByteArray): List<Row> {
        require(bytes.isEmpty() || bytes.last() == 10.toByte()) { "work_log_cleanup_partial_line" }
        val seen = mutableSetOf<Pair<String, Long>>()
        var start = 0
        return buildList {
            for (end in bytes.indices) {
                if (bytes[end] != 10.toByte()) continue
                require(end - start in 1..16384) { "work_log_cleanup_line_size" }
                val record = try {
                    ControlRecoveryJson.objectFrom(bytes.copyOfRange(start, end))
                } catch (error: java.nio.charset.CharacterCodingException) {
                    throw IllegalArgumentException("work_log_cleanup_utf8", error)
                }
                start = end + 1
                validateStoredWorkLogRecord(codes, state, record)
                val version = if (record.has("record_version")) workLogSequence(record, "record_version") else 1L
                record.keysAre(when {
                    version == 2L -> v2Keys
                    record.has("record_version") -> recordKeys + "record_version"
                    else -> recordKeys
                })
                val epoch = record.string("stream_epoch").also { require(workLogUuid.matches(it)) }
                val stream = state.getJSONObject("streams").getJSONObject(epoch)
                val row = record.getJSONObject("row")
                val seq = workLogSequence(row, "seq")
                require(seq in 1..workLogSequence(stream, "last_seq") && seen.add(epoch to seq))
                // V1 has no execution-generation binding. A mixed file remains
                // unproved as a whole, while all rows still undergo validation.
                val tuple = if (version == 1L) null else obj(
                    "record_version" to version,
                    "app_version" to row.string("app_version"),
                    "owner_kind" to if (record.string("owner") == "unbound") "unbound" else "bound",
                    "login_epoch_kind" to if (record.string("login_epoch") == "unbound") "unbound" else "hash",
                    "correlation_kind" to record.string("correlation_kind"),
                    "category" to row.string("category"),
                    "stage" to row.string("stage"),
                    "result_code" to row.string("result_code"),
                    "terminal" to record.get("terminal"),
                )
                add(Row(epoch, seq, tuple))
            }
        }
    }

    fun identity(state: JSONObject, name: String, bytes: ByteArray) = obj(
        "schema_version" to 1, "install_id" to state.get("install_id"),
        "store_generation" to state.get("store_generation"), "file_name" to name,
        "byte_length" to bytes.size, "sha256" to digestBytes(bytes),
    )

    fun newReceipt(state: JSONObject, identity: JSONObject, rows: List<Row>): Int? {
        val streams = state.getJSONObject("streams")
        val newlyLost = rows.groupBy { it.epoch }.values.flatMap { group ->
            val stream = streams.getJSONObject(group.first().epoch)
            val ack = workLogSequence(stream, "ack_seq")
            val gaps = workLogGaps(stream).iterator()
            var gap = if (gaps.hasNext()) gaps.next() else null
            group.sortedBy { it.seq }.filter { row ->
                while (gap?.let { it.last < row.seq } == true) {
                    gap = if (gaps.hasNext()) gaps.next() else null
                }
                row.seq > ack && gap?.contains(row.seq) != true
            }
        }
        if (newlyLost.isEmpty() || rows.any { it.tuple == null }) return null
        val receipts = state.optJSONArray(RECEIPTS) ?: JSONArray()
        if (receipts.length() >= MAX_RECEIPTS) return null
        val receipt = JSONObject(identity.toString()).put("streams", summarize(newlyLost))
        // Include the separator and array delimiters in the bound.
        val comma = if (receipts.length() == 0) 0 else 1
        if (receipts.toString().toByteArray().size + comma + receipt.toString().toByteArray().size > MAX_BYTES) return null
        val index = receipts.length()
        state.put(RECEIPTS, receipts.put(receipt))
        return index
    }

    private fun summarize(rows: List<Row>): JSONArray = JSONArray(rows.groupBy { it.epoch }.toSortedMap().map { (epoch, group) ->
        val ranges = JSONArray()
        val sorted = group.sortedBy { it.seq }
        var start = 0
        for (end in 1..sorted.size) {
            if (end < sorted.size && sorted[end].seq == sorted[end - 1].seq + 1) continue
            val tuples = sorted.subList(start, end).groupingBy { canonical(checkNotNull(it.tuple)) }.eachCount()
            ranges.put(obj("from_seq" to sorted[start].seq, "to_seq" to sorted[end - 1].seq,
                "count" to end - start, "tuples" to JSONArray(tuples.toSortedMap().map { (key, count) ->
                    JSONObject(key).put("count", count)
                })))
            start = end
        }
        obj("stream_epoch" to epoch, "ranges" to ranges)
    })

    fun markPending(state: JSONObject, identity: JSONObject, receiptIndex: Int?) {
        val receipt = receiptIndex?.let { state.getJSONArray(RECEIPTS).getJSONObject(it) }
        state.put(PENDING, JSONObject(identity.toString())
            .put("receipt_index", receiptIndex ?: JSONObject.NULL)
            .put("coverage_sha256", coverageDigest(state, receipt)))
    }

    private fun coverageDigest(state: JSONObject, receipt: JSONObject?): String =
        digest(canonical(obj("streams" to state.getJSONObject("streams"), "receipt" to receipt)))

    private fun pendingReceipt(state: JSONObject, pending: JSONObject): JSONObject? =
        if (pending.isNull("receipt_index")) null
        else {
            val receipts = state.getJSONArray(RECEIPTS)
            val index = workLogSequence(pending, "receipt_index")
            require(index == receipts.length().toLong() - 1)
            receipts.getJSONObject(index.toInt()).also { receipt ->
                require(identityKeys.all { canonical(receipt.get(it)) == canonical(pending.get(it)) })
            }
        }

    fun validateState(codes: JSONObject, state: JSONObject) {
        require(state.keys().asSequence().all { it in parentKeys })
        if (!state.has(RECEIPTS) && !state.has(PENDING)) return
        require(workLogSequence(state, "format_version") == 2L)
        require(workLogUuid.matches(state.string("install_id")) && workLogUuid.matches(state.string("store_generation")))
        val streams = state.getJSONObject("streams")
        val claimed = mutableMapOf<String, MutableList<LongRange>>()
        val coverage = mutableMapOf<String, List<LongRange>>()
        if (state.has(RECEIPTS)) {
            val receipts = state.getJSONArray(RECEIPTS)
            require(receipts.length() in 1..MAX_RECEIPTS && receipts.toString().toByteArray().size <= MAX_BYTES)
            val files = mutableSetOf<Pair<String, String>>()
            for (receipt in receipts.objects()) {
                receipt.keysAre(identityKeys + "streams")
                validateIdentity(state, receipt)
                require(files.add(receipt.string("file_name") to receipt.string("sha256")))
                val fileStreams = receipt.getJSONArray("streams").objects()
                require(fileStreams.isNotEmpty())
                val epochs = mutableSetOf<String>()
                var fileCount = 0L
                for (fileStream in fileStreams) {
                    fileStream.keysAre(setOf("stream_epoch", "ranges"))
                    val epoch = fileStream.string("stream_epoch")
                    require(workLogUuid.matches(epoch) && epochs.add(epoch))
                    val stream = streams.getJSONObject(epoch)
                    val owner = stream.string("owner")
                    require(owner == "unbound" || workLogUuid.matches(owner))
                    val ack = workLogSequence(stream, "ack_seq")
                    val retention = coverage.getOrPut(epoch) { retentionGaps(stream) }
                    val ranges = fileStream.getJSONArray("ranges").objects()
                    require(ranges.isNotEmpty())
                    var previous = -1L
                    for (range in ranges) {
                        range.keysAre(setOf("from_seq", "to_seq", "count", "tuples"))
                        val from = workLogSequence(range, "from_seq")
                        val to = workLogSequence(range, "to_seq")
                        require(from > previous + 1 && from <= to)
                        val count = workLogSequence(range, "count")
                        require(count == to - from + 1)
                        fileCount += count
                        // Even an empty JSON line needs more than one byte.
                        require(fileCount < workLogSequence(receipt, "byte_length"))
                        require(covered(retention, maxOf(from, ack + 1), to))
                        validateTuples(codes, range, count, owner)
                        claimed.getOrPut(epoch) { mutableListOf() }.add(from..to)
                        previous = to
                    }
                }
            }
        }
        for (ranges in claimed.values) {
            require(ranges.sortedBy { it.first }.zipWithNext().all { (a, b) -> a.last < b.first })
        }
        if (state.has(PENDING)) {
            val pending = state.getJSONObject(PENDING)
            pending.keysAre(identityKeys + setOf("receipt_index", "coverage_sha256"))
            validateIdentity(state, pending)
            val receipt = pendingReceipt(state, pending)
            require(!state.has("pending_append") && pending.string("coverage_sha256") == coverageDigest(state, receipt))
            for (epoch in streams.keys()) workLogGaps(streams.getJSONObject(epoch))
            if (receipt == null) {
                // A marker for an unproved file cannot silently detach a matching receipt.
                require(state.optJSONArray(RECEIPTS)?.objects()?.none { entry ->
                    identityKeys.all { canonical(entry.get(it)) == canonical(pending.get(it)) }
                } != false)
            }
        }
    }

    private fun validateIdentity(state: JSONObject, identity: JSONObject) {
        require(workLogSequence(identity, "schema_version") == 1L)
        require(identity.string("install_id") == state.string("install_id"))
        require(identity.string("store_generation") == state.string("store_generation"))
        require(dayFile.matches(identity.string("file_name")) && hash.matches(identity.string("sha256")))
        workLogSequence(identity, "byte_length")
    }

    private fun retentionGaps(stream: JSONObject): List<LongRange> =
        workLogGaps(stream).filterIndexed { index, _ ->
            stream.getJSONArray("gaps").getJSONObject(index).get("reason") == "retention"
        }

    private fun covered(gaps: List<LongRange>, from: Long, to: Long): Boolean {
        var next = from
        for (gap in gaps) {
            if (next > to || gap.first > next) break
            if (next <= gap.last) next = gap.last + 1
        }
        return next > to
    }

    private fun validateTuples(codes: JSONObject, range: JSONObject, count: Long, owner: String) {
        var total = 0L
        val seen = mutableSetOf<String>()
        for (tuple in range.getJSONArray("tuples").objects()) {
            tuple.keysAre(tupleKeys + "count")
            require(workLogSequence(tuple, "record_version") == 2L)
            val version = tuple.string("app_version")
            require(version.length <= 32 && workLogAppVersion.matches(version))
            require(tuple.string("owner_kind") == if (owner == "unbound") "unbound" else "bound")
            val login = tuple.string("login_epoch_kind")
            require(login in setOf("unbound", "hash"))
            val correlation = tuple.string("correlation_kind")
            require(correlation in setOf("unbound", "keyed", "legacy_unknown"))
            if (correlation == "keyed") require(owner != "unbound" && login == "hash")
            require(codes.getJSONObject("categories").has(tuple.string("category")))
            require(codes.getJSONObject("stages").has(tuple.string("stage")))
            require(codes.getJSONObject("result_codes").has(tuple.string("result_code")))
            require(tuple.get("terminal") is Boolean)
            require(seen.add(canonical(JSONObject(tuple.toString()).apply { remove("count") })))
            val tupleCount = workLogSequence(tuple, "count")
            require(tupleCount in 1..(count - total))
            total += tupleCount
        }
        require(total == count)
    }

    fun verifyPendingFile(codes: JSONObject, state: JSONObject, pending: JSONObject, bytes: ByteArray) {
        require(bytes.size.toLong() == workLogSequence(pending, "byte_length") &&
            digestBytes(bytes) == pending.string("sha256")) { "work_log_cleanup_file_changed" }
        val rows = readRows(codes, state, bytes)
        val streams = state.getJSONObject("streams")
        for ((epoch, group) in rows.groupBy { it.epoch }) {
            val stream = streams.getJSONObject(epoch)
            val ack = workLogSequence(stream, "ack_seq")
            val gaps = workLogGaps(stream)
            val batchRows = stream.optJSONObject("pending")?.getJSONArray("rows")?.objects().orEmpty()
                .map { workLogSequence(it, "seq") }.toSet()
            require(group.all { row ->
                row.seq !in batchRows && (row.seq <= ack || gaps.any { row.seq in it })
            })
        }
        pendingReceipt(state, pending)?.let { receipt ->
            require(rows.all { it.tuple != null })
            val ranges = receipt.getJSONArray("streams").objects().associate { stream ->
                val epoch = stream.string("stream_epoch")
                val ack = workLogSequence(streams.getJSONObject(epoch), "ack_seq")
                epoch to stream.getJSONArray("ranges").objects().map {
                    val from = workLogSequence(it, "from_seq")
                    require(from > ack)
                    from..workLogSequence(it, "to_seq")
                }
            }
            val proved = rows.filter { row -> ranges[row.epoch]?.any { row.seq in it } == true }
            require(canonical(summarize(proved)) == canonical(receipt.getJSONArray("streams")))
        }
    }
}
