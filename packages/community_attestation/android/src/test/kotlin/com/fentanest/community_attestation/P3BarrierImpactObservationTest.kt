package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** Facts for the contract owner. No proposed lifetime or scope repair is implemented. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class P3BarrierImpactObservationTest {
    private class World:AutoCloseable {
        var now=1000000L;val db=SQLiteDatabase.create(null);val l=CampaignLedger(db,uuid(),{now},{now})
        val a=l.v2.attach(uuid());val b=l.v2.attach(uuid());val database=uuid()
        init{val boot=call(a,"beginBootstrap");call(a,"bootstrapDbVerified","capability" to boot.text("capability"),"dbUuid" to database)}
        fun call(owner:CampaignAttachment,method:String,vararg fields:Pair<String,Any?>)=l.v2.nativeRequest(owner,method,obj(*fields))
        fun barriers()=db.rawQuery("SELECT body FROM barrier",null).use {c ->buildList {while(c.moveToNext())add(JSONObject(c.getString(0)))}}
        fun notice(owner:CampaignAttachment):JSONObject {val s=owner.completionSession;return JSONObject(s.currentBinding()!!.toString()).put("protocol",2).put("producer","dartRoot").put("sessionId",s.sessionId).put("completionId",uuid()).put("ownerRevision",1L)}
        fun finish(owner:CampaignAttachment,packet:JSONObject=notice(owner))=owner.completionSession.finishOwnedScope(packet)
        fun resetAndEnd() {
            val h=call(a,"enterOrCoalesceDriver","dbUuid" to database).text("handle");call(a,"enterUnit","handle" to h)
            call(a,"dbResetObserved","handle" to h,"observedDbUuid" to null)
            call(a,"finishDriverWithoutPlan","handle" to h,"resourcesEnded" to true,"outcome" to "stopped")
        }
        override fun close(){db.close()}
    }
    private fun record(name:String,facts:JSONObject) {
        val root=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2").isDirectory}
        val build=File(root,"build").canonicalFile
        val out=File(build,"community_attestation/test-outputs/p3-barrier/p3-$name.json").canonicalFile
        check(out.toPath().startsWith(build.toPath())){"test output escapes build dir: $out"}
        out.parentFile?.mkdirs()
        out.writeText(facts.toString(2))
    }
    private fun pending(body:()->Any):String=try{body();"Closed"}catch(e:ControlError){e.code}
    @Test fun ordinaryUnconfirmedRetirementsRemainUntilTheOriginalCleanupReturns()=World().use {w ->
        val stops=mutableListOf<JSONObject>()
        repeat(64) {i ->stops.add(w.call(w.a,"acquireStop","ownerId" to "original-$i","ttlMs" to 1000L));w.now+=2000}
        val replacement=w.call(w.b,"acquireStop","ownerId" to "replacement","ttlMs" to 30000L)
        w.call(w.b,"releaseStop","barrierId" to replacement.text("barrierId"),"ownerId" to "replacement","generation" to replacement.number("generation"))
        w.l.detached(w.a.engineId);w.now+=40000;w.l.v2.call(w.b,"status",obj("protocol" to 2))
        val rows=w.barriers();val packet=w.notice(w.a);val before=pending {w.finish(w.a,packet)}
        check(rows.size==64 && rows.all {it.text("state")=="Released" && !it.flag("actualReleaseConfirmed")})
        check(before=="CompletionPending")
        for((i,stop) in stops.withIndex())w.call(w.a,"releaseStop","barrierId" to stop.text("barrierId"),"ownerId" to "original-$i","generation" to stop.number("generation"))
        check(w.barriers().isEmpty());check(w.finish(w.a,packet).text("disposition")=="OwnedScopeClosed")
        record("ordinary-retention",obj("retiredUnconfirmedAfterDetachAndTtl" to rows.size,"originalFinishBeforeCleanup" to before,"afterOriginalReleaseRows" to w.barriers().size,"barrierCapacityByCode" to 20000,"actual20000BarrierRun" to "NOT_RUN","productionOwnerMustActuallyReturn" to true))
    }
    @Test fun anotherRootsRealCallbackOrNativeEffectDelaysInternalReleaseUntilItsActualDecrease() {
        val result=JSONArray()
        for(kind in listOf("callback","native_effect"))World().use {w ->
            val effect=if(kind=="native_effect")w.l.v2.beginNativeEffect(w.b) else null
            if(kind=="callback")w.l.v2.beginCallback(w.b)
            w.resetAndEnd();val before=w.barriers().size;val packet=w.notice(w.a);val finish=pending{w.finish(w.a,packet)}
            check(before==1 && finish=="CompletionPending")
            if(effect!=null)w.l.v2.endNativeEffect(effect) else {
                w.l.v2.endCallback(w.b);val done=CompletableFuture<Unit>();w.b.completionSession.submit {done.complete(Unit)};done.get(10,TimeUnit.SECONDS)
            }
            check(w.barriers().isEmpty());check(w.finish(w.a,packet).text("disposition")=="OwnedScopeClosed")
            result.put(obj("otherRootBlocker" to kind,"internalRowsWhileHeld" to before,"finishWhileHeld" to finish,"internalRowsAfterActualDecrease" to w.barriers().size,"resetState" to w.l.v2Read("control","1")!!.text("resetState")))
        }
        record("other-root-live-reference",obj("observations" to result,"nativeEffectProductionCallerCountBySearch" to 0,"callbackProductionCallerExists" to true))
    }
    @Test fun failedHostOnlyNativeHelperInAnotherRootKeepsItsOriginalIntentAndBlocksInternalRelease()=World().use {w ->
        val failure=pending {w.call(w.b,"end","handle" to uuid())};check(failure=="Foreign")
        val pendingCount=w.b.nativePending.size;check(pendingCount==1)
        w.resetAndEnd();val rows=w.barriers();val finish=pending {w.finish(w.a)}
        check(rows.size==1 && !rows.single().flag("actualReleaseConfirmed") && finish=="CompletionPending")
        val replaced=pending {w.call(w.b,"releaseStop","barrierId" to uuid(),"ownerId" to "unrelated","generation" to 1L)}
        check(replaced=="UnknownDisposition")
        record("other-root-stopped-native-command",obj("originalKnownFailure" to failure,"otherRootNativePending" to pendingCount,"originalRequestHeads" to w.l.v2Count("request_head"),"internalBarrierRows" to rows.size,"internalConfirmed" to rows.single().flag("actualReleaseConfirmed"),"finishedOriginalResourceRows" to w.l.v2Count("participant"),"originalFinish" to finish,"differentCommandOnStoppedLane" to replaced,"nativeRequestProductionCallerCountBySearch" to 0,"scope" to "native host/helper only; not a current production producer"))
    }
}
