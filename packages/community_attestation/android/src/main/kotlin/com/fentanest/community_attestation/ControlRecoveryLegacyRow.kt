package com.fentanest.community_attestation

import org.json.JSONObject

/** CREATION-SCOPE §5.1 shared judgment. Single source for the D244 neutral rule.
 *  CampaignControlV2.status (live row), CampaignLedger upgrade (fingerprint
 *  writer) and the recovery probe/inventory (measured fingerprint only) all
 *  call these; no copied conditions. */
internal fun legacyRowFingerprintFor(control:JSONObject,businessCounts:Map<String,Long>):JSONObject {
    val v275Keys=setOf("schemaVersion","ledgerEpoch","nextSeq","barrierGeneration","evaluationReqSeq","evaluationDoneSeq","controlRetryCount","resetState","processEpoch","health","lastRecovery")
    val shape=if(control.keys().asSequence().toSet()-setOf("bootstrap","activeDriver","planner")==v275Keys)"v275_app_start_shape" else "other"
    val neverBound=!control.has("boundDbUuid")&&!control.has("bootstrapVerified")&&!control.has("resetTargetUuid")&&control.optString("resetState")=="Ready"&&control.optLong("barrierGeneration",-1)==0L
    return obj("fromSchema" to 1,"shape" to shape,"neverBoundAtFirstOpen" to neverBound,
        "businessRowsAtFirstOpen" to obj("intent" to (businessCounts["intent"] ?: 0L),"delivery" to (businessCounts["delivery"] ?: 0L),"unit_retry" to (businessCounts["unit_retry"] ?: 0L)))
}

/** Whether the probed row already carries the measured first-open fingerprint.
 * A schema-1 row without it still has its mint pending: the first
 * current-native open writes it in the same transaction as its upgrade. */
internal fun measuredFingerprintPresent(controlMetadata:String?):Boolean {
    return try {
        controlMetadata?.let {JSONObject(it).has("legacyRowFingerprint")}==true
    }catch(_:Exception){false}
}

/** D244 CREATION-SCOPE §5.1 observation: "v275_never_bound" only while the
 * immutable first-open fingerprint says an eligible never-bound row and no
 * binding/verification/target, recovery, activity or barrier stamp holds now.
 * D246 rows (incarnation only in community.db meta) are indistinguishable here;
 * the incarnation exclusion is OWNER intake's rule (§5.2), never a caller bool. */
internal fun legacyRowStatus(control:JSONObject):String? {
    val fp=control.optJSONObject("legacyRowFingerprint") ?: return null
    if(fp.optString("shape")!="v275_app_start_shape"||!fp.optBoolean("neverBoundAtFirstOpen"))return null
    val business=fp.optJSONObject("businessRowsAtFirstOpen") ?: return null
    if(business.optLong("intent",-1)!=0L||business.optLong("delivery",-1)!=0L||business.optLong("unit_retry",-1)!=0L)return null
    if(control.has("boundDbUuid")||control.has("bootstrapVerified")||control.has("resetTargetUuid"))return null
    if(control.optString("resetState")!="Ready"||control.optLong("barrierGeneration",-1)!=0L)return null
    if(control.has("recoveryCandidate"))return null
    if(control.has("bootstrap")||control.has("activeDriver")||control.has("planner"))return null
    return "v275_never_bound"
}
