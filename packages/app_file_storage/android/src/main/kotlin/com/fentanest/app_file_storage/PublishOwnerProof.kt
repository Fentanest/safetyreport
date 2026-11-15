package com.fentanest.app_file_storage

import android.content.Context
import java.io.File

/**
 * Fixed publication namespace roots (optlink-4.5/4.7, 4.3 inventory).
 * Personal creations live directly under the app database directory;
 * control publications live directly under noBackupFilesDir.
 * Anything else is unknown scope and refused.
 */
internal object PublishNamespaces {
    fun personalRoot(context: Context): File =
        context.applicationContext.getDatabasePath("placeholder").parentFile!!

    fun controlRoot(context: Context): File =
        context.applicationContext.noBackupFilesDir
}

/**
 * Native private publication authorization, projected ONLY from the actually
 * held RecoveryPlan (never caller strings, never JSON). Field names match the
 * consumer contract exactly.
 */
interface ControlPublishAuthorization {
    val programRef: PublishProgramRef
    val operationId: String
    val publicationEpoch: Long
    val stageSha256: String
}

/**
 * Proof that the caller actually holds the OS-level owner lock (optlink-4.1/4.5).
 * The interface is sealed: only this module's private factories can produce
 * implementations, so no outside module can forge a proof and no public
 * no-op/bool/string path creates authority. `ownerId` is display lineage only.
 */
sealed interface PublishOwnerProof {
    /** Display lineage only. Never authority, never re-validated. */
    val ownerId: String

    /** Revalidates the live hold right now (fd/inode/channel), throws on loss. */
    fun checkHeld()

    /** Optional held-exchange token, validated against the actual ownership
     * registry by the primitive. Absent for first-creation (no family lease
     * exists yet). */
    val exchangeToken: String?
}

/**
 * A control publication proof: binds the actually-held owner lock and the
 * immutable plan-projected authorization. The primitive matches the entry
 * against this binding on fresh AND re-entry paths.
 *
 * Sealed like its parent: another module cannot implement this interface to
 * forge a control proof (5회차 P2-1이 상위 봉인만으로 막지 못한 우회).
 */
sealed interface ControlOwnerProof : PublishOwnerProof {
    val authorization: ControlPublishAuthorization
}

/**
 * A personal original-creator proof: binds the claimed fixed target and the
 * creation operation minted at genesis. The primitive matches the claim, the
 * entry and the no-backup creation-scope record file (ground truth) against
 * each other on fresh AND re-entry paths. Engine liveness alone (checkHeld)
 * never authorizes a publication — see the P1-pending marker below.
 *
 * Sealed like its parent: another module cannot implement this interface to
 * forge a personal proof (5회차 P2-1이 상위 봉인만으로 막지 못한 우회).
 */
sealed interface PersonalOwnerProof : PublishOwnerProof {
    val boundTarget: File
    val creationOp: String?
}

/**
 * The only construction site for owner proofs. Every factory wraps an
 * actually-held OS lock object or the live engine registry entry; the check
 * MUST revalidate on every call, never a cached bool.
 */
object PublishOwnerProofs {
    /**
     * Control publication. The coordinator passes its ACTUAL held owner lock
     * (verified here to be the campaign owner lock) plus the immutable
     * authorization projected from its actually held RecoveryPlan.
     * A different checkId, epoch, hash or missing binding refuses before any
     * mutation. There is no JSON/string path to this proof.
     */
    fun forControl(
        context: Context,
        held: HeldStateLock,
        authorization: ControlPublishAuthorization,
    ): ControlOwnerProof {
        held.checkPath(
            File(
                context.applicationContext.noBackupFilesDir,
                "campaign_owner.lock",
            ),
        )
        return ControlProof("control", held, null, authorization)
    }

    /**
     * Personal original-creator publication (community creation). Binds the
     * claimed fixed target and the creationOperationId minted at genesis.
     * Scope is enforced by the primitive against its fixed roots (testable);
     * this factory only binds the claim, never authorizes.
     *
     * P1-pending (optlink-4.9 CREATION-SCOPE): the liveness check below is the
     * engine registry only, NOT storage rundown/ownership proof. The 4.9
     * creator-registration + receipt-lineage binding lands in the primitive's
     * record check; until then this factory is usable but the proof is
     * explicitly partial (see the marker inside). Engine survival alone is
     * never presented as ownership.
     */
    fun forOriginalCreator(
        context: Context,
        owner: String,
        target: File,
        creationOp: String?,
    ): PersonalOwnerProof = PersonalProof(owner, target, creationOp)

    private class ControlProof(
        override val ownerId: String,
        private val held: HeldStateLock,
        override val exchangeToken: String?,
        override val authorization: ControlPublishAuthorization,
    ) : ControlOwnerProof {
        override fun checkHeld() = held.check()
    }

    private class PersonalProof(
        override val ownerId: String,
        override val boundTarget: File,
        override val creationOp: String?,
    ) : PersonalOwnerProof {
        override val exchangeToken: String? = null
        override fun checkHeld() {
            // P1-pending (optlink-4.9 CREATION-SCOPE): engine-registry
            // liveness only, NOT storage rundown/ownership proof.
            check(DatabaseBridge.isAttached(ownerId)) { "publish_owner_detached" }
        }
    }
}

/**
 * Test-only owner proof: records every [checkHeld] call. Product paths never
 * use it. It lives here (rather than in tests) because a sealed hierarchy
 * cannot be extended from the test source set; the seal stays closed to every
 * other module ([internal] is invisible outside this module).
 */
internal class RecordingOwnerProofForTest(
    override val ownerId: String = "recording",
    val events: MutableList<String>,
    var live: Boolean = true,
) : PublishOwnerProof {
    override val exchangeToken: String? = null
    override fun checkHeld() {
        events.add("check")
        check(live) { "owner lost" }
    }
}
