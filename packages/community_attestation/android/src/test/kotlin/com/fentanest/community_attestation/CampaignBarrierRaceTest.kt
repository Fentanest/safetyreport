package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignBarrierRaceTest {
    @Test fun expiredOriginalReleaseAndAnotherOwnerAcquireRaceWithoutLosingCleanup() {
        val pool=Executors.newFixedThreadPool(2)
        try {
            repeat(100) {
                SQLiteDatabase.create(null).use {db ->
                    var now=1000000L;val ledger=CampaignLedger(db,uuid(),{now},{now});val a=ledger.v2.attach(uuid());val b=ledger.v2.attach(uuid())
                    fun call(owner:CampaignAttachment,method:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(owner,method,obj(*fields))
                    val boot=call(a,"beginBootstrap");call(a,"bootstrapDbVerified","capability" to boot.text("capability"),"dbUuid" to uuid())
                    val original=call(a,"acquireStop","ownerId" to "A","ttlMs" to 1000L);now+=2000
                    val waiting=CountDownLatch(2);val go=CountDownLatch(1)
                    val release=pool.submit<JSONObject> {waiting.countDown();check(go.await(10,TimeUnit.SECONDS));call(a,"releaseStop","barrierId" to original.text("barrierId"),"ownerId" to "A","generation" to original.number("generation"))}
                    val acquire=pool.submit<JSONObject> {waiting.countDown();check(go.await(10,TimeUnit.SECONDS));call(b,"acquireStop","ownerId" to "B","ttlMs" to 30000L)}
                    check(waiting.await(10,TimeUnit.SECONDS));go.countDown()
                    val released=release.get(20,TimeUnit.SECONDS);val replacement=acquire.get(20,TimeUnit.SECONDS)
                    check(released.text("code")=="Released");check(replacement.text("code")=="Held")
                    check(ledger.v2Read("barrier",original.text("barrierId"))==null)
                    check(ledger.v2Read("barrier",replacement.text("barrierId"))!!.text("state")=="Held")
                    call(b,"releaseStop","barrierId" to replacement.text("barrierId"),"ownerId" to "B","generation" to replacement.number("generation"))
                    check(ledger.v2Count("barrier")==0L && ledger.v2Count("operation_receipt")==0L && ledger.v2Count("request_head")==0L)
                }
            }
        }finally {pool.shutdownNow();check(pool.awaitTermination(10,TimeUnit.SECONDS))}
    }
}
