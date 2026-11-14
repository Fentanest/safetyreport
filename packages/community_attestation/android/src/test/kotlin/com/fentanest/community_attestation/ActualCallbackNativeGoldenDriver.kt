package com.fentanest.community_attestation

import android.os.Looper
import org.json.JSONObject
import org.robolectric.Shadows.shadowOf
import java.util.concurrent.TimeUnit

/** Shared case60 adapter: actual production channel callbacks/SQLite, observation only. */
internal class ActualCallbackNativeGoldenDriver {
    fun act(action:String,args:JSONObject):JSONObject=when(action) {
        "native_hold_related_accepted_control_effect"->InternalStopActualCallbackTest.World().use {w ->
            require(args.length()==0);w.initialize();val status=w.mb.invoke("status",obj("protocol" to 2))
            val issue=obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to status.text("processEpoch"),"rootId" to status.text("rootId"),
                "producer" to "dartRoot","producerCapability" to status.text("producerCapability"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number("work"),"intentNonce" to uuid(),"consumerOwner" to uuid(),"lane" to "work")
            val held=w.mb.start("issueIntentTicket",issue);w.idleSerial(w.cb);check(held.isEmpty() && w.b.callbacksInFlight==1)
            val before=w.ledger.v2Read("control","1")!!.number("barrierGeneration");w.resetAndEnd()
            val allocated=w.ledger.v2Read("control","1")!!.number("barrierGeneration")-before
            val retained=w.ledger.v2Count("barrier");check(allocated==1L)
            shadowOf(Looper.getMainLooper()).idle();check(held.poll(10,TimeUnit.SECONDS)!=null);w.idleSerial(w.cb)
            check(w.ledger.v2Count("barrier")==0L)
            obj("internalReleaseCount" to allocated-retained)
        }
        "native_status_name_does_not_prove_readonly"->{
            require(args.keys().asSequence().toSet()==setOf("mayAffect"));val modes=args.getJSONArray("mayAffect");var excluded=0
            require((0 until modes.length()).map {modes.getString(it)}.toSet()==setOf("expire","bootstrap","attachment"))
            for(index in 0 until modes.length())InternalStopActualCallbackTest.World().use {w ->
                when(modes.getString(index)) {
                    "expire"->{w.initialize();w.native("acquireStop","ownerId" to "original","ttlMs" to 1000L);w.now+=2000}
                    "bootstrap"->{w.ma.invoke("status",obj("protocol" to 2));w.native("beginBootstrap");check(w.ledger.v2Read("control","1")!!.has("bootstrap"))}
                    "attachment"->w.initialize(false)
                }
                val held=w.mb.start("status",obj("protocol" to 2));w.idleSerial(w.cb);check(held.isEmpty() && w.b.callbacksInFlight==1)
                if(!w.ledger.v2.hasUncertainNativeControl())excluded+=w.b.callbacksInFlight
            }
            obj("unknownAffectedCallbackExclusionCount" to excluded)
        }
        "native_hold_unrelated_readonly_reply_after_related_end"->InternalStopActualCallbackTest.World().use {w ->
            require(args.length()==0);w.initialize();val held=w.mb.start("status",obj("protocol" to 2));w.idleSerial(w.cb)
            check(held.isEmpty() && w.b.callbacksInFlight==1)
            val before=w.ledger.v2Read("control","1")!!.number("barrierGeneration");w.resetAndEnd()
            check(w.ledger.v2Read("control","1")!!.number("barrierGeneration")==before+1)
            check(w.ledger.v2Read("control","1")!!.text("resetState")=="InProgress")
            obj("unrelatedReadonlyPermanentPinCount" to w.ledger.v2Count("barrier"))
        }
        "native_verify_production_callback_and_test_facade_separation"->{
            require(args.length()==0)
            val methods=CampaignControlV2::class.java.declaredMethods.count {it.name.startsWith("nativeRequest") || it.name.startsWith("beginNativeEffect") || it.name.startsWith("endNativeEffect")}+
                CampaignAttachment::class.java.declaredMethods.count {it.name.contains("NativePending") || it.name.contains("NativeEffects") || it.name.contains("NativeLocks")}
            obj("hostSyntheticEffectUsedAsDartJoinCount" to methods)
        }
        else->throw ControlError("Unsupported")
    }
}
