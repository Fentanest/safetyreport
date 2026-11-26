package com.fentanest.community_attestation

import com.fentanest.app_file_storage.RecoveryReadStorage.Root

internal enum class D370AliasRole(val root: Root) {
    NO_BACKUP(Root.NO_BACKUP),
    FILES(Root.FILES),
    DATABASES(Root.DATABASES),
}

internal data class D370NativeInventory(
    val ordinary: NativeRecoveryAudit,
    val producerWorkLogs: NativeHistoryRead,
    val aliasWitnesses: Map<String, Set<D370AliasRole>>,
    val snapshotSha256: String = digest(""),
) {
    fun producerAudit() = ordinary.withSourceRead("native.shared_worklogs", producerWorkLogs)
}

internal data class D370AliasProjection(
    val original: NativeRecoveryAudit,
    val evaluation: NativeRecoveryAudit,
    val reads: Map<String, D370AliasSource>,
)

internal data class D370AliasSource(
    val currentRead: NativeHistoryRead,
    val roles: Set<D370AliasRole>,
)

/** Native admissibility of the historical source substitution. This carries
 * no session, owner, or write authority. */
internal fun qualifyD370AliasSources(
    pin: OriginAuditPin,
    current: D370NativeInventory,
): D370AliasProjection? {
    if (pin.format != 1L || pin.audit.json().text("catalogSha256") !in d370AliasCatalogs) return null
    pin.audit.intake()
    val original = pin.audit.json().getJSONObject("sources")
    val producer = current.producerAudit()
    producer.intake()
    val observed = producer.json().getJSONObject("sources")
    val failures = linkedMapOf<String, D370AliasSource>()
    var evaluation = pin.audit
    for (key in original.keys()) {
        val prior = original.text(key)
        val status = NativeHistoryRead.entries.single { it.wire == observed.text(key) }
        if (prior == "unreadable" || status !in setOf(NativeHistoryRead.ABSENT, NativeHistoryRead.PRESENT)) return null
        if (prior != "malformed") continue
        val allowedRoles = d370AliasRoles[key] ?: return null
        val confirmed = current.aliasWitnesses[key].orEmpty()
        if (confirmed.isEmpty() || !allowedRoles.containsAll(confirmed)) return null
        failures[key] = D370AliasSource(status, confirmed)
        evaluation = evaluation.withSourceRead(key, NativeHistoryRead.PRESENT)
    }
    if (failures.isEmpty()) return null
    return D370AliasProjection(pin.audit, evaluation, failures.toMap())
}

internal val d370AliasRoles = mapOf(
    "file.control_history" to setOf(D370AliasRole.NO_BACKUP),
    "native.issuance_probe" to setOf(D370AliasRole.FILES),
    "native.shared_work" to setOf(D370AliasRole.NO_BACKUP, D370AliasRole.DATABASES),
    "native.shared_worklogs" to setOf(D370AliasRole.NO_BACKUP),
)


// Release 233 used the first hash. Releases 239, 240 and 241 share the second.
// The source/APK provenance is pinned in d370-alias-origin-pins.json.
private val d370AliasCatalogs = setOf(
    "a99ffbeca96d79c4646faba87b6ac5990ce672daef2defd4a5ce2ab01b7067e1",
    "b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee",
)
