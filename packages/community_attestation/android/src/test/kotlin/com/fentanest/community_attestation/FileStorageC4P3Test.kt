package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeStorage
import org.junit.Assert.*
import org.junit.Before
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[24,28,29,33,35])
class FileStorageC4P3Test {
    @Before fun setup(){installStorageHostIo()}
    @After fun cleanup(){clearStorageHostIo()}
    private fun interruptedNew(base:File,body:()->Any) {
        var fired=false
        NativeStorage.withIoFaultForTest({point,file->
            if(point=="write_half"&&file.path==base.path+".new") {fired=true;throw IOException("first creation interrupted")}
        }) {assertThrows(Exception::class.java){body()}}
        assertTrue(fired);assertFalse(base.exists());assertFalse(File(base.path+".bak").exists())
    }
    @Test fun provenFirstSequenceCreationQuarantinesUnacknowledgedBytes() {
        val app=RuntimeEnvironment.getApplication();val runtime=AttestationRuntime.get(app)
        val scope=AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        val base=File(app.noBackupFilesDir,"community_attestation/sequence-$scope")
        interruptedNew(base){runtime.nextSequence(scope)}
        val previous=File(base.path+".new").readBytes()
        assertEquals(1L,runtime.nextSequence(scope));assertEquals(2L,runtime.nextSequence(scope))
        val evidence=base.parentFile!!.listFiles()!!.filter{it.name.startsWith(base.name+".unacknowledged-")}
        assertEquals(1,evidence.size);assertArrayEquals(previous,evidence.single().readBytes())
        assertEquals("publish_started",JSONObject(File(base.path+".creation.json").readText()).getString("phase"))
    }
    @Test fun provenFirstInstallationCreationCanRetryWithoutDiscardingEvidence() {
        val app=RuntimeEnvironment.getApplication();val base=File(app.noBackupFilesDir,"community_install.id")
        interruptedNew(base){NativeInstallation.id(app)}
        val previous=File(base.path+".new").readBytes()
        val id=NativeInstallation.id(app);assertEquals(id,NativeInstallation.id(app))
        assertEquals(id,UUID.fromString(base.readText()).toString())
        val evidence=base.parentFile!!.listFiles()!!.filter{it.name.startsWith(base.name+".unacknowledged-")}
        assertEquals(1,evidence.size);assertArrayEquals(previous,evidence.single().readBytes())
    }
    @Test fun acknowledgedHistoryCannotBeMistakenForFirstCreation() {
        val app=RuntimeEnvironment.getApplication();val runtime=AttestationRuntime.get(app)
        val scope=AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray());val base=File(app.noBackupFilesDir,"community_attestation/sequence-$scope")
        assertEquals(1L,runtime.nextSequence(scope));base.renameTo(File(base.path+".missing-evidence"))
        File(base.path+".new").writeText("2")
        assertThrows(Exception::class.java){runtime.nextSequence(scope)}
        assertEquals("2",File(base.path+".new").readText())
        val id=NativeInstallation.id(app);val install=File(app.noBackupFilesDir,"community_install.id")
        install.renameTo(File(install.path+".missing-evidence"));File(install.path+".new").writeText(id)
        assertThrows(Exception::class.java){NativeInstallation.id(app)}
        assertEquals(id,File(install.path+".new").readText())
    }
    @Test fun mixedOrMissingManifestNeverAuthorizesQuarantine() {
        val app=RuntimeEnvironment.getApplication();val base=File(app.noBackupFilesDir,"community_install.id")
        interruptedNew(base){NativeInstallation.id(app)}
        val marker=File(base.path+".creation.json");File(marker.path+".new").writeText(marker.readText())
        val before=File(base.path+".new").readBytes()
        assertThrows(Exception::class.java){NativeInstallation.id(app)}
        assertArrayEquals(before,File(base.path+".new").readBytes())
    }
    @Test fun pureReadsSkipSyncWhileWritesAndRecoveryKeepDurability() {
        val app=RuntimeEnvironment.getApplication();val id=NativeInstallation.id(app)
        val counts=mutableMapOf<String,Int>()
        NativeStorage.withIoFaultForTest({point,_->if(point in setOf("file_sync","directory_sync"))counts[point]=(counts[point]?:0)+1}) {
            repeat(10){assertEquals(id,NativeInstallation.id(app))}
        }
        assertTrue("pure ID reads $counts",counts.isEmpty())
        val logs=NativeWorkLogStore.get(app);val owner="11111111-1111-4111-8111-111111111111";logs.metadata(owner);counts.clear()
        NativeStorage.withIoFaultForTest({point,_->if(point in setOf("file_sync","directory_sync"))counts[point]=(counts[point]?:0)+1}) {repeat(10){logs.metadata(owner)}}
        assertTrue("pure work-log reads $counts",counts.isEmpty())
        val runtime=AttestationRuntime.get(app);counts.clear()
        NativeStorage.withIoFaultForTest({point,_->if(point in setOf("file_sync","directory_sync"))counts[point]=(counts[point]?:0)+1}) {assertEquals(1L,runtime.nextSequence("b".repeat(64)))}
        assertTrue(counts.getOrDefault("file_sync",0)>0);assertTrue(counts.getOrDefault("directory_sync",0)>0)
    }
}
