package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/** optlink-3 native barrier procedures. Inputs are actions/variants, never expected projections. */
internal class BarrierNativeGoldenDriver:AutoCloseable {
    private class World:AutoCloseable {
        var now=1000000L
        val file=File.createTempFile("barrier-native-",".db")
        val db=SQLiteDatabase.openOrCreateDatabase(file,null)
        val ledger=CampaignLedger(db,uuid(),{now},{now})
        val a=ledger.v2.attach(uuid());val database=uuid()
        var parent:String?=null;var permit:String?=null
        var b:CampaignAttachment?=null;var stop:JSONObject?=null
        var effect:CampaignControlV2.NativeEffect?=null
        var pendingRelease:JSONObject?=null
        var reservedEnded=false;var wasReserved=false
        init {val boot=call("beginBootstrap");call("bootstrapDbVerified","capability" to boot.text("capability"),"dbUuid" to database)}
        fun call(method:String,vararg fields:Pair<String,Any?>)=native(a,method,obj(*fields))
        fun native(owner:CampaignAttachment,method:String,payload:JSONObject)=ledger.v2.nativeRequest(owner,method,payload)
        fun row(table:String,id:String)=ledger.v2Read(table,id)
        fun rows(table:String)=db.rawQuery("SELECT body FROM $table",null).use {c ->buildList {while(c.moveToNext())add(JSONObject(c.getString(0)))}}
        fun count(table:String)=ledger.v2Count(table)
        fun control()=row("control","1")!!
        fun state(state:String) {
            parent=call("enterOrCoalesceDriver","dbUuid" to database).text("handle")
            if(state!="Reserved")call("enterUnit","handle" to parent)
            if(state=="Revoking") {permit=call("beginWrite","handle" to parent,"dbUuid" to database).text("permitId");call("enterWrite","permitId" to permit)}
            if(state in setOf("Fenced","Revoking")) {b=ledger.v2.attach(uuid());stop=native(b!!,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L))}
            check(row("participant",parent!!)!!.text("state")==state)
        }
        fun prepare(owner:CampaignAttachment,method:String,payload:JSONObject,consumer:String?=null,producer:String="nativeDispatcher"):JSONObject {
            val s=ledger.v2.call(owner,"status",obj("protocol" to 2),producer);val lane=controlV2Lane(method)
            val original=consumer ?: ledger.v2Transaction {ledger.nativeConsumer(owner,payload)} ?: uuid()
            val ticket=ledger.v2.call(owner,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to owner.rootId,
                "producer" to producer,"producerCapability" to owner.capabilities.getValue(producer),"intentOrdinal" to s.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to original,"lane" to lane),producer).getJSONObject("ticket")
            return ledger.v2.call(owner,"stageRequest",obj("ticket" to ticket,"expectedNext" to s.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to obj("businessMethod" to method,"payload" to payload)),producer).getJSONObject("handle")
        }
        fun raw(owner:CampaignAttachment,method:String,h:JSONObject,producer:String="nativeDispatcher")=ledger.v2.call(owner,method,obj("handle" to h),producer)
        fun ack(owner:CampaignAttachment,h:JSONObject,producer:String="nativeDispatcher") {
            ledger.v2.call(owner,"consumeRequest",obj("handle" to h,"consumption" to "cleanup_confirmed"),producer);raw(owner,"ackRequest",h,producer)
        }
        fun releaseB() {val owner=b;val value=stop;if(owner!=null && value!=null)native(owner,"releaseStop",obj("barrierId" to value.text("barrierId"),"ownerId" to "B","generation" to value.number("generation")))}
        fun finish(owner:CampaignAttachment=a):JSONObject {
            val session=owner.completionSession
            val binding=session.currentBinding() ?: throw AssertionError("missing actual binding")
            return session.finishOwnedScope(JSONObject(binding.toString()).put("protocol",2).put("producer","dartRoot").put("sessionId",session.sessionId).put("completionId",uuid()).put("ownerRevision",1L))
        }
        fun endParent() {
            permit?.let {call("actualTxnEnd","permitId" to it);permit=null}
            parent?.let {if(row("participant",it)!=null)call("end","handle" to it)}
        }
        fun deniedNormal():JSONObject {
            var reserved=0L;var entered=0L;var written=0L;var protected=0L
            val probeOwner=ledger.v2.attach(uuid())
            fun attempt(owner:CampaignAttachment,method:String,payload:JSONObject):JSONObject? {
                return try {native(owner,method,payload)}catch(e:ControlError){if(e.code!="StorageWait")throw e;null}
            }
            val reservation=attempt(probeOwner,"enterOrCoalesceDriver",obj("dbUuid" to database));if(reservation?.optString("code")=="Reserved")reserved++
            // A rejected native helper owns an unresolved intent. Never replace it with
            // another command. Independent denial probes need independent attachments;
            // if a mutant grants the reservation, its whole admission uses that real owner.
            fun following(method:String,payload:JSONObject)=attempt(if(reserved>0L)probeOwner else ledger.v2.attach(uuid()),method,payload)
            val probeHandle=reservation?.optString("handle")?.takeIf {it.isNotEmpty()} ?: parent ?: uuid()
            if(following("enterUnit",obj("handle" to probeHandle))?.optBoolean("grant")==true)entered++
            val write=following("beginWrite",obj("handle" to probeHandle,"dbUuid" to database))
            if(write?.has("permitId")==true)written++
            val probePermit=write?.optString("permitId")?.takeIf {it.isNotEmpty()} ?: permit ?: uuid()
            if(following("enterWrite",obj("permitId" to probePermit))?.optBoolean("grant")==true)written++
            val owner=ledger.v2.attach(uuid());val stop=native(owner,"acquireStop",obj("ownerId" to "normal-probe","ttlMs" to 30000L))
            if(stop.text("code")=="Held") {
                try {val p=native(owner,"beginProtected",obj("barrierId" to stop.text("barrierId"),"ownerId" to "normal-probe","generation" to stop.number("generation"),"dbUuid" to database,"kind" to "community_prepare"));if(p.has("permitId"))protected++}
                catch(e:ControlError){if(e.code!="StorageWait")throw e}
            }
            return obj("normalReserveGrantCount" to reserved,"normalEnterGrantCount" to entered,"normalWriteGrantCount" to written,"nonResetProtectedGrantCount" to protected,
                "boundDbUuidPreserved" to (control().text("boundDbUuid")==database),"resetState" to control().text("resetState"))
        }
        override fun close(){db.close();file.delete()}
    }
    private val worlds=mutableListOf<World>()
    private val saved=mutableMapOf<String,Any>()
    private fun world()=World().also {worlds.add(it)}
    private fun common(values:List<JSONObject>):JSONObject {
        check(values.isNotEmpty());val first=values.first()
        check(values.all {canonical(it)==canonical(first)}) {"native variants produced different actual projections: ${values.map(::canonical)}"}
        return first
    }
    private fun originalA(f:World):JSONObject {
        val a=f.call("acquireStop","ownerId" to "A","ttlMs" to 1000L);f.now+=2000
        f.b=f.ledger.v2.attach(uuid());f.stop=f.native(f.b!!,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L));return a
    }
    fun act(action:String,args:JSONObject):JSONObject=when(action) {
        "barrier_A_bootstrap_enter_observe_end_ack"->{
            for(elapsedIndex in 0 until args.getJSONArray("elapsedVariantsMs").length())for(ownerIndex in 0 until args.getJSONArray("replacementOwnerVariants").length()) {
                val f=world();f.state("Running");f.effect=f.ledger.v2.beginNativeEffect(f.a)
                f.call("dbResetObserved","handle" to f.parent,"observedDbUuid" to null)
                f.call("finishDriverWithoutPlan","handle" to f.parent,"resourcesEnded" to true,"outcome" to "stopped")
                f.now+=args.getJSONArray("elapsedVariantsMs").getLong(elapsedIndex)
                if(args.getJSONArray("replacementOwnerVariants").getBoolean(ownerIndex)) {
                    f.b=f.ledger.v2.attach(uuid());val attempt=f.native(f.b!!,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L));if(attempt.text("code")=="Held")f.stop=attempt
                }
            }
            common(worlds.map {f ->obj("boundDbUuidPreserved" to (f.control().text("boundDbUuid")==f.database),"resetState" to f.control().text("resetState"),"participantCount" to f.count("participant"),"permitCount" to f.count("permit"))})
        }
        "barrier_A_drain_last_native_pending_and_finish"->{
            common(worlds.map {f ->f.releaseB();f.ledger.v2.endNativeEffect(f.effect!!);f.finish();f.b?.let {f.finish(it)}
                obj("barrierCount" to f.count("barrier"),"engineRootsAfter" to f.count("request_stream"),"requestHeadCount" to f.count("request_head"),"operationReceiptCount" to f.count("operation_receipt"),"otherOwnerRequired" to false)})
        }
        "barrier_A_new_scope_try_all_normal_admissions"->common(worlds.map {it.deniedNormal()})
        "barrier_B_A_acquire_expire_B_acquire_ack"->{
            val f=world();val a=originalA(f);saved["A"]=a
            val row=f.row("barrier",a.text("barrierId"))
            obj("originalBarrierCount" to if(row==null)0 else 1,"originalRetired" to (row?.optString("state")=="Released"),"originalActualReleaseConfirmed" to row?.opt("actualReleaseConfirmed"))
        }
        "barrier_B_wrong_binding_release"->{
            var accepted=0L
            val variants=args.getJSONArray("bindingVariants")
            for(i in 0 until variants.length()) {
                World().use {f ->val a=originalA(f);val row=f.row("barrier",a.text("barrierId"))!!;val variant=variants.getString(i)
                    val owner=if(variant=="engine")f.ledger.v2.attach(uuid()) else f.a
                    val producer=if(variant=="producer")"dartRoot" else "nativeDispatcher"
                    val payload=obj("barrierId" to a.text("barrierId"),"ownerId" to if(variant=="owner")"not-A" else "A","generation" to a.number("generation")+if(variant=="generation")1L else 0L)
                    val h=f.prepare(owner,"releaseStop",payload,if(variant=="consumer")uuid() else row.text("consumerOwner"),producer)
                    try {f.raw(owner,"executeRequest",h,producer);accepted++}catch(e:ControlError){if(e.code !in setOf("IntentOwnerMismatch","Foreign"))throw e}
                    check(f.row("barrier",a.text("barrierId"))!=null)
                }
            }
            obj("foreignReleaseAcceptedCount" to accepted,"originalBarrierCount" to if(worlds[0].row("barrier",(saved["A"] as JSONObject).text("barrierId"))==null)0 else 1)
        }
        "barrier_B_original_release_before_ack"->{
            val f=worlds[0];val a=saved["A"] as JSONObject
            val h=f.prepare(f.a,"releaseStop",obj("barrierId" to a.text("barrierId"),"ownerId" to "A","generation" to a.number("generation")))
            f.pendingRelease=h;val result=f.raw(f.a,"executeRequest",h).getJSONObject("reply").getJSONObject("result");val row=f.row("barrier",a.text("barrierId"))
            obj("code" to result.text("code"),"originalActualReleaseConfirmed" to row?.opt("actualReleaseConfirmed"),"originalBarrierCount" to if(row==null)0 else 1)
        }
        "barrier_B_original_consume_ack_and_B_release"->{
            val f=worlds[0];f.ack(f.a,f.pendingRelease!!);f.releaseB();obj("originalBarrierCount" to if(f.row("barrier",(saved["A"] as JSONObject).text("barrierId"))==null)0 else 1,
                "barrierCount" to f.count("barrier"),"cleanupLostCount" to f.a.nativePending.size)
        }
        "barrier_C_stop_then_original_mismatch"->{
            val states=args.getJSONArray("states");val observations=args.getJSONArray("observations");var n=0
            val results=mutableListOf<JSONObject>()
            for(i in 0 until states.length())for(j in 0 until observations.length()) {
                val f=world();val state=states.getString(i);f.wasReserved=state=="Reserved";f.state(state)
                val before=f.control().opt("resetTargetUuid") ?: JSONObject.NULL
                val h=f.prepare(f.a,"dbResetObserved",obj("handle" to f.parent,"observedDbUuid" to if(observations.getString(j)=="null")null else uuid()))
                f.raw(f.a,"executeRequest",h)
                if(state=="Reserved")f.reservedEnded=f.row("participant",f.parent!!)!!.optString("endReason")=="never_entered"
                f.ack(f.a,h);n++
                results.add(obj("resetState" to f.control().text("resetState"),"boundDbUuidPreserved" to (f.control().text("boundDbUuid")==f.database),
                    "resetTargetUuidPreserved" to (canonical(before)==canonical(f.control().opt("resetTargetUuid") ?: JSONObject.NULL)),"bodyRestartCount" to 0L))
            }
            common(results).put("testedVariantCount",n)
        }
        "barrier_C_finish_real_permits_release_B_try_new_work"->{
            val results=worlds.map {f ->f.endParent();f.releaseB();f.deniedNormal().apply {remove("resetState");remove("boundDbUuidPreserved")}}
            val reserved=worlds.filter {it.wasReserved};check(reserved.size==2)
            common(results).put("reservedNeverEntered",reserved.all {it.reservedEnded})
        }
        "barrier_observation_same_uuid"->{
            val results=mutableListOf<JSONObject>();val states=args.getJSONArray("states")
            for(i in 0 until states.length())World().use {f ->f.state(states.getString(i));val before=f.control().toString()
                f.call("dbResetObserved","handle" to f.parent,"observedDbUuid" to f.database)
                val after=f.control();val prior=JSONObject(before)
                val changed=listOf("boundDbUuid","resetState","resetTargetUuid").any {canonical(after.opt(it))!=canonical(prior.opt(it))}
                results.add(obj("dbFenceChangeCount" to if(changed)1L else 0L))
            };common(results)
        }
        "barrier_observation_after_legitimate_db_exchange"->{
            val f=world();f.state("Running");f.b=f.ledger.v2.attach(uuid());f.stop=f.native(f.b!!,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L));f.endParent()
            val b=f.stop!!;val fields=obj("barrierId" to b.text("barrierId"),"ownerId" to "B","generation" to b.number("generation"),"dbUuid" to f.database,"kind" to "db_reset")
            val permit=f.native(f.b!!,"beginProtected",fields).text("permitId");f.native(f.b!!,"enterProtected",obj("permitId" to permit))
            val target=uuid();f.native(f.b!!,"dbResetBegin",obj("permitId" to permit,"newDbUuid" to target))
            f.db.execSQL("CREATE TABLE canonical_db_source(incarnation TEXT)");f.db.beginTransaction()
            try {f.db.execSQL("INSERT INTO canonical_db_source VALUES(?)",arrayOf(target));f.db.setTransactionSuccessful()}finally {f.db.endTransaction()}
            f.native(f.b!!,"dbResetComplete",obj("permitId" to permit,"newDbUuid" to target));f.native(f.b!!,"closeProtected",obj("permitId" to permit));f.releaseB()
            val before=f.control();var grants=0L
            val code=try {val result=f.call("dbResetObserved","handle" to f.parent,"observedDbUuid" to null);if(result.flag("grant"))grants++;result.text("code")}catch(e:ControlError){e.code}
            check(code in setOf("Stale","Ended","Foreign")) {"unexpected old observation result $code"}
            val after=f.control();obj("newBoundDbUuidChanged" to (before.text("boundDbUuid")!=after.text("boundDbUuid")),"newResetStateChanged" to (before.text("resetState")!=after.text("resetState")),"oldObservationExecuteGrantCount" to grants)
        }
        "barrier_observation_ended_and_missing_handle"->{
            val f=world();f.state("Running")
            val ended=f.prepare(f.a,"end",obj("handle" to f.parent));f.raw(f.a,"executeRequest",ended)
            check(f.row("participant",f.parent!!)!!.text("state")=="Ended")
            val before=f.control();val observation=f.prepare(f.a,"dbResetObserved",obj("handle" to f.parent,"observedDbUuid" to null))
            val result=f.raw(f.a,"executeRequest",observation).getJSONObject("reply").getJSONObject("result");f.ack(f.a,observation);f.ack(f.a,ended)
            val missing=try {f.call("dbResetObserved","handle" to f.parent,"observedDbUuid" to null);"executed"}catch(e:ControlError){e.code}
            val after=f.control();obj("endedDbFenceChangeCount" to if(listOf("boundDbUuid","resetState","resetTargetUuid").any {canonical(before.opt(it))!=canonical(after.opt(it))})1L else 0L,"missingHandleError" to missing,"newGrantCount" to if(result.flag("grant"))1L else 0L)
        }
        "barrier_hold_open_permits_or_native_effect"->{
            val holds=args.getJSONArray("holds");val facts=mutableListOf<JSONObject>()
            for(i in 0 until holds.length()) {
                val f=world();f.state("Running");val hold=holds.getString(i);saved["hold-$i"]=hold
                if(hold=="business_InUse") {f.permit=f.call("beginWrite","handle" to f.parent,"dbUuid" to f.database).text("permitId");f.call("enterWrite","permitId" to f.permit)}
                else f.effect=f.ledger.v2.beginNativeEffect(f.a)
                f.call("dbResetObserved","handle" to f.parent,"observedDbUuid" to null)
                val internal=f.rows("barrier").single {it.text("origin")=="native_db_reset"};saved["internal-$i"]=internal.text("id")
                if(hold=="protected_InUse") {
                    f.call("end","handle" to f.parent);f.now+=40000;f.b=f.ledger.v2.attach(uuid());f.stop=f.native(f.b!!,"acquireStop",obj("ownerId" to "B","ttlMs" to 30000L))
                    val b=f.stop!!;val permit=f.native(f.b!!,"beginProtected",obj("barrierId" to b.text("barrierId"),"ownerId" to "B","generation" to b.number("generation"),"dbUuid" to f.database,"kind" to "db_reset")).text("permitId")
                    f.native(f.b!!,"enterProtected",obj("permitId" to permit));f.permit=permit;f.ledger.v2.endNativeEffect(f.effect!!);f.effect=null
                }
                val current=f.row("barrier",internal.text("id"))!!
                facts.add(obj("internalReleaseCount" to if(current.flag("actualReleaseConfirmed"))1L else 0L,"rootGcCount" to if(f.a.closed)1L else 0L))
            }
            common(facts).put("testedVariantCount",holds.length())
        }
        "barrier_close_actual_permits_effect_and_recheck"->{
            common(worlds.mapIndexed {i,f ->
                when(saved["hold-$i"] as String) {
                    "business_InUse"->{f.db.execSQL("CREATE TABLE joined_business(value INTEGER)");f.db.beginTransaction();try {f.db.execSQL("INSERT INTO joined_business VALUES(1)");f.db.setTransactionSuccessful()}finally {f.db.endTransaction()};f.call("actualTxnEnd","permitId" to f.permit);f.permit=null}
                    "protected_InUse"->{f.native(f.b!!,"closeProtected",obj("permitId" to f.permit));f.permit=null;f.releaseB()}
                    "native_uncertain_effect"->{f.ledger.v2.endNativeEffect(f.effect!!);f.effect=null}
                }
                val released=f.row("barrier",saved["internal-$i"] as String)==null
                obj("internalReleaseCount" to if(released)1L else 0L,"barrierCount" to f.count("barrier"),"resetState" to f.control().text("resetState"),"boundDbUuidPreserved" to (f.control().text("boundDbUuid")==f.database))
            })
        }
        "barrier_public_owner_name_spoof"->{
            val f=world();val b=f.call("acquireStop","ownerId" to args.text("ownerId"),"ttlMs" to 1000L);saved["spoof"]=b
            f.now+=40000;f.ledger.v2Transaction {f.ledger.v2Collect()};val row=f.row("barrier",b.text("barrierId")) ?: throw AssertionError("public stop auto-collected")
            obj("storedOrigin" to row.text("origin"),"internalAutomaticConfirmationCount" to if(row.flag("actualReleaseConfirmed"))1L else 0L)
        }
        "barrier_load_legacy_origin_absent_under_live_owner"->{
            val f=world();val b=f.call("acquireStop","ownerId" to "db_reset_observed","ttlMs" to 1000L);saved["legacy"]=b
            val serialized=f.row("barrier",b.text("barrierId"))!!;serialized.remove("origin");serialized.remove("actualReleaseConfirmed")
            f.db.execSQL("UPDATE barrier SET body=? WHERE id=?",arrayOf(serialized.toString(),b.text("barrierId")))
            f.now+=40000;f.ledger.v2Transaction {f.ledger.v2Collect()};val row=f.row("barrier",b.text("barrierId")) ?: throw AssertionError("unknown stop auto-collected")
            obj("storedOrigin" to row.text("origin"),"internalPromotionCount" to if(row.text("origin")=="native_db_reset")1L else 0L,"internalAutomaticConfirmationCount" to if(row.flag("actualReleaseConfirmed"))1L else 0L)
        }
        "barrier_release_original_ordinary_and_unknown"->{
            for((index,key) in listOf("spoof","legacy").withIndex()) {val f=worlds[index];val b=saved[key] as JSONObject;f.call("releaseStop","barrierId" to b.text("barrierId"),"ownerId" to "db_reset_observed","generation" to b.number("generation"))}
            common(worlds.map {obj("barrierCount" to it.count("barrier"))})
        }
        else->throw ControlError("Unsupported")
    }
    override fun close(){worlds.forEach {it.close()}}
}
