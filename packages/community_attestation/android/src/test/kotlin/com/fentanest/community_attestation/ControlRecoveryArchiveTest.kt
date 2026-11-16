package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.io.IOException
import java.nio.file.Files

/** Actual four-file owner/manifest operations; deliberately not a source-validation or publication verdict. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryArchiveTest {
    private lateinit var directory:File;private lateinit var owner:CampaignOwnerLock;private lateinit var io:ControlRecoveryIo;private lateinit var journal:ControlRecoveryJournal
    private lateinit var app:Context;private lateinit var plan:RecoveryPlan
    private val original=linkedMapOf<String,ByteArray>()
    private var live:CampaignLedger?=null
    @Before fun setup() {
        installStorageHostIo();directory=Files.createTempDirectory("native-recovery-archive-").toFile()
        app=object:ContextWrapper(RuntimeEnvironment.getApplication()) {override fun getApplicationContext():Context=this;override fun getNoBackupFilesDir()=directory}
        owner=CampaignOwnerLock(File(directory,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        io=ControlRecoveryIo(app,directory){owner.storageProof().check()};journal=ControlRecoveryJournal(io)
        for(suffix in RecoveryFamilyPart.SUFFIXES) {
            val bytes="original-physical-family:$suffix".toByteArray();original[suffix]=bytes;io.file("campaign_control_v1.db$suffix").writeBytes(bytes)
        }
        plan=RecoveryPlan.planned(io.inventory(),RecoveryContinuity(2,uuid(),uuid(),"InProgress",uuid()),RecoveryOrigin.CONTROL);journal.commit(plan)
    }
    @After fun cleanup(){live?.db?.close();(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();directory.deleteRecursively();clearStorageHostIo()}
    private fun archive()=ControlRecoveryArchive(app,owner,io,journal){live}.preserve(plan)
    private fun archivedBytes() {
        for((suffix,bytes) in original) {
            assertFalse(io.file("campaign_control_v1.db$suffix").exists())
            assertArrayEquals(bytes,io.file("campaign_control_v1.db$suffix.corrupt.${plan.archiveOperation}").readBytes())
        }
        assertFalse(io.file(plan.stageBasename).exists())
    }
    @Test fun originalManifestArchivesAllFourThenSameOperationReentryIsIdempotent() {
        val result=archive();archivedBytes();assertEquals(RecoveryJournalPhase.ARCHIVED,result.phase);assertEquals(result,journal.read())
        val manifests=directory.listFiles()!!.filter {it.name.endsWith(".manifest.json.complete")};assertEquals(1,manifests.size)
        val manifest=manifests.single().readBytes();plan=result
        assertEquals(result,archive());assertArrayEquals(manifest,manifests.single().readBytes());archivedBytes()
    }
    @Test fun eachActualMovedFileCutResumesUsingOriginalManifestAndPreservesAllBytes() {
        // Stop once after each real move. The next call reads actual source/dest
        // aliases; the old manifest never falsely claims a move that did not occur.
        for(cut in 1..4) {
            var reached=0
            try {
                NativeStorage.withIoFaultForTest({point,_ ->if(point=="quarantine_moved"){reached++;throw IOException("after actual family move")}}){archive()}
                fail("move cut was not reached")
            }catch(expected:IOException){assertEquals(1,reached)}
            val sourceCount=original.keys.count {io.file("campaign_control_v1.db$it").exists()}
            assertEquals(4-cut,sourceCount);assertEquals(plan,journal.read());assertFalse(io.file(plan.stageBasename).exists())
        }
        val result=archive();assertEquals(RecoveryJournalPhase.ARCHIVED,result.phase);archivedBytes()
    }
    @Test fun preparedManifestCutIsRetainedAndNotReplacedWithNewOperation() {
        var reached=0
        assertThrows(IOException::class.java){NativeStorage.withIoFaultForTest({point,file ->if(point=="readback" && file.name.endsWith(".manifest.json")){reached++;throw IOException("committed manifest readback cut")}}){archive()}}
        assertEquals(1,reached);assertEquals(4,original.keys.count {io.file("campaign_control_v1.db$it").exists()})
        assertEquals(plan,journal.read());assertEquals(plan.archiveOperation,archive().archiveOperation);archivedBytes()
    }
    @Test fun originalChangedOrForeignManifestStopsBeforeMovingAnything() {
        val main=io.file("campaign_control_v1.db");main.appendText("changed")
        val changed=main.readBytes();assertThrows(Exception::class.java){archive()};assertArrayEquals(changed,main.readBytes())
        assertFalse(directory.listFiles()!!.any {it.name.contains(".corrupt.")});assertEquals(plan,journal.read())
        main.writeBytes(original.getValue(""))
        val foreign=io.file("campaign_control_v1.db.quarantine-${uuid()}.manifest.json");foreign.writeText("{broken")
        assertThrows(ControlError::class.java){archive()};assertEquals("{broken",foreign.readText());assertFalse(directory.listFiles()!!.any {it.name.contains(".corrupt.")})
    }
    @Test fun livePublishedLedgerStageAppearanceAndOwnerReplacementNeverArchive() {
        live=CampaignLedger(SQLiteDatabase.create(null),uuid(),{1000L},{1000000L})
        assertThrows(ControlError::class.java){archive()};live!!.db.close();live=null
        val stage=io.file(plan.stageBasename);stage.writeText("unexpected stage")
        assertThrows(Exception::class.java){archive()};assertEquals("unexpected stage",stage.readText());stage.delete()
        val ownerFile=File(directory,"campaign_owner.lock");Files.move(ownerFile.toPath(),File(directory,"displaced-owner.lock").toPath());ownerFile.writeText("")
        assertThrows(Exception::class.java){archive()}
        for((suffix,bytes) in original)assertArrayEquals(bytes,File(directory,"campaign_control_v1.db$suffix").readBytes())
    }
}
