package com.fentanest.community_attestation

import org.junit.Assert.*
import org.junit.Before
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.UUID
import java.io.IOException
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.StorageSystemCalls
import android.content.pm.ApplicationInfo

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[24,28,29,33,35])
class FileStorageC3CallerTest {
    @Before fun storageBackend() {installStorageHostIo()}
    @After fun storageBackendDone() {clearStorageHostIo()}

    @Test fun sequenceNewOnlyMustNotBeAcknowledgedAsANewAllocation() {
        val app=RuntimeEnvironment.getApplication()
        val scope=AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        val base=File(app.noBackupFilesDir,"community_attestation/sequence-$scope")
        base.parentFile!!.mkdirs()
        val fresh=File(base.path+".new").apply {writeText("41")}
        assertThrows(Exception::class.java){AttestationRuntime.get(app).nextSequence(scope)}
        assertFalse(base.exists());assertEquals("41",fresh.readText())
    }
    @Test fun installationNewOnlyMustNotRegenerateIdentity() {
        val app=RuntimeEnvironment.getApplication()
        val base=File(app.noBackupFilesDir,"community_install.id")
        val existing="11111111-1111-4111-8111-111111111111"
        val fresh=File(base.path+".new").apply {writeText(existing)}
        assertThrows(Exception::class.java){NativeInstallation.id(app)}
        assertFalse(base.exists());assertEquals(existing,fresh.readText())
    }
    @Test fun successfulSequenceOracleIsStrictUnderCheckedFailures() {
        val app=RuntimeEnvironment.getApplication();val runtime=AttestationRuntime.get(app)
        val scope=AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        val base=File(app.noBackupFilesDir,"community_attestation/sequence-$scope")
        val acknowledgements=mutableListOf(runtime.nextSequence(scope))
        val lock=File(base.parentFile,"runtime.lock").toPath()
        val inode=java.nio.file.Files.readAttributes(lock,java.nio.file.attribute.BasicFileAttributes::class.java).fileKey()
        assertNotNull(inode)
        for(point in listOf("write_half","file_sync","close","rename","directory_sync","readback")) {
            var armed=false;var fired=false
            NativeStorage.withIoFaultForTest({step,path ->
                if(step=="write_synced")armed=true
                if(!fired && step==point && when(point) {
                    "write_half","file_sync","close" -> path.name==base.name+".new"
                    else -> armed
                }) {fired=true;throw IOException("synthetic $point")}
            }) {assertThrows(Exception::class.java){runtime.nextSequence(scope)}}
            assertTrue("fault was exercised: $point",fired)
            val next=runtime.nextSequence(scope)
            assertTrue(next>acknowledgements.last());assertEquals(next,base.readText().toLong())
            acknowledgements.add(next)
            assertEquals(inode,java.nio.file.Files.readAttributes(lock,java.nio.file.attribute.BasicFileAttributes::class.java).fileKey())
        }
        println("C3_SEQUENCE_ORACLE:"+acknowledgements.joinToString(","))
        base.writeText("9007199254740991")
        assertThrows(Exception::class.java){runtime.nextSequence(scope)}
        assertEquals("9007199254740991",base.readText())
    }
    @Test fun installationLegacyCandidatesPreserveIdAndCorruptionCannotRegenerate() {
        val app=RuntimeEnvironment.getApplication();val base=File(app.noBackupFilesDir,"community_install.id")
        val bak=File(base.path+".bak");val fresh=File(base.path+".new")
        val expected="11111111-1111-4111-8111-111111111111";val other="22222222-2222-4222-8222-222222222222"
        base.writeText(expected);fresh.writeText(other)
        assertEquals(expected,NativeInstallation.id(app));assertFalse(fresh.exists())
        base.writeText(other);bak.writeText(expected);fresh.writeText(other)
        assertEquals(expected,NativeInstallation.id(app));assertFalse(bak.exists());assertFalse(fresh.exists())
        base.writeText("corrupt");fresh.writeText(expected)
        assertThrows(Exception::class.java){NativeInstallation.id(app)}
        assertEquals("corrupt",base.readText());assertEquals(expected,fresh.readText())
    }
    @Test fun probeBytesLegacyReaderAndEmptyStringRemainCompatible() {
        val app=RuntimeEnvironment.getApplication();app.applicationInfo.flags=app.applicationInfo.flags or ApplicationInfo.FLAG_DEBUGGABLE
        for(name in listOf("config.json","outbox.json","result.json","token","hash")) {
            val bytes="한글\n$name".toByteArray(Charsets.UTF_8)
            NativeStorage.writeProbe(app,name,bytes)
            val file=File(app.filesDir,"attestation_spike.$name")
            assertArrayEquals(bytes,file.readBytes());assertArrayEquals(bytes,NativeStorage.readProbe(app,name))
            assertArrayEquals(bytes,android.util.AtomicFile(file).openRead().use{it.readBytes()})
        }
        NativeStorage.writeProbe(app,"config.json",byteArrayOf())
        assertArrayEquals(byteArrayOf(),NativeStorage.readProbe(app,"config.json"))
        assertThrows(IllegalArgumentException::class.java){NativeStorage.writeProbe(app,"../other",byteArrayOf(1))}
    }

    @Test fun workLogAndProbeNewOnlyCannotBeSilentlyInitialized() {
        val app=RuntimeEnvironment.getApplication();app.applicationInfo.flags=app.applicationInfo.flags or ApplicationInfo.FLAG_DEBUGGABLE
        val root=File(app.noBackupFilesDir,"work_logs").apply{mkdirs()}
        val fresh=File(root,"state.json.new").apply{writeText("half-state")}
        val codes=org.json.JSONObject(app.assets.open("diagnostics-v1/codes.json").bufferedReader().use{it.readText()})
        val store=NativeWorkLogStore(root,codes,context=app)
        assertThrows(Exception::class.java){store.metadata("11111111-1111-4111-8111-111111111111")}
        assertFalse(File(root,"state.json").exists());assertEquals("half-state",fresh.readText())
        val probe=File(app.filesDir,"attestation_spike.config.json.new").apply{writeText("half-probe")}
        assertThrows(Exception::class.java){NativeStorage.readProbe(app,"config.json")}
        assertFalse(File(app.filesDir,"attestation_spike.config.json").exists());assertEquals("half-probe",probe.readText())
    }

    @Test fun apparentlySuccessfulRenameWithoutCommitCannotReturnSequenceSuccess() {
        val app=RuntimeEnvironment.getApplication();val runtime=AttestationRuntime.get(app)
        val scope=AttestationRuntime.sha256(UUID.randomUUID().toString().toByteArray())
        val base=File(app.noBackupFilesDir,"community_attestation/sequence-$scope")
        assertEquals(1L,runtime.nextSequence(scope))
        val real=NativeStorage.systemCallsForTest!!
        NativeStorage.systemCallsForTest=object:StorageSystemCalls {
            override fun syncDirectory(directory:File)=real.syncDirectory(directory)
            override fun rename(from:File,to:File) { /* lying success, like swallowed AtomicFile rename failure */ }
            override fun remove(file:File)=real.remove(file)
        }
        try {assertThrows(Exception::class.java){runtime.nextSequence(scope)}}
        finally {NativeStorage.systemCallsForTest=real}
        assertEquals("1",base.readText())
        assertEquals(2L,runtime.nextSequence(scope))
    }

}
