package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files
import java.security.KeyStore

/** D251(2): v2.7.5 app-start 3 jobs' definition/registration alone is neutral;
 * execution results, upload work, unknown definitions and read failures stay trace.
 * Contract 4.9.1 text is not frozen yet: the neutral test is @Ignore'd until the
 * contract SHA arrives (fail-first values recorded in status), guards run always. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeSharedWorkNeutralTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-shared-work-").toFile();private val prefix="swn-"+uuid().take(8)
        val app:Context=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("$prefix-$name",mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(root){owner.storageProof().check()}
        }
        fun sharedWork():String {
            val probe=ControlRecoveryProbe(io).inspect()
            return ControlRecoveryInventory(app,io,probe).capture().let {
                JSONObject(it.encoded).getJSONObject("sources").text("native.shared_work")
            }
        }
        override fun close() {(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}
    }
    @Ignore("D251(2): pending frozen contract 4.9.1 text; fail-first value recorded: present, want absent")
    @Test fun v275ThreeJobsDefinitionOnlyIsNeutral()=World().use {w ->
        val prefs=w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
        prefs.edit()
            .putString("definition:community-status-check-v3","fixed-entry-v1|community-status-check-v3|900000|0|false")
            .putInt("schema:community-status-check-v3",1)
            .putString("definition:community-diagnostics-next-v2:0","fixed-entry-v1|community-diagnostics-v1|300000|0|false")
            .putInt("schema:community-diagnostics-next-v2:0",1)
            .putString("definition:community-diagnostics-periodic-v1","fixed-entry-v1|community-diagnostics-v1|900000|0|false")
            .putInt("schema:community-diagnostics-periodic-v1",1)
            .commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun executionResultIsTrace()=World().use {w ->
        CommunityBackgroundWorker.record(w.app,"community-diagnostics-v1",uuid(),"executed")
        assertEquals("present",w.sharedWork())
    }
    @Test fun uploadWorkDefinitionIsTrace()=World().use {w ->
        w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putString("definition:community-upload-v1","fixed-entry-v1|community-upload-v1|0|0|false")
            .putInt("schema:community-upload-v1",1).commit()
        assertEquals("present",w.sharedWork())
    }
    @Test fun unknownDefinitionStaysTrace()=World().use {w ->
        w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putString("definition:mystery","???").commit()
        assertNotEquals("absent",w.sharedWork())
    }
    @Test fun retiredDiagnosticsChainStillCounts()=World().use {w ->
        w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE).edit()
            .putBoolean("diagnostics_retry_chain_retired_v2",true).commit()
        assertEquals("present",w.sharedWork())
    }
}
