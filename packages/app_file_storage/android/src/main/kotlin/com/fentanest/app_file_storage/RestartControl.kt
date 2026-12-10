package com.fentanest.app_file_storage

import android.content.Context

/* D274 "sharing restart" (design v4.2 §5.2 I0-2/I0-3): the OWNER-side names the native control owner
 * (community_attestation, R1) implements and installs. OWNER never reads the native control family itself:
 * it asks this port for the verdict, the control lineage names and the cold owner claim, and moves the bytes
 * with its own manifest ([TransferQuarantine], route `userRestart`). */

enum class RestartVerdict(val wire: String) {
    RESET_WITHOUT_WORKFLOW("reset_without_workflow"),
    UNBOUND_DAMAGE("unbound_damage"),
    DAMAGED_AFTER_RECOVERY("damaged_after_recovery"),
    CONTROL_ROW_UNREADABLE("control_row_unreadable"),
    NOT_ELIGIBLE("not_eligible"),
    UNREADABLE("unreadable"),
}

/**
 * One native verdict. The closed reason lists are I0-3; an out-of-contract combination is refused at
 * construction, so a port can never hand Dart a value outside the contract (the channel reports the
 * refusal as `unreadable/port_threw`, never as some other verdict).
 *
 * - [reason]: only for NOT_ELIGIBLE / UNREADABLE, from the matching closed list.
 * - [planPhase]: only (and always) for `not_eligible/recovery_in_progress`; an in-progress journal phase wire.
 * - [planBound]: (v4.3 F-4) the remaining plan journal's `continuity.bound` UUID, or null; only for
 *   `not_eligible/recovery_in_progress`.
 */
data class RestartEligibility(
    val verdict: RestartVerdict,
    val reason: String?,
    val planPhase: String?,
    val planBound: String?,
) {
    init {
        when (verdict) {
            RestartVerdict.NOT_ELIGIBLE -> require(reason in NOT_ELIGIBLE_REASONS) { "restart_reason" }
            RestartVerdict.UNREADABLE -> require(reason in UNREADABLE_REASONS) { "restart_reason" }
            else -> require(reason == null) { "restart_reason" }
        }
        val inProgress = verdict == RestartVerdict.NOT_ELIGIBLE && reason == "recovery_in_progress"
        require(if (inProgress) planPhase in IN_PROGRESS_PLAN_PHASES else planPhase == null) { "restart_plan_phase" }
        require(planBound == null || (inProgress && UUID_WIRE.matches(planBound))) { "restart_plan_bound" }
    }

    /** I0-4 `transferRestartEligibility` reply: exactly these four keys. */
    fun wire(): Map<String, Any?> = linkedMapOf(
        "verdict" to verdict.wire, "reason" to reason, "planPhase" to planPhase, "planBound" to planBound,
    )

    companion object {
        val NOT_ELIGIBLE_REASONS = setOf(
            "healthy", "recovery_in_progress", "archive_or_candidate_mismatch", "quarantine_unfinished",
            "unsupported_schema", "legacy_adoption_in_progress",
            // D274-R1-BLANKS-DECISION §A·§D, and §E (user decision D320)
            "recovery_pending", "archive_orphan", "control_family_lost",
        )
        val UNREADABLE_REASONS = setOf(
            "journal_unreadable", "probe_io_failed", "probe_changed_while_reading", "probe_unexpected",
            "lineage_unclassified", "port_missing", "port_threw",
            // D274-R1-BLANKS-DECISION §D
            "quarantine_manifest_invalid",
        )
        /** The journal phases of a plan that is still in progress, as the native journal writes them
         * (community_attestation `RecoveryJournalPhase` wires PLANNED..APPROVING; APPROVED is not in progress).
         * Design v4.2a 6c (corrected from the code wires). */
        val IN_PROGRESS_PLAN_PHASES = setOf("planned", "archived", "candidate", "awaiting_source", "awaiting_pending", "approving")

        private val UUID_WIRE = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

        fun unreadable(reason: String) = RestartEligibility(RestartVerdict.UNREADABLE, reason, null, null)
    }
}

interface RestartControlPort {
    /** Design §1.2.2 rules. Any exception is reported as `unreadable/port_threw`. */
    fun eligibility(context: Context): RestartEligibility

    /** Data-root relative paths of the native control lineage present now (design §2.2 control rows). An
     * unknown `campaign_control*` name throws: nothing is moved. */
    fun controlLineage(context: Context): List<String>

    /** Design §2.3 ③: take `campaign_owner.lock` as the control owner of this process. Refusal throws
     * [RestartClaimRefused]. */
    fun claimColdOwner(context: Context)

    fun <T> withSharedHistoryRead(
        context: Context, coldEngine: Any?, read: (SharedHistoryControlRead) -> T,
    ): T = read(SharedHistoryControlRead(RestartEligibility.unreadable("port_missing"), SharedHistoryCandidate.Unknown))

    fun sharedFamilyForRestart(): List<String> = throw IllegalStateException("restart_port_missing")
}

sealed interface SharedHistoryCandidate {
    data object NotApplicable : SharedHistoryCandidate
    data object Unknown : SharedHistoryCandidate
    data object Outstanding : SharedHistoryCandidate
    data class AbsentFamily(
        val kind: Kind, val lineage: List<String>, val nativeRef: String,
        val verifiedProbeFiles: Map<String, String> = emptyMap(),
    ) : SharedHistoryCandidate {
        enum class Kind(val wire: String) { NO_PLAN("no_plan"), PLANNED_NONE("planned_none") }
    }
    data class UnboundFreshFamily(
        val lineage: List<String>, val nativeRef: String,
    ) : SharedHistoryCandidate
}

data class SharedHistoryControlRead(
    val original: RestartEligibility,
    val candidate: SharedHistoryCandidate,
    val checkCommitLease: (() -> Unit)? = null,
)

class RestartClaimRefused(val reason: String) : RuntimeException(reason)

object RestartControl {
    @Volatile var port: RestartControlPort? = null

    /** `transferRestartEligibility`: never folds a missing port or a port failure into a verdict. */
    fun eligibility(context: Context): RestartEligibility {
        val installed = port ?: return RestartEligibility.unreadable("port_missing")
        return try {
            installed.eligibility(context)
        } catch (error: Exception) {
            // The cause kind stays visible for the device diagnosis (class only, no message: it may hold paths).
            android.util.Log.w("AppFileStorage", "restartEligibility port_threw error=${error.javaClass.name}")
            RestartEligibility.unreadable("port_threw")
        }
    }

    fun controlLineage(context: Context): List<String> =
        (port ?: throw IllegalStateException("restart_port_missing")).controlLineage(context)

    fun claimColdOwner(context: Context) =
        (port ?: throw IllegalStateException("restart_port_missing")).claimColdOwner(context)

    internal fun <T> withSharedHistoryRead(
        context: Context, coldEngine: Any? = null, read: (SharedHistoryControlRead) -> T,
    ): T = (port ?: throw IllegalStateException("restart_port_missing"))
        .withSharedHistoryRead(context, coldEngine, read)

    internal fun sharedFamilyForRestart(): List<String> =
        (port ?: throw IllegalStateException("restart_port_missing")).sharedFamilyForRestart()
}
