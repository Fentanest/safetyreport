package com.fentanest.community_attestation

/** Exact old-channel rejection before native initialization; no v1 mutation decoder remains. */
internal fun rejectLegacyControlV1():Nothing=throw ControlError("Unsupported")

internal fun isRetiredControlTask(task:String)=task in setOf("community-campaign-wake","campaign-control-recovery-v2","campaign-control-drain-v2")
