package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** D241 strict read-existing install ID. Fail-first: inspectExisting is a stub,
 * every requirement below fails until implemented. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class NativeInstallationInspectTest {
    private val app:Context=RuntimeEnvironment.getApplication()
    private val root:File get()=app.noBackupFilesDir
    private fun snap():Map<String,ByteArray> = root.walkTopDown().filter {it.isFile}.associate {it.relativeTo(root).path to it.readBytes()}
    private fun sameBytes(a:Map<String,ByteArray>,b:Map<String,ByteArray>) = a.keys==b.keys && a.all {(k,v) ->b[k]?.contentEquals(v)==true}
    private var before:Map<String,ByteArray> = emptyMap()
    private fun clean() {
        for(name in listOf("community_install.id","community_install.id.bak","community_install.id.new","community_install.id.creation.json","community_install.id.creation.json.new","community_install.id.creation.json.bak","community_install.lock")) {
            val f=File(root,name);if(f.isDirectory)f.deleteRecursively() else f.delete()
        }
        root.listFiles {f ->f.name.startsWith("community_install.id.unacknowledged-")}?.forEach {it.deleteRecursively()}
    }
    @Before fun setup(){clean();before=snap()}
    @After fun teardown(){clean()}
    private fun unchanged():Boolean=sameBytes(before,snap())
    private fun uuid()=UUID.randomUUID().toString()
    private fun marker(phase:String)=JSONObject().put("format_version",1).put("writer","checked-return-v1").put("role","installation").put("file","community_install.id").put("operation_id",uuid()).put("phase",phase).toString().toByteArray(Charsets.UTF_8)
    private fun read():NativeInstallation.InstallationRead {before=snap();return NativeInstallation.inspectExisting(app)}

    @Test fun absentNamespaceIsReportedWithoutCreatingIt() {
        val base=RuntimeEnvironment.getApplication()
        val probeRoot=Files.createTempDirectory("no-install-probe-").toFile()
        try {
            var touched=false
            val app=object:ContextWrapper(base) {
                override fun getApplicationContext():Context=this
                override fun getApplicationInfo()=android.content.pm.ApplicationInfo(base.applicationInfo).apply {dataDir=probeRoot.path}
                override fun getNoBackupFilesDir():File {touched=true;return super.getNoBackupFilesDir()}
            }
            assertEquals(NativeInstallation.InstallationRead.Absent,NativeInstallation.inspectExisting(app))
            assertFalse("inspectExisting must not touch getNoBackupFilesDir when nothing exists",touched)
            assertEquals(emptyList<String>(),probeRoot.list()!!.toList())
        } finally {probeRoot.deleteRecursively()}
    }
    @Test fun absentWhenNamespaceEmpty() {
        assertEquals(NativeInstallation.InstallationRead.Absent,read())
        assertTrue(unchanged())
        assertFalse(File(root,"community_install.lock").exists())
    }
    @Test fun presentIntactBaseValue() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        val found=read()
        assertTrue(found is NativeInstallation.InstallationRead.Present)
        found as NativeInstallation.InstallationRead.Present
        assertEquals(id,found.id);assertEquals("base",found.source);assertFalse(found.pendingNew);assertEquals(null,found.markerPhase)
        assertTrue(unchanged())
    }
    @Test fun presentBackupWinsOverBase() {
        val old=uuid();val new=uuid()
        File(root,"community_install.id").writeBytes(old.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.bak").writeBytes(new.toByteArray(Charsets.UTF_8))
        val found=read() as NativeInstallation.InstallationRead.Present
        assertEquals(new,found.id);assertEquals("bak",found.source)
        assertTrue(unchanged())
    }
    @Test fun presentWithPendingNewFlag() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.new").writeBytes(uuid().toByteArray(Charsets.UTF_8))
        val found=read() as NativeInstallation.InstallationRead.Present
        assertEquals(id,found.id);assertTrue(found.pendingNew)
        assertTrue(unchanged())
    }
    @Test fun presentWithPreparingMarker() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.creation.json").writeBytes(marker("preparing"))
        val found=read() as NativeInstallation.InstallationRead.Present
        assertEquals(id,found.id);assertEquals("preparing",found.markerPhase)
        assertTrue(unchanged())
    }
    @Test fun presentWithOrphanRemnant() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.unacknowledged-abc").writeBytes(uuid().toByteArray(Charsets.UTF_8))
        val found=read() as NativeInstallation.InstallationRead.Present
        assertEquals(id,found.id)
        assertTrue(unchanged())
    }
    @Test fun corruptGarbageBase() {
        File(root,"community_install.id").writeBytes("not-a-uuid".toByteArray(Charsets.UTF_8))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptNonCanonicalUuid() {
        File(root,"community_install.id").writeBytes("123E4567-E89B-42D3-A456-426614174000".toByteArray(Charsets.UTF_8))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptBaseIsDirectory() {
        File(root,"community_install.id").mkdir()
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptSymlinkedBase() {
        val id=uuid();val target=File(root,"community_install.id.real");target.writeBytes(id.toByteArray(Charsets.UTF_8))
        java.nio.file.Files.createSymbolicLink(File(root,"community_install.id").toPath(),target.toPath())
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptLoneNewIsNotAbsent() {
        File(root,"community_install.id.new").writeBytes(uuid().toByteArray(Charsets.UTF_8))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptNewerBackupInvalidNeverFallsBack() {
        val old=uuid()
        File(root,"community_install.id").writeBytes(old.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.bak").writeBytes("garbage".toByteArray(Charsets.UTF_8))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptAmbiguousMarkerNew() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        File(root,"community_install.id.creation.json").writeBytes(marker("publish_started"))
        File(root,"community_install.id.creation.json.new").writeBytes(marker("preparing"))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun corruptPublishedMarkerWithoutValue() {
        File(root,"community_install.id.creation.json").writeBytes(marker("publish_started"))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun absentPreparingMarkerWithoutValue() {
        File(root,"community_install.id.creation.json").writeBytes(marker("preparing"))
        assertEquals(NativeInstallation.InstallationRead.Absent,read())
        assertTrue(unchanged())
    }
    @Test fun corruptOrphanOnlyWithoutValue() {
        File(root,"community_install.id.unacknowledged-abc").writeBytes(uuid().toByteArray(Charsets.UTF_8))
        assertEquals(NativeInstallation.InstallationRead.Corrupt,read())
        assertTrue(unchanged())
    }
    @Test fun unreadableWhenLockPathIsDirectory() {
        File(root,"community_install.lock").mkdir()
        assertEquals(NativeInstallation.InstallationRead.Unreadable,read())
        assertTrue(unchanged())
    }
    @Test fun lockContentionReturnsLockUnavailable() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        val held=com.fentanest.app_file_storage.NativeFileLocks.acquire(root,"community_install.lock")
        try {
            assertEquals(NativeInstallation.InstallationRead.LockUnavailable,read())
        } finally {held.close()}
        val found=read() as NativeInstallation.InstallationRead.Present
        assertEquals(id,found.id)
        assertTrue(unchanged())
    }

    // D270: the Dart read port's channel projection and the F2 adoption-boundary allocation.
    @Test fun channelReplyKeepsEveryOutcome() {
        val id=uuid()
        assertEquals(mapOf("status" to "present","installId" to id),
            NativeInstallation.channelReply(NativeInstallation.InstallationRead.Present(id,"base",false,null)))
        assertEquals(mapOf("status" to "absent"),NativeInstallation.channelReply(NativeInstallation.InstallationRead.Absent))
        assertEquals(mapOf("status" to "unreadable"),NativeInstallation.channelReply(NativeInstallation.InstallationRead.Unreadable))
        assertEquals(mapOf("status" to "corrupt"),NativeInstallation.channelReply(NativeInstallation.InstallationRead.Corrupt))
        assertEquals(mapOf("status" to "lockUnavailable"),NativeInstallation.channelReply(NativeInstallation.InstallationRead.LockUnavailable))
    }
    @Test fun adoptionBoundaryAllocatesOnlyWhenAbsent() {
        installStorageHostIo()
        try {adoptionAllocates()} finally {clearStorageHostIo()}
    }
    private fun adoptionAllocates() {
        assertEquals(NativeInstallation.InstallationRead.Absent,read())
        val first=NativeInstallation.ensureForAdoption(app) as NativeInstallation.InstallationRead.Present
        UUID.fromString(first.id)
        assertEquals(first.id,(NativeInstallation.inspectExisting(app) as NativeInstallation.InstallationRead.Present).id)
        before=snap()
        val again=NativeInstallation.ensureForAdoption(app) as NativeInstallation.InstallationRead.Present
        assertEquals("present ID is reused",first.id,again.id)
        assertTrue("reuse writes nothing",unchanged())
    }
    @Test fun adoptionBoundaryReusesPresentWithoutWriting() {
        val id=uuid();File(root,"community_install.id").writeBytes(id.toByteArray(Charsets.UTF_8))
        before=snap()
        assertEquals(id,(NativeInstallation.ensureForAdoption(app) as NativeInstallation.InstallationRead.Present).id)
        assertTrue(unchanged())
    }
    @Test fun adoptionBoundaryNeverRepairsCorrupt() {
        File(root,"community_install.id").writeBytes("not-a-uuid".toByteArray(Charsets.UTF_8))
        before=snap()
        assertEquals(NativeInstallation.InstallationRead.Corrupt,NativeInstallation.ensureForAdoption(app))
        assertTrue("corrupt is returned as read, never overwritten",unchanged())
    }
}
