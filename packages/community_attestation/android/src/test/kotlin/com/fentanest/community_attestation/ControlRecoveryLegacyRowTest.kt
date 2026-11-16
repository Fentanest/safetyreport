package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** K1: D244/D246 neutral rule for native.control_valid_row.
 *  The verdict lives on the probe result and reads ONLY the measured
 *  first-open fingerprint (§5.1); without it the row is rejected (present),
 *  never predicted. The inventory only reads the verdict, never a copied
 *  judgment. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28])
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryLegacyRowTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-legacy-row-").toFile();private val prefix=uuid()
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
        fun v1Row():JSONObject=obj("schemaVersion" to 1L,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
            "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,
            "resetState" to "Ready","processEpoch" to uuid(),"health" to "Ready",
            "lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
        fun seedV1(extra:JSONObject.()->Unit={},withBusiness:Boolean=false) {
            SQLiteDatabase.openOrCreateDatabase(File(root,"campaign_control_v1.db"),null).use {db ->
                db.execSQL("CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                val row=v1Row().apply(extra)
                db.execSQL("INSERT INTO control(id,body) VALUES(?,?)",arrayOf("1",row.toString()))
                if(withBusiness) {
                    db.execSQL("CREATE TABLE intent(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)")
                    db.execSQL("INSERT INTO intent(id,body) VALUES(?,?)",arrayOf(uuid(),obj("unit" to "U-N").toString()))
                }
            }
        }
        fun upgradeInPlace() {
            SQLiteDatabase.openOrCreateDatabase(File(root,"campaign_control_v1.db"),null).use {db ->
                db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000L})
            }
        }
        fun readValidRow():String {
            val probe=ControlRecoveryProbe(io).inspect()
            assertEquals(RecoveryProbeKind.HEALTHY,probe.kind)
            return NativeRecoveryAudit(ControlRecoveryInventory(app,io,probe).capture().encoded).json().getJSONObject("sources").getString("native.control_valid_row")
        }
        override fun close(){root.deleteRecursively();clearStorageHostIo()}
    }
    @Test fun pristineRowWithoutFingerprintReportsPresent() =World().use {w ->
        // §5.1: no measured fingerprint, no proof — never inferred never-bound.
        w.seedV1();assertEquals("present",w.readValidRow())
    }
    @Test fun realFingerprintAfterUpgradeStillReportsAbsent() =World().use {w ->
        w.seedV1();w.upgradeInPlace();assertEquals("absent",w.readValidRow())
    }
    @Test fun boundRowReportsPresent() =World().use {w ->
        w.seedV1({put("boundDbUuid",uuid())});assertEquals("present",w.readValidRow())
    }
    @Test fun businessRowsReportPresent() =World().use {w ->
        w.seedV1(withBusiness=true);assertEquals("present",w.readValidRow())
    }
    @Test fun freshLedgerWithoutFingerprintReportsPresent() =World().use {w ->
        w.upgradeInPlace();assertEquals("present",w.readValidRow())
    }
    @Test fun emptyFileReportsAbsent() =World().use {w ->
        File(w.root,"campaign_control_v1.db").writeText("")
        val probe=ControlRecoveryProbe(w.io).inspect()
        assertEquals(RecoveryProbeKind.NEEDS_SOURCE,probe.kind)
        assertEquals("absent",NativeRecoveryAudit(ControlRecoveryInventory(w.app,w.io,probe).capture().encoded).json().getJSONObject("sources").getString("native.control_valid_row"))
    }
    @Test fun orphanWalWithoutMainReportsMalformed() =World().use {w ->
        File(w.root,"campaign_control_v1.db-wal").writeText("orphan")
        val probe=ControlRecoveryProbe(w.io).inspect()
        assertEquals(RecoveryProbeKind.FAULT,probe.kind)
        assertEquals("malformed",NativeRecoveryAudit(ControlRecoveryInventory(w.app,w.io,probe).capture().encoded).json().getJSONObject("sources").getString("native.control_valid_row"))
    }
    @Test fun sharedJudgmentMatchesStatusRule() {
        val clean=obj("resetState" to "Ready","barrierGeneration" to 0L,
            "legacyRowFingerprint" to obj("shape" to "v275_app_start_shape","neverBoundAtFirstOpen" to true,
                "businessRowsAtFirstOpen" to obj("intent" to 0L,"delivery" to 0L,"unit_retry" to 0L)))
        assertEquals("v275_never_bound",legacyRowStatus(clean))
        assertNull(legacyRowStatus(JSONObject(clean.toString()).put("boundDbUuid",uuid())))
        assertNull(legacyRowStatus(JSONObject(clean.toString()).put("barrierGeneration",1L)))
        assertNull(legacyRowStatus(JSONObject(clean.toString()).put("recoveryCandidate",obj("format" to 1L))))
        val otherShape=JSONObject(clean.toString())
        otherShape.getJSONObject("legacyRowFingerprint").put("shape","other")
        assertNull(legacyRowStatus(otherShape))
        val busy=JSONObject(clean.toString())
        busy.getJSONObject("legacyRowFingerprint").getJSONObject("businessRowsAtFirstOpen").put("intent",1L)
        assertNull(legacyRowStatus(busy))
        assertNull(legacyRowStatus(obj("resetState" to "Ready")))
    }
    @Test fun sharedFingerprintBuilderMatchesUpgrade() {
        val row=obj("schemaVersion" to 1L,"ledgerEpoch" to uuid(),"nextSeq" to 1L,"barrierGeneration" to 0L,
            "evaluationReqSeq" to 0L,"evaluationDoneSeq" to 0L,"controlRetryCount" to 0L,
            "resetState" to "Ready","processEpoch" to uuid(),"health" to "Ready",
            "lastRecovery" to obj("participants" to 0L,"permits" to 0L,"barriers" to 0L))
        val fp=legacyRowFingerprintFor(row,mapOf("intent" to 0L,"delivery" to 0L,"unit_retry" to 0L))
        assertEquals("v275_app_start_shape",fp.text("shape"))
        assertTrue(fp.flag("neverBoundAtFirstOpen"))
        val boundFp=legacyRowFingerprintFor(JSONObject(row.toString()).put("boundDbUuid",uuid()),mapOf("intent" to 0L,"delivery" to 0L,"unit_retry" to 0L))
        assertFalse(boundFp.flag("neverBoundAtFirstOpen"))
    }
}
