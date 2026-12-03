package com.fentanest.community_attestation

import android.util.Xml
import com.fentanest.app_file_storage.RecoveryReadStorage
import org.json.JSONObject
import org.xmlpull.v1.XmlPullParser
import java.net.URI
import java.time.Instant

/** Read-only view of the retired debug producer's persisted Worker result and diagnostics ACKs. */
internal object LegacyAttestationProbe {
    const val workName = "community-attestation-spike"
    const val workerClass = "com.fentanest.community_attestation.AttestationSpikeWorker"
    private const val prefix = "attestation_spike."
    private const val prefs = "shared_prefs/attestation_spike.xml"
    private const val maxBytes = 131072
    private val slots = setOf("config.json", "outbox.json", "result.json", "token", "hash")
    private val code = Regex("[a-z0-9_-]{1,80}")
    private val phases = setOf("key", "sign", "nonce", "token", "session", "persist")
    private val beforeSession = setOf("key", "sign", "nonce", "token")
    private val hex = Regex("[a-f0-9]{64}")

    enum class State { IDLE, OUTSTANDING, UNKNOWN }

    data class Work(
        val id: String, val state: Int,
        val output: Map<String, Any?>,
    )

    data class Read(
        val state: State,
        val verifiedHistory: Boolean = false,
        // Private to native/OWNER. No original values enter the Flutter channel.
        val fileDigests: Map<String, String> = emptyMap(),
    )

    internal class Files private constructor(
        val slots: Map<String, ByteArray>,
        val workId: String?,
        val digests: Map<String, String>,
    ) {
        companion object {
            fun capture(source: RecoveryReadStorage): Files {
                val names = source.names(RecoveryReadStorage.Root.FILES).orEmpty().filter { it.startsWith(prefix) }
                val prefNames = source.names(RecoveryReadStorage.Root.DATA, "shared_prefs").orEmpty()
                    .filter { it.startsWith("attestation_spike.xml") }
                require(prefNames.all { it == "attestation_spike.xml" })
                val digests = linkedMapOf<String, String>()
                val originals = linkedMapOf<String, ByteArray>()
                for (name in names.sorted()) {
                    val slot = name.removePrefix(prefix)
                    require(slot in slots)
                    val bytes = checkNotNull(source.bytes(RecoveryReadStorage.Root.FILES, name, maxBytes))
                    require(bytes.isNotEmpty())
                    originals[slot] = bytes
                    digests["files/$name"] = digestBytes(bytes)
                }
                val prefBytes = source.bytes(RecoveryReadStorage.Root.DATA, prefs, 4096)
                if (prefBytes != null) digests[prefs] = digestBytes(prefBytes)
                require((prefBytes != null) == prefNames.isNotEmpty())
                return Files(originals, prefBytes?.let(::workId), digests)
            }

            private fun workId(bytes: ByteArray): String? {
                val parser = Xml.newPullParser()
                parser.setFeature(XmlPullParser.FEATURE_PROCESS_DOCDECL, false)
                parser.setInput(bytes.inputStream(), "UTF-8")
                require(parser.nextTag() == XmlPullParser.START_TAG && parser.name == "map" && parser.attributeCount == 0)
                var id: String? = null
                if (parser.nextTag() == XmlPullParser.START_TAG) {
                    require(parser.name == "string" && parser.attributeCount == 1 &&
                        parser.getAttributeValue(null, "name") == "work_id")
                    id = parser.nextText().also(::requireRecoveryUuid)
                    require(parser.nextTag() == XmlPullParser.END_TAG)
                }
                require(parser.eventType == XmlPullParser.END_TAG && parser.name == "map")
                require(parser.next() == XmlPullParser.END_DOCUMENT)
                return id
            }
        }
    }

    fun classify(files: Files, work: List<Work>): Read = try {
        classifyVerified(files, work)
    } catch (_: Exception) {
        Read(State.UNKNOWN)
    }

    private fun classifyVerified(files: Files, work: List<Work>): Read {
        val unknown = Read(State.UNKNOWN)
        val outstanding = Read(State.OUTSTANDING)
        require(work.size <= 64 && work.map { it.id }.toSet().size == work.size)
        val config = files.slots["config.json"]?.let { json(it) }
        config?.let(::validateConfig)
        val byAttempt = outbox(files.slots["outbox.json"]?.let { json(it) })
        val result = files.slots["result.json"]?.let { json(it) }
        if (result != null) validateResult(result)
        val token = files.slots["token"]
        val hash = files.slots["hash"]?.let { bytes ->
            require(bytes.size == 64)
            bytes.toString(Charsets.US_ASCII).also { require(hex.matches(it)) }
        }
        if (token != null) require(token.size in 1..65536 && token.all { it.toInt() in 33..126 })
        work.forEach { requireRecoveryUuid(it.id); require(it.state in 0..5) }

        // WorkManager's ENQUEUED, RUNNING and BLOCKED are pending regardless of a prior result file.
        if (work.any { it.state in setOf(0, 1, 4) }) return outstanding
        if (byAttempt.values.any { !it.finished }) return outstanding
        if ((token == null) != (hash == null)) return unknown
        if (work.isEmpty() && files.workId == null && byAttempt.isEmpty() && result == null && token == null) {
            return Read(State.IDLE, fileDigests = files.digests)
        }
        val latest = work.singleOrNull { it.id == files.workId } ?: return unknown
        for (job in work) {
            val output = job.output
            require(output.keys == setOf("result_code", "phase", "diagnostics_acked", "retryable"))
            require(output["retryable"] is Boolean && output["diagnostics_acked"] is Boolean)
            val resultCode = (output["result_code"] as? String)?.takeIf(code::matches) ?: return unknown
            if (job.state == 3) {
                // A known local stop before the first session send can finish its diagnostics.
                // Later phases and unknown remote errors have no ACK proof for the session itself.
                if (output["retryable"] == true) return outstanding
                if (config == null || output["phase"] !in beforeSession || resultCode == "session_accepted") return unknown
                require(byAttempt[job.id]?.accepted != true)
                if (output["diagnostics_acked"] != true && byAttempt[job.id]?.finished != true) return outstanding
                continue
            }
            require(job.state == 2 && output["retryable"] == false)
            when (output["result_code"]) {
                "key_verified_token_not_configured" -> require(output["phase"] == "sign" && output["diagnostics_acked"] == false)
                "headless_token_obtained" -> require(output["phase"] == "persist" && output["diagnostics_acked"] == false)
                "session_accepted" -> {
                    require(output["phase"] == "session")
                    require(byAttempt[job.id]?.accepted != false)
                    if (output["diagnostics_acked"] != true && byAttempt[job.id]?.finished != true) return outstanding
                }
                else -> return unknown
            }
        }
        when (latest.output["result_code"]) {
            "key_verified_token_not_configured" ->
                require(config == null && result == null && byAttempt.isEmpty() && token == null)
            "headless_token_obtained" ->
                require(config == null && result == null && byAttempt.isEmpty() && token != null &&
                    hash == digest("headless-spike:${latest.id}"))
            else -> {
                val completed = byAttempt[latest.id] ?: return unknown
                require(config != null && result != null && token == null)
                // A reattest retry changes the attempt ID. The old writer did not persist a WorkSpec→retry
                // mapping, so an unrelated result with the same output codes cannot certify that work.
                require(result.text("attempt_id") == latest.id && completed.owner == config.text("account_id") &&
                    completed.install == config.text("install_id"))
                val accepted = latest.state == 2
                require(result.flag("session_accepted") == accepted && result.flag("diagnostics_acked") &&
                    !result.flag("retryable") && (result.text("error_code") == "session_accepted") == accepted &&
                    result.text("result_code") == latest.output["result_code"] && result.text("phase") == latest.output["phase"])
                require(completed.accepted == accepted)
            }
        }
        return Read(State.IDLE, verifiedHistory = true, fileDigests = files.digests)
    }

    private fun json(bytes: ByteArray) = ControlRecoveryJson.objectFrom(bytes, maxBytes)
    private fun JSONObject.keysAre(vararg names: String) = require(keys().asSequence().toSet() == names.toSet())
    private fun JSONObject.uuid(key: String) = text(key).also(::requireRecoveryUuid)

    private fun validateConfig(value: JSONObject) {
        val fields = setOf("nonce_url", "session_url", "diagnostics_url", "account_id",
            "policy_version", "policy_sha256", "install_id", "jwt")
        require(value.keys().asSequence().toSet() == fields)
        value.uuid("account_id")
        value.uuid("install_id")
        require(value.text("jwt").isNotBlank() && value.text("policy_version").isNotBlank())
        require(hex.matches(value.text("policy_sha256")))
        for (key in fields.filter { it.endsWith("_url") }) {
            val uri = URI(value.text(key))
            require(uri.scheme == "http" && uri.host in setOf("127.0.0.1", "localhost", "[::1]") &&
                uri.userInfo == null && uri.rawQuery == null && uri.rawFragment == null)
        }
    }

    private fun validateResult(result: JSONObject) {
        result.keysAre("attempt_id", "phase", "result_code", "error_code", "session_accepted", "retryable", "diagnostics_acked")
        result.uuid("attempt_id")
        require(result.text("phase") in phases && code.matches(result.text("result_code")) && code.matches(result.text("error_code")))
        result.flag("session_accepted")
        result.flag("retryable")
        result.flag("diagnostics_acked")
    }

    private data class Batch(val owner: String, val install: String, val accepted: Boolean, val finished: Boolean)

    private fun outbox(value: JSONObject?): Map<String, Batch> {
        if (value == null) return emptyMap()
        value.keysAre("batches")
        val batches = value.getJSONArray("batches")
        require(batches.length() <= 16)
        val result = linkedMapOf<String, Batch>()
        for (index in 0 until batches.length()) {
            val batch = batches.getJSONObject(index)
            batch.keysAre("attempt_id", "owner_user_id", "health", "work_log", "health_acked", "work_log_acked")
            val id = batch.uuid("attempt_id")
            val owner = batch.uuid("owner_user_id")
            val health = batch.getJSONObject("health")
            val log = batch.getJSONObject("work_log")
            val install = health.uuid("install_id")
            require(listOf(health, log).all {
                it.number("contract_version") == 1L && it.uuid("owner_user_id") == owner && it.uuid("install_id") == install
            })
            health.uuid("report_id")
            log.uuid("batch_id")
            require(health.text("kind") == "health" && health.text("stage") == "attestation" &&
                health.uuid("attempt_id") == id && log.text("kind") == "work_log" &&
                log.uuid("stream_epoch") == id && log.number("expected_ack_seq") == 0L &&
                log.getJSONArray("gaps").length() == 0)
            val emitted = health.text("result_code")
            require(emitted in setOf("completed", "request_failed"))
            val accepted = emitted == "completed"
            val observed = health.text("observed_at_client")
            Instant.parse(observed)
            require(health.number("work_available_count") == 1L && health.text("last_work_at_client") == observed &&
                health.has("next_work_at_client") && health.isNull("next_work_at_client") &&
                health.text("app_standby_bucket") == "unknown" &&
                health.has("battery_restricted") && health.isNull("battery_restricted"))
            val info = health.getJSONObject("client_reported_device")
            info.keysAre("manufacturer", "model", "android_version", "sdk", "security_patch_date")
            for (key in setOf("manufacturer", "model", "android_version", "security_patch_date")) {
                if (!info.isNull(key)) info.text(key)
            }
            if (!info.isNull("sdk")) require(info.number("sdk") > 0)
            if (accepted) require(!health.has("attestation_error_code") && !health.has("provider_error_code"))
            val rows = log.getJSONArray("rows")
            require(rows.length() == 1)
            val row = rows.getJSONObject(0)
            require(row.number("seq") == 1L && row.uuid("run_id") == id &&
                row.text("category") == "attestation" && row.text("stage") == "attestation" &&
                row.text("result_code") == emitted)
            val appVersion = health.text("app_version")
            require(appVersion.isNotBlank() && row.text("app_version") == appVersion &&
                row.text("occurred_at_client") == observed && row.number("duration_ms") == 0L)
            val counts = row.getJSONObject("counts")
            counts.keysAre("attempted", "succeeded", "waiting")
            require(counts.number("attempted") == 1L &&
                counts.number("succeeded") == if (accepted) 1L else 0L)
            require(counts.number("waiting") == if (accepted) 0L else 1L)
            val healthAck = batch.flag("health_acked")
            val logAck = batch.flag("work_log_acked")
            require(healthAck || !logAck) // Writer only reaches work_log after durable health ACK.
            require(result.put(id, Batch(owner, install, accepted, healthAck && logAck)) == null)
        }
        return result
    }
}
