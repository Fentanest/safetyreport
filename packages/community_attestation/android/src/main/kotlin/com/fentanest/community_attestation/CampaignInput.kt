package com.fentanest.community_attestation

import org.json.JSONObject
import java.util.UUID

/** G0 validation runs before singleton initialization / lock / SQLite / WM. */
internal fun validateControlInput(method:String,a:JSONObject) {
    if(method !in CampaignLedger.methods)throw ControlError("Unsupported")
    if(a.number("protocol")!=1L)invalid()
    val extras=when(method) {
        "status","processIncarnation","beginBootstrap" -> ""
        "bootstrapActualEnd" -> "capability"
        "bootstrapDbVerified" -> "capability dbUuid"
        "enterOrCoalesceDriver" -> "dbUuid"
        "reserveUnit" -> "dbUuid parentHandle unit covered"
        "enterUnit","heartbeat","revoke","end","acquirePlanner","releasePlanner" -> "handle"
        "beginWrite" -> "handle dbUuid"
        "enterWrite","abandonWrite","actualTxnEnd","enterProtected","closeProtected" -> "permitId"
        "acquireStop" -> "ownerId ttlMs"
        "renewStop" -> "barrierId ownerId generation ttlMs"
        "releaseStop","drain" -> "barrierId ownerId generation"
        "beginProtected" -> "barrierId ownerId generation dbUuid kind"
        "dbResetBegin","dbResetComplete" -> "permitId newDbUuid"
        "dbResetObserved" -> "handle observedDbUuid"
        "requestEvaluation" -> "dbUuid eventId"
        "publishPlan" -> "handle dbUuid semantic sampleNowMs constraints"
        "finishDriverWithPlan" -> "handle dbUuid semantic sampleNowMs constraints sampleRevision resourcesEnded"
        "finishDriverWithoutPlan" -> "handle resourcesEnded outcome"
        "repairPendingDeliveries" -> "limit"
        "recordUnitOutcome" -> "handle workIdentity outcomeId outcome nowMs"
        "unitRetry" -> "dbUuid unit workIdentity"
        else -> throw ControlError("Unsupported")
    }.split(" ").filter {it.isNotEmpty()}.toMutableSet()
    val required=extras.toMutableSet().apply {
        add("protocol")
        if(method !in setOf("status","processIncarnation","unitRetry"))add("requestId")
        if(method !in setOf("status","processIncarnation","beginBootstrap"))addAll(listOf("ledgerEpoch","processEpoch"))
    }
    val allowed=required.toMutableSet()
    if(method in setOf("publishPlan","finishDriverWithPlan")) {
        if(a.text("semantic")=="At") {required.add("absDueMs");allowed.add("absDueMs")}
        if(a.text("semantic") !in setOf("Ready","At","None"))invalid()
    }
    if(a.keys().asSequence().any {it !in allowed} || required.any {!a.has(it)})invalid()
    val numbers=setOf("protocol","ttlMs","generation","sampleNowMs","sampleRevision","absDueMs","limit","nowMs")
    val flags=setOf("covered","resourcesEnded")
    for(k in required)when(k) {
        in numbers -> {val n=a.number(k);if(n<0)invalid()}
        in flags -> a.flag(k)
        "constraints" -> {val c=a.optJSONObject(k) ?: invalid();if(c.length()!=1)invalid();c.flag("batteryNotLow")}
        else -> if(k=="observedDbUuid" && a.isNull(k)) Unit else a.text(k)
    }
    val uuids=setOf("requestId","ledgerEpoch","processEpoch","dbUuid","newDbUuid","observedDbUuid","capability","parentHandle","handle","permitId","barrierId","eventId","outcomeId")
    required.filter {it in uuids && !(it=="observedDbUuid" && a.isNull(it))}.forEach {if(runCatching {UUID.fromString(a.text(it)).toString()==a.text(it)}.getOrDefault(false).not())invalid()}
    if(a.has("ttlMs") && a.number("ttlMs") !in 1000..300000)invalid()
    if(a.has("limit") && a.number("limit") !in 1..20)invalid()
    if(a.has("generation") && a.number("generation")==0L)invalid()
    if(a.has("semantic") && a.text("semantic")=="At" && a.number("absDueMs")<=a.number("sampleNowMs"))invalid()
    if(a.has("unit") && a.text("unit") !in setOf("U-M2","U-N","U-R","U-C.recv","U-C.local","U-G"))invalid()
    if(a.has("kind") && a.text("kind") !in setOf("community_prepare","personal_destructive","db_reset"))invalid()
    if(method=="finishDriverWithoutPlan" && a.text("outcome") !in setOf("stopped","failed","yield"))invalid()
    if(method=="recordUnitOutcome" && a.text("outcome") !in setOf("Progress","Yield","NoProgress","WaitExternal","Blocked"))invalid()
}

internal fun validateCampaignTicket(t:JSONObject) {
    if(t.number("seq")<=0)invalid()
    for(k in listOf("ledgerEpoch","intentId","requestUuid")) {
        val s=t.text(k)
        if(runCatching {UUID.fromString(s).toString()==s}.getOrDefault(false).not())invalid()
    }
}
