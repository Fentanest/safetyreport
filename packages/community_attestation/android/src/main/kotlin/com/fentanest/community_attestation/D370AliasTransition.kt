package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.TransferQuarantine
import org.json.JSONArray
import org.json.JSONObject

/** Owned by the coordinator's serial entry point. A proposal has no durable
 * effect. The original caller and native locks must still match at seal. */
internal class D370AliasTransition(
    private val app: Context,
    private val io: ControlRecoveryIo,
) {
    private val receipts = D370AliasReceiptStore(io)
    private var proposal: Proposal? = null

    private data class Observation(
        val identity: String,
        val details: JSONObject,
        val projected: D370AliasProjection,
    )

    private data class Proposal(
        val session: NativeCompletionSession,
        val challenge: String,
        val observed: Observation,
    )

    fun propose(
        session: NativeCompletionSession,
        engine: Any,
        personalRole: String,
        anchor: D370LedgerAnchor,
        sealable: Boolean,
        current: () -> D370NativeInventory,
    ): JSONObject {
        val existing = receipts.load()
        if (existing != null) {
            revalidate(existing, session, engine, personalRole, anchor, current)
            return obj("kind" to D370_ALIAS_KIND, "sealed" to existing.json(), "receiptDigest" to existing.digest)
        }
        val observed = observe(session, engine, personalRole, anchor, current)
        val challenge = uuid()
        // Eligibility can be observed before the live bootstrap begins.
        // Only the proposal made by the bootstrap owner supplies a seal challenge.
        if (sealable) proposal = Proposal(session, challenge, observed)
        return obj(
            "kind" to D370_ALIAS_KIND,
            "challenge" to challenge,
            "originalNativeRead" to observed.projected.original.intake(),
            "evaluationNativeRead" to observed.projected.evaluation.intake(),
        )
    }

    fun seal(
        session: NativeCompletionSession,
        engine: Any,
        value: JSONObject,
        anchor: D370LedgerAnchor,
        current: () -> D370NativeInventory,
    ): JSONObject {
        val personalRole = value.text("personalRole")
        val input = value.getJSONObject("intake")
        val inputDigest = value.text("inputDigest")
        receipts.load()?.let { existing ->
            revalidate(existing, session, engine, personalRole, anchor, current)
            if (existing.json().text("inputDigest") != inputDigest ||
                canonical(input) != canonical(existing.json().getJSONObject("intake"))) mismatch()
            return obj("kind" to D370_ALIAS_KIND, "sealed" to existing.json(), "receiptDigest" to existing.digest)
        }
        val offer = proposal ?: mismatch()
        if (offer.session !== session || offer.challenge != value.text("challenge")) mismatch()
        val checked = observe(session, engine, personalRole, anchor, current)
        if (offer.observed.identity != checked.identity) mismatch()
        if (inputDigest != digest(canonical(input)) ||
            canonical(input.getJSONObject("transfer")) != canonical(checked.details.getJSONObject("transfer"))) mismatch()
        val priorUuid = checked.details.opt("originalDbUuid")
        if (priorUuid != input.getJSONObject("owner").opt("incarnation")) mismatch()
        val raw = JSONObject(checked.details.toString()).apply {
            remove("originalDbUuid")
            remove("transfer")
            put("kind", D370_ALIAS_KIND)
            put("format", 1)
            put("readerRevision", OriginAuditPin.READER_REVISION)
            put("operationId", input.text("operationId"))
            put("dbUuid", input.text("dbUuid"))
            put("ownerDigest", input.getJSONObject("owner").text("digest"))
            put("inputDigest", inputDigest)
            put("intake", input)
        }
        // All observations still share the same OWNER leases when the atomic
        // write runs. A durable write wins even when the response is lost.
        val receipt = receipts.seal(D370AliasReceipt.parse(raw))
        proposal = null
        return obj("kind" to D370_ALIAS_KIND, "sealed" to receipt.json(), "receiptDigest" to receipt.digest)
    }

    private fun leaseIdentity(
        session: NativeCompletionSession,
        engine: Any,
        personalRole: String,
        store: RecoveryReadStorage,
    ): String {
        if (session.kind != "engine" || session.detached || session.closing || session.scopeClosed) mismatch()
        val auth = SessionOperationFence.requireEngineHold(app.noBackupFilesDir, session.engineId)
        val (slot, exchange) = store.requireD370OwnerLeases(personalRole, engine)
        return digest("d370-locks:$auth:$slot:$exchange")
    }

    private fun installation(): String = (NativeInstallation.inspectExisting(app) as? NativeInstallation.InstallationRead.Present)?.id
        ?: mismatch()

    private fun observe(
        session: NativeCompletionSession,
        engine: Any,
        personalRole: String,
        anchor: D370LedgerAnchor,
        current: () -> D370NativeInventory,
    ): Observation {
        val store = RecoveryReadStorage(app)
        val lease = leaseIdentity(session, engine, personalRole, store)
        val pinBytes = io.readNativeRecoveryMetadata(ORIGIN_PIN) ?: mismatch()
        val pin = OriginAuditPin.parse(ControlRecoveryJson.objectFrom(pinBytes))
        if (pin.format != 1L) mismatch()
        val (logicalStore, slot) = store.sharedOwnerSlot()
        if (slot != null) mismatch()
        val install = installation()
        val (shared, personal) = store.sameOwnerDbIdentities(personalRole)
        val startup = requireD370Startup(app, engine, install, shared, pending = null)
        val inventory = current()
        val projection = qualifyD370AliasSources(pin, inventory) ?: mismatch()
        if (store.sameOwnerDbIdentities(personalRole) != (shared to personal) ||
            leaseIdentity(session, engine, personalRole, store) != lease ||
            io.readNativeRecoveryMetadata(ORIGIN_PIN)?.contentEquals(pinBytes) != true) mismatch()
        val sources = JSONObject().apply {
            for ((key, read) in projection.reads) put(key, obj(
                "currentRead" to read.currentRead.wire,
                "roles" to JSONArray(read.roles.map { it.name }.sorted()),
            ))
        }
        val payload = obj(
            "pinSha256" to digestBytes(pinBytes),
            "catalogSha256" to pin.audit.json().text("catalogSha256"),
            "originalNativeRead" to projection.original.intake(),
            "evaluationNativeRead" to projection.evaluation.intake(),
            "snapshotSha256" to inventory.snapshotSha256,
            "anchor" to anchor.json(),
            "sources" to sources,
            "installationId" to install,
            "logicalStore" to logicalStore,
            "sharedIdentity" to digest("d370-shared:$shared"),
            "personalIdentity" to digest("d370-personal:$personal"),
            "personalRole" to personalRole,
            "f6Digest" to startup.digest,
            "originalDbUuid" to startup.sourceDbUuid,
            "transfer" to startup.transfer,
        )
        return Observation(digest("$lease:${canonical(payload)}"), payload, projection)
    }

    private fun revalidate(
        receipt: D370AliasReceipt,
        session: NativeCompletionSession,
        engine: Any,
        personalRole: String,
        anchor: D370LedgerAnchor,
        current: () -> D370NativeInventory,
    ) {
        val value = receipt.json()
        if (receipt.anchor != anchor || value.text("personalRole") != personalRole ||
            receipt.installationId != installation()) mismatch()
        val pinBytes = io.readNativeRecoveryMetadata(ORIGIN_PIN) ?: mismatch()
        val pin = OriginAuditPin.parse(ControlRecoveryJson.objectFrom(pinBytes))
        receipt.assertOriginal(pinBytes, pin)
        val projection = qualifyD370AliasSources(pin, current()) ?: mismatch()
        if (projection.reads.keys != value.getJSONObject("sources").keys().asSequence().toSet()) mismatch()
        val store = RecoveryReadStorage(app)
        leaseIdentity(session, engine, personalRole, store)
        val (shared, personal) = store.sameOwnerDbIdentities(personalRole)
        if (digest("d370-shared:$shared") != value.text("sharedIdentity") ||
            digest("d370-personal:$personal") != value.text("personalIdentity")) mismatch()
        requireD370Startup(app, engine, receipt.installationId, shared, pending = receipt)
    }

    private fun mismatch(): Nothing = throw ControlError("CompletionMismatch")
}

internal data class D370Startup(val digest: String, val sourceDbUuid: String?, val transfer: JSONObject)

internal fun requireD370Startup(
    app: Context,
    engine: Any,
    installation: String,
    sharedIdentity: String,
    pending: D370AliasReceipt?,
): D370Startup {
    fun mismatch(): Nothing = throw ControlError("CompletionMismatch")
    val current = TransferQuarantine.startupObservation(engine) ?: mismatch()
    if (current.sharedDbIdentity != sharedIdentity || !TransferQuarantine.communityOpenAllowed(app)) mismatch()
    val wire = JSONObject(current.wire)
    val fileReads = wire.getJSONObject("sharedFiles")
    if (fileReads.keys().asSequence().toSet() != transferFamilyPaths ||
        fileReads.keys().asSequence().any { fileReads.getJSONObject(it).text("state") !in setOf("present", "absent") }) mismatch()
    val decisive = wire.getJSONObject("decisive")
    if (decisive.keys().asSequence().any { decisive.text(it) !in setOf("absent", "present") } ||
        listOf("nativeControlFamily", "attestationSequence", "nativeWorkState").none { decisive.text(it) == "present" } ||
        wire.text("ledger") != "neverBound") mismatch()
    val creation = wire.getJSONObject("creationReceipt")
    if (creation.text("state") != "present") mismatch()
    val rows = creation.getJSONArray("rows")
    if (rows.length() != 0) {
        if (rows.length() != 1 || pending == null) mismatch()
        val row = rows.getJSONObject(0)
        if (row.text("t") != "text") mismatch()
        val receipt = JSONObject(row.getString("v"))
        if (receipt.number("v") != 2L ||
            receipt.text("installationId") != installation ||
            receipt.text("creationOperationId") != pending.operationId ||
            receipt.text("dbUuid") != pending.dbUuid) mismatch()
    }
    val incarnation = wire.getJSONObject("sharedDbIncarnation")
    val db = when (incarnation.text("state")) {
        "absent" -> null
        "present" -> incarnation.text("value").also(::requireRecoveryUuid)
        else -> mismatch()
    }
    val originalD = pending?.json()?.getJSONObject("intake")?.getJSONObject("owner")
        ?.let { if (it.isNull("incarnation")) null else it.text("incarnation") }
    if (pending != null && db != originalD && db != pending.dbUuid) mismatch()
    val quarantine = when (wire.getJSONObject("quarantine").text("state")) {
        "none" -> obj("kind" to "none")
        "complete" -> {
            val manifests = TransferQuarantine.manifestIncarnationWires(app)
            if (manifests.length() == 0) mismatch()
            val ids = (0 until manifests.length()).mapNotNull { i ->
                val manifest = manifests.getJSONObject(i)
                when (manifest.text("state")) {
                    "absent" -> null
                    "present" -> manifest.text("value").also(::requireRecoveryUuid)
                    else -> mismatch()
                }
            }.toSortedSet()
            if (db in ids || (pending != null && pending.dbUuid in ids)) mismatch()
            obj("kind" to "complete", "incarnationsRead" to if (ids.isEmpty()) "absent" else "present",
                "incarnations" to JSONArray(ids.toList()))
        }
        else -> mismatch()
    }
    val transfer = obj("judgment" to "notTransferred", "quarantine" to quarantine)
    return D370Startup(digest(canonical(wire)), db, transfer)
}
