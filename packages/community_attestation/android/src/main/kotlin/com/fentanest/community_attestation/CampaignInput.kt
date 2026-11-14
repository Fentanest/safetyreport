package com.fentanest.community_attestation

/** Exact old-channel rejection before native initialization; no v1 mutation decoder remains. */
internal fun rejectLegacyControlV1():Nothing=throw ControlError("Unsupported")
