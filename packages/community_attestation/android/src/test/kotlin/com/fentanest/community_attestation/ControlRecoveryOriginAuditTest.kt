package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** K pin: first write wins, later observes never recompute, corrupt pin is Fault. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryOriginAuditTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-origin-pin-").toFile();private val prefix=uuid()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("$prefix-$name",mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(app,root){owner.storageProof().check()}
        }
        fun probePin():OriginAuditPin {
            val probe=ControlRecoveryProbe(io).inspect()
            return OriginAuditPin(ControlRecoveryInventory(app,io,probe).capture().also {it.intake()},probe.legacyRow)
        }
        override fun close(){root.deleteRecursively();clearStorageHostIo()}
    }
    private fun absentAudit():NativeRecoveryAudit {
        val ids=listOf("file.control_history","native.creation","native.activation","native.attestation_key","native.sequence_inventory","native.issuance_probe","native.shared_work","native.shared_worklogs","native.current_generation","native.control_valid_row","native.original_control_rows","native.unclassified")
        return NativeRecoveryAudit.fromStatuses(ids.associateWith {NativeHistoryRead.ABSENT})
    }
    @Test fun roundTripKeepsAuditAndVerdict():Unit=World().use {w ->
        val pin=w.probePin()
        val stored=ControlRecoveryOriginAudit(w.io).store(pin)
        assertEquals(pin.audit.encoded,stored.audit.encoded)
        assertEquals(pin.legacyRow,stored.legacyRow)
        stored.audit.intake()
    }
    @Test fun firstWriteWinsOverLaterCapture():Unit=World().use {w ->
        val helper=ControlRecoveryOriginAudit(w.io)
        val first=helper.store(w.probePin())
        val second=OriginAuditPin(absentAudit(),"v275_never_bound")
        assertNotEquals(first.legacyRow,second.legacyRow)
        val kept=helper.store(second)
        assertEquals(first.audit.encoded,kept.audit.encoded)
        assertEquals(first.legacyRow,kept.legacyRow)
    }
    @Test fun corruptPinIsFaultNeverSilentRepin():Unit=World().use {w ->
        File(w.root,"native_origin_audit_v1.json").writeText("not json{{{")
        try {ControlRecoveryOriginAudit(w.io).load();fail("corrupt pin must be Fault")}
        catch(e:ControlError){assertEquals("Fault",e.code)}
    }
    @Test fun catalogMismatchAndBadVerdictAreFault():Unit=World().use {w ->
        val helper=ControlRecoveryOriginAudit(w.io)
        helper.store(OriginAuditPin(absentAudit(),null))
        val tampered=org.json.JSONObject(absentAudit().encoded).put("coverageRevision",999)
        File(w.root,"native_origin_audit_v1.json").writeText(obj("format" to 1,"audit" to tampered,"legacyRow" to null).toString())
        try {helper.load();fail("catalog mismatch must be Fault")}catch(e:ControlError){assertEquals("Fault",e.code)}
        File(w.root,"native_origin_audit_v1.json").writeText(obj("format" to 1,"audit" to org.json.JSONObject(absentAudit().encoded),"legacyRow" to "bogus").toString())
        try {helper.load();fail("bad verdict must be Fault")}catch(e:ControlError){assertEquals("Fault",e.code)}
    }
}
