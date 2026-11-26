package com.fentanest.community_attestation

import org.json.JSONArray
import org.json.JSONObject

internal fun verifyD370HeldOriginal(plan: RecoveryPlan, probe: RecoveryProbeResult) {
    if (plan.phase != RecoveryJournalPhase.PLANNED ||
        plan.origin !in setOf(RecoveryOrigin.NONE, RecoveryOrigin.LEGACY_EXCEPTION) ||
        plan.candidateHash != null || plan.approvalNonce != null ||
        plan.legacyEvidence != null || plan.legacyProgram != null ||
        probe.inventory != plan.inventory || probe.continuity != plan.continuity ||
        (probe.priorRowsStatus != "absent" && !probe.d370IdleHistory)) throw ControlError("CompletionMismatch")
    when (probe.kind) {
        RecoveryProbeKind.HEALTHY -> {
            val continuity = probe.continuity ?: throw ControlError("CompletionMismatch")
            val row = probe.controlMetadata?.let(::JSONObject) ?: throw ControlError("CompletionMismatch")
            if (continuity.bound != null || probe.legacyRow != "v275_never_bound" ||
                !isD370NeverBoundControl(row) || row.has("bootstrap")) throw ControlError("CompletionMismatch")
        }
        RecoveryProbeKind.NEEDS_SOURCE -> {
            val allowedShapes = setOf("absent", "zero_bytes", "literal_catalog_tables_zero",
                "android_metadata_only_business_tables_zero", "supported_partial_schema_no_valid_control_row", "control_no_row")
            if (probe.continuity != null || probe.controlMetadata != null || probe.emptyShape !in allowedShapes ||
                probe.priorRowsStatus != "absent" ||
                (probe.emptyShape == "absent" && probe.inventory.any { it.present })) {
                throw ControlError("CompletionMismatch")
            }
        }
        else -> throw ControlError("CompletionMismatch")
    }
}

internal fun d370HeldAnchor(plan: RecoveryPlan) = D370LedgerAnchor.Held(
    plan.recoveryId, plan.candidateEpoch,
    digest(canonical(JSONArray(plan.inventory.map(RecoveryFamilyPart::json)))),
)

internal fun verifyD370FirstBind(app: android.content.Context, io: ControlRecoveryIo, epoch: String, dbUuid: String, engine: String,
    engineBinding: () -> Any?,
) {
    val sealed = D370AliasReceiptStore(io).load() ?: return
    SessionOperationFence.requireEngineHold(app.noBackupFilesDir, engine)
    val bridge = engineBinding() ?: throw ControlError("CompletionMismatch")
    val shared = com.fentanest.app_file_storage.RecoveryReadStorage(app)
        .sameOwnerDbIdentities(sealed.json().text("personalRole")).first
    requireD370Startup(app, bridge, sealed.installationId, shared, sealed)
    if (dbUuid != sealed.dbUuid) throw ControlError("CompletionMismatch")
    when (val anchor = sealed.anchor) {
        is D370LedgerAnchor.Live -> {
            val identity = com.fentanest.app_file_storage.RecoveryReadStorage(app).controlBaseIdentity()
                ?: throw ControlError("CompletionMismatch")
            if (epoch != anchor.ledgerEpoch || digest("d370-control:$identity") != anchor.controlIdentity) {
                throw ControlError("CompletionMismatch")
            }
        }
        is D370LedgerAnchor.Held -> {
            val retained = ControlRecoveryJournal(io).read() ?: throw ControlError("CompletionMismatch")
            val evidence = retained.legacyEvidence?.let(::JSONObject) ?: throw ControlError("CompletionMismatch")
            val program = retained.legacyProgram?.let(::JSONObject) ?: throw ControlError("CompletionMismatch")
            if (retained.phase != RecoveryJournalPhase.APPROVED || d370HeldAnchor(retained) != anchor ||
                evidence.text("kind") != D370_ALIAS_KIND || evidence.text("receiptDigest") != sealed.digest ||
                program.text("dbUuid") != dbUuid) throw ControlError("CompletionMismatch")
            val originalEpoch = retained.continuity?.ledgerEpoch
            if (originalEpoch != null && epoch != originalEpoch && epoch != retained.candidateEpoch) {
                throw ControlError("CompletionMismatch")
            }
        }
    }
    val pinBytes = io.readNativeRecoveryMetadata(ORIGIN_PIN) ?: throw ControlError("CompletionMismatch")
    val pin = OriginAuditPin.parse(ControlRecoveryJson.objectFrom(pinBytes))
    sealed.assertOriginal(pinBytes, pin)
    val slot = sealed.requireOwnerSlot(app, "ACTIVATED", pin)
    val activation = JSONObject(slot.getString("activation"))
    if (activation.keys().asSequence().toSet() != setOf("kind", "ledgerEpoch", "dbUuid", "creationOperationId") ||
        activation.text("kind") != "never_bound_ledger" || activation.text("ledgerEpoch") != epoch ||
        activation.text("dbUuid") != sealed.dbUuid || activation.text("creationOperationId") != sealed.operationId) {
        throw ControlError("CompletionMismatch")
    }
}
