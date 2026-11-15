package com.fentanest.app_file_storage

/**
 * Proof that the caller actually holds the OS-level owner lock (optlink-4.1/4.5).
 *
 * The primitive never takes a caller-supplied owner string or boolean: only a
 * proof object built by the private factories below. `ownerId` is display
 * lineage, never authority. `exchangeToken`, when present, is validated
 * against the actual ownership registry by the caller of the primitive.
 */
interface PublishOwnerProof {
    /** Display lineage only. Never authority, never re-validated. */
    val ownerId: String
    /** Revalidates the LIVE hold right now (fd/inode/channel), throws on loss. */
    fun checkHeld()
    /** Optional held-exchange binding (registry-checked by the primitive). */
    val exchangeToken: String?
}

/**
 * The only product construction site for owner proofs.
 *
 * - [held] wraps an actually-held OS lock object ([HeldStateLock]); the check
 *   closure MUST revalidate the live hold on every call, never a cached bool.
 *   Only code that already holds such an object can build one — there is no
 *   string/bool path.
 * - [channel] is module-private: only [DatabaseBridge] (same module) builds
 *   channel proofs from the plugin channel identity. Dart never supplies it.
 */
object PublishOwnerProofs {
    fun held(
        ownerId: String,
        held: HeldStateLock,
        exchangeToken: String? = null,
    ): PublishOwnerProof = HeldOwnerProof(ownerId, held, exchangeToken)

    internal fun channel(
        ownerId: String,
        exchangeToken: String? = null,
        isAttached: () -> Boolean,
    ): PublishOwnerProof = ChannelOwnerProof(ownerId, exchangeToken, isAttached)

    private class HeldOwnerProof(
        override val ownerId: String,
        private val held: HeldStateLock,
        override val exchangeToken: String?,
    ) : PublishOwnerProof {
        override fun checkHeld() = held.check()
    }

    private class ChannelOwnerProof(
        override val ownerId: String,
        override val exchangeToken: String?,
        private val isAttached: () -> Boolean,
    ) : PublishOwnerProof {
        override fun checkHeld() = check(isAttached()) { "publish_owner_detached" }
    }
}
