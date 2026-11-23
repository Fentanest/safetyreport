package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.StorageSystemCalls
import com.fentanest.app_file_storage.TransferRead
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** TORN-WRITES (2.7.6): the two files whose interrupted write stopped the control for good — the original-intake pin
 * and the recovery journal's `.new`. A kill is the bytes on disk at that point (copied at the step, restored after the
 * process is gone): an in-process exception would run cleanup a kill never runs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryTornWritesTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root:File=Files.createTempDirectory("torn-writes-").toFile().canonicalFile;private val prefix=uuid()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("$prefix-$name",mode)
        }
        val runtime:AttestationRuntime
        init {
            installStorageHostIo();reset();ShadowApplication.setProcessName(base.packageName)
            runtime=AttestationRuntime.get(app);runtime.inspectionKeyStoreForTest={java.security.KeyStore.getInstance("JKS").apply {load(null,null)}}
        }
        val pin=File(root,"native_origin_audit_v1.json")
        val base0=File(root,"campaign_control_recovery_v1.json")
        val fresh=File(root,"campaign_control_recovery_v1.json.new")
        val staging=File(root,ControlRecoveryIo.STAGING)
        /** A recovery IO of the test itself (the product's owner proof is CampaignControl's; this one never conflicts). */
        fun io()=ControlRecoveryIo(app,root){}
        fun get()=CampaignControl.get(app)
        fun refused()=assertThrows(ControlError::class.java){CampaignControl.get(app)}.code
        fun observe()=CampaignControl.recover(app,NativeCompletionSession.engine(),obj("protocol" to 2,"action" to "observe"))
        fun capturePin()=ControlRecoveryProbe(io()).inspect().let {OriginAuditPin(ControlRecoveryInventory(app,io(),it).capture().also {a ->a.intake()},it.legacyRow)}
        fun history(pin:OriginAuditPin)=pin.audit.json().getJSONObject("sources").getString("file.control_history")
        fun storedPin()=ControlRecoveryOriginAudit(io()).load()
        /** Fixture-only process death of the singleton. */
        fun reset() {
            for(name in listOf("instance","recovery","owner","failed")) {
                val field=CampaignControl::class.java.getDeclaredField(name).apply {isAccessible=true}
                if(name=="instance")(field.get(null) as? CampaignLedger)?.db?.close()
                if(name=="owner")(field.get(null) as? CampaignOwnerLock)?.let {o ->
                    (o.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(o) as com.fentanest.app_file_storage.NativeFileLocks.Handle).close()}
                field.set(null,null)
            }
        }
        /** Every file under the native root except the held owner lock (what a kill leaves). */
        fun files()=root.walkTopDown().filter {it.isFile && it.name!="campaign_owner.lock"}.associate {it.relativeTo(root).path to it.readBytes()}
        fun restore(shape:Map<String,ByteArray>) {
            root.walkBottomUp().filter {it.isFile && it.name!="campaign_owner.lock"}.forEach {it.delete()}
            shape.forEach {(rel,b) ->File(root,rel).also {it.parentFile!!.mkdirs()}.writeBytes(b)}
        }
        override fun close(){runtime.inspectionKeyStoreForTest=null;reset();root.deleteRecursively();clearStorageHostIo()}
    }
    private class Killed:RuntimeException()
    private fun plan(w:World)=RecoveryPlan.planned(w.io().inventory(),null,RecoveryOrigin.NONE)

    // ---- A. the original-intake pin ----

    /** A kill at every step of the pin write: the next open is never a Fault and the pin is absent or complete. */
    @Test fun aKillAtEveryPinStepLeavesNoPinOrTheCompletePin() {
        for(step in listOf("pin_written","pin_file_synced","pin_moved","pin_directory_synced"))World().use {w ->
            val io=w.io();var shape:Map<String,ByteArray>?=null
            io.cutForTest={if(it==step){shape=w.files();throw Killed()}}
            val wanted=w.capturePin()
            runCatching {ControlRecoveryOriginAudit(io).store(wanted)}
            w.restore(shape ?: error("$step not reached"))
            val torn=w.pin.exists() && runCatching {w.storedPin()}.isFailure
            assertFalse(step,torn)
            assertNotNull(step,w.get()) // the next open: never a Fault
            assertNotNull(step,w.storedPin())
        }
    }
    @Test fun aRefusedPinMoveIsStorageWaitNeverStickyNeverInPlace()=World().use {w ->
        val calls=NativeStorage.systemCallsForTest!!;var refuse=true
        NativeStorage.systemCallsForTest=object:StorageSystemCalls by calls {
            override fun rename(from:File,to:File){if(refuse && to.name=="native_origin_audit_v1.json")throw java.io.IOException("EXDEV");calls.rename(from,to)}
        }
        try {
            assertEquals("StorageWait",w.refused());assertEquals("StorageWait",w.refused()) // not sticky
            assertFalse(w.pin.exists());assertEquals(emptyList<String>(),w.staging.list()!!.toList())
            refuse=false;assertNotNull(w.get());assertNotNull(w.storedPin())
        }finally {NativeStorage.systemCallsForTest=calls}
    }
    @Test fun aRefusedPinMoveInObserveIsRetriedByTheNextObserve()=World().use {w ->
        val calls=NativeStorage.systemCallsForTest!!;var refuse=true
        NativeStorage.systemCallsForTest=object:StorageSystemCalls by calls {
            override fun rename(from:File,to:File){if(refuse && to.name=="native_origin_audit_v1.json")throw java.io.IOException("EXDEV");calls.rename(from,to)}
        }
        try {
            assertEquals("StorageWait",assertThrows(ControlError::class.java){w.observe()}.code)
            assertFalse(w.pin.exists())
            refuse=false
            val seen=w.observe();assertNotEquals(seen.toString(),"fault",seen.optString("state"))
            assertNotNull(w.storedPin())
        }finally {NativeStorage.systemCallsForTest=calls}
    }
    /** get() and observe hold different monitors: two writers race; the first pin stays and both get it back. */
    @Test fun twoConcurrentWritersKeepTheFirstPin()=World().use {w ->
        val first=w.capturePin();val second=OriginAuditPin(first.audit,"v275_never_bound")
        val aReached=CountDownLatch(1);val bReached=CountDownLatch(1);val aDone=CountDownLatch(1)
        val ioA=w.io().also {it.cutForTest={p ->if(p=="pin_written"){aReached.countDown();bReached.await(1,TimeUnit.SECONDS)}}}
        val ioB=w.io().also {it.cutForTest={p ->if(p=="pin_written"){bReached.countDown();aDone.await(3,TimeUnit.SECONDS)}}}
        var a:Result<OriginAuditPin>?=null;var b:Result<OriginAuditPin>?=null
        val ta=Thread {a=runCatching {ControlRecoveryOriginAudit(ioA).store(first)};aDone.countDown()}
        val tb=Thread {b=runCatching {ControlRecoveryOriginAudit(ioB).store(second)}}
        ta.start();assertTrue(aReached.await(5,TimeUnit.SECONDS));tb.start();ta.join(10000);tb.join(10000)
        assertEquals(first,a!!.getOrThrow());assertEquals(first,b!!.getOrThrow());assertEquals(first,w.storedPin())
    }
    /** The staging folder is not a name any native reader classifies (all of them look at `campaign_control*`). */
    @Test fun theStagingFolderIsInvisibleToTheNativeReaders()=World().use {w ->
        w.staging.mkdirs();File(w.staging,"atomic-${uuid()}.part").writeText("left by a dead process")
        val pin=w.capturePin()
        assertEquals("absent",w.history(pin));assertEquals("absent",pin.audit.json().getJSONObject("sources").getString("native.unclassified"))
        assertEquals(TransferRead.ABSENT,TransferDecisiveEvidence().read(w.app).nativeControlFamily)
        assertNotNull(w.get());assertEquals("absent",w.history(w.storedPin()!!)) // a new install stays one
    }
    @Test fun aLinkedStagingFolderIsRefused()=World().use {w ->
        val elsewhere=Files.createTempDirectory("torn-elsewhere-").toFile()
        try {
            Files.createSymbolicLink(w.staging.toPath(),elsewhere.toPath())
            assertThrows(PinWriteFailed::class.java){ControlRecoveryOriginAudit(w.io()).store(w.capturePin())}
            assertFalse(w.pin.exists());assertEquals(emptyList<String>(),elsewhere.list()!!.toList())
        }finally {elsewhere.deleteRecursively()}
    }

    // ---- B. the journal `.new` ----

    @Test fun anEmptyOrPrefixNewWithoutBaseIsNoPlanAndIsRemoved()=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("original")
        val full=plan(w).json().toString().toByteArray()
        for(cut in listOf(0,1,full.size/2,full.size-1)) {
            w.fresh.writeBytes(full.copyOf(cut))
            assertNull("cut $cut",ControlRecoveryJournal(w.io()).read())
            assertFalse("cut $cut",w.fresh.exists())
            assertEquals("original",File(w.root,"campaign_control_v1.db").readText())
            assertEquals("cut $cut","absent",w.history(w.capturePin()))
        }
    }
    @Test fun aBaseWithATornNewIsTheBase()=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("original")
        val p=plan(w);ControlRecoveryJournal(w.io()).commit(p)
        val next=p.copy(phase=RecoveryJournalPhase.AWAITING_PENDING).json().toString().toByteArray()
        w.fresh.writeBytes(next.copyOf(next.size/2))
        assertEquals(p,ControlRecoveryJournal(w.io()).read());assertFalse(w.fresh.exists())
        assertEquals("original",File(w.root,"campaign_control_v1.db").readText())
    }
    /** A complete `.new` that is not ours (unknown key) is never removed as "uncommitted": it stays a Fault. */
    @Test fun aCompleteNewInAnUnknownFormatStaysAFault()=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("original")
        w.fresh.writeText(plan(w).json().put("unchecked",true).toString())
        assertThrows(ControlError::class.java){ControlRecoveryJournal(w.io()).read()};assertTrue(w.fresh.exists())
        val p=plan(w);w.fresh.delete();ControlRecoveryJournal(w.io()).commit(p)
        w.fresh.writeText(p.json().put("unchecked",true).toString())
        assertThrows(ControlError::class.java){ControlRecoveryJournal(w.io()).read()};assertTrue(w.fresh.exists())
    }
    @Test fun anUndecodableBaseStaysAFault()=World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("original")
        val full=plan(w).json().toString().toByteArray()
        w.base0.writeBytes(full.copyOf(full.size/2))
        assertThrows(ControlError::class.java){ControlRecoveryJournal(w.io()).read()};assertTrue(w.base0.exists())
    }
    /** Observe reads the pin BEFORE the journal: the uncommitted `.new` is gone before its capture, so the pinned
     * history is not malformed (it would be for good: adoption refuses a malformed read). */
    @Test fun observeFirstNeverPinsATornNewAsMalformedHistory()=World().use {w ->
        val full=RecoveryPlan.planned(w.io().inventory(),null,RecoveryOrigin.NONE).json().toString().toByteArray()
        w.fresh.writeBytes(full.copyOf(full.size/2))
        w.observe()
        assertFalse(w.fresh.exists());assertEquals("absent",w.history(w.storedPin()!!))
    }
    @Test fun getFirstNeverPinsATornNewAsMalformedHistory()=World().use {w ->
        val full=RecoveryPlan.planned(w.io().inventory(),null,RecoveryOrigin.NONE).json().toString().toByteArray()
        w.fresh.writeBytes(full.copyOf(full.size/2))
        assertNotNull(w.get())
        assertFalse(w.fresh.exists());assertEquals("absent",w.history(w.storedPin()!!))
    }
    @Test fun onlyAStrictPrefixIsTruncated() {
        val full="{\"a\":\"한글\",\"b\":[1,true,null],\"c\":\"\\u0041\"}".toByteArray()
        for(n in 0 until full.size)assertTrue("prefix $n",ControlRecoveryJson.isTruncatedPrefix(full.copyOf(n)))
        assertFalse(ControlRecoveryJson.isTruncatedPrefix(full))
        for(bad in listOf("{\"a\":1x","{\"a\" 1}","{]","x","{\"a\":1}}","{\"a\":tx"))assertFalse(bad,ControlRecoveryJson.isTruncatedPrefix(bad.toByteArray()))
        assertFalse(ControlRecoveryJson.isTruncatedPrefix(byteArrayOf('{'.code.toByte(),0xff.toByte(),'"'.code.toByte())))
    }
}
