package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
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

/** D251: v2.7.5 app-start registration (3 jobs, neutral outcomes) is neutral;
 * executed work, upload work, unknown definitions/keys and read failures trace.
 * Contract optlink-4.9.1 intake-source-coverage nativeWork (frozen 8f153f59). */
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
            override fun getApplicationInfo() = android.content.pm.ApplicationInfo(base.applicationInfo).apply {
                dataDir = root.path
            }
            override fun getSharedPreferences(name: String, mode: Int) =
                if (name == "community_native_work") nativeWorkPrefsAt(base, root)
                else base.getSharedPreferences("$prefix-$name", mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(app,root){owner.storageProof().check()}
        }
        fun sharedWork():String {
            val probe=ControlRecoveryProbe(io).inspect()
            return ControlRecoveryInventory(app,io,probe).capture().let {
                JSONObject(it.encoded).getJSONObject("sources").text("native.shared_work")
            }
        }
        override fun close() {(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}
    }
    private fun prefs(w:World)=w.app.getSharedPreferences("community_native_work",Context.MODE_PRIVATE)
    private fun neutralPrefs(e:android.content.SharedPreferences.Editor)=e
        .putString("definition:community-status-check-v3","fixed-entry-v1|community-status-check-v3|900000|0|false")
        .putInt("schema:community-status-check-v3",1)
        .putString("definition:community-diagnostics-periodic-v1","fixed-entry-v1|community-diagnostics-v1|900000|0|false")
        .putInt("schema:community-diagnostics-periodic-v1",1)
        .putInt("schema:community-diagnostics-v1",1)
        .putBoolean("diagnostics_retry_chain_retired_v2",false)
        .putLong("diagnostics_last_engine",0)
    private fun last(task:String,outcome:String,run:String=uuid())=obj("task" to task,"run_id" to run,"outcome" to outcome,"at_ms" to 1L).toString()

    @Test fun v275AppStartRegistrationOnlyIsNeutral()=World().use {w ->
        neutralPrefs(prefs(w).edit()).commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun neutralLastOutcomesStayNeutral()=World().use {w ->
        val e=neutralPrefs(prefs(w).edit())
        e.putString("last:community-status-check-v3",last("community-status-check-v3","started"))
        e.putString("last:community-diagnostics-v1",last("community-diagnostics-v1","not_eligible"))
        e.commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun retiredChainTrueIsNeutral()=World().use {w ->
        neutralPrefs(prefs(w).edit()).putBoolean("diagnostics_retry_chain_retired_v2",true).commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun positiveLastEngineIsNeutral()=World().use {w ->
        neutralPrefs(prefs(w).edit()).putLong("diagnostics_last_engine",5).commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun registrationFailureRowIsNeutral()=World().use {w ->
        val e=neutralPrefs(prefs(w).edit())
        e.putString("last:community-diagnostics-v1",obj("task" to "community-diagnostics-v1","run_id" to "registration","outcome" to "schedule_registration_failed","at_ms" to 1L).toString())
        e.commit()
        assertEquals("absent",w.sharedWork())
    }
    @Test fun executedOutcomeIsTrace()=World().use {w ->
        val e=neutralPrefs(prefs(w).edit())
        e.putString("last:community-status-check-v3",last("community-status-check-v3","executed")).commit()
        assertEquals("present",w.sharedWork())
    }
    @Test fun unknownDefinitionIsTrace()=World().use {w ->
        neutralPrefs(prefs(w).edit()).putString("definition:community-upload-v1","fixed-entry-v1|community-upload-v1|0|0|false").commit()
        assertEquals("present",w.sharedWork())
    }
    @Test fun unknownKeyIsTrace()=World().use {w ->
        neutralPrefs(prefs(w).edit()).putString("mystery","???").commit()
        assertEquals("present",w.sharedWork())
    }
    @Test fun uploadTaskIsTrace()=World().use {w ->
        CommunityBackgroundWorker.record(w.app,"community-upload-v1",uuid(),"executed")
        assertEquals("present",w.sharedWork())
    }
    @Test fun neutralWorkDbUniqueNamesStayNeutral()=World().use {w ->
        seedWorkDb(w,"community-status-check-v3","community-task:community-status-check-v3")
        assertEquals("absent",w.sharedWork())
    }
    @Test fun nextV2OneOffWorkDbStaysNeutral()=World().use {w ->
        seedWorkDb(w,"community-diagnostics-next-v2:1700000000000","community-task:community-diagnostics-v1")
        assertEquals("absent",w.sharedWork())
    }
    @Test fun unknownWorkDbUniqueNameIsTrace()=World().use {w ->
        seedWorkDb(w,"community-upload-v1","community-task:community-upload-v1")
        assertEquals("present",w.sharedWork())
    }
    @Test fun foreignWorkerClassIsTrace()=World().use {w ->
        seedWorkDb(w,"community-status-check-v3","community-task:community-status-check-v3","com.example.OtherWorker")
        assertEquals("present",w.sharedWork())
    }
    @Test fun orphanSpecWithoutWorkNameIsTrace()=World().use {w ->
        seedWorkDb(w,"community-status-check-v3","community-task:community-status-check-v3")
        SQLiteDatabase.openOrCreateDatabase(File(w.root,"androidx.work.workdb"),null).use {db ->
            db.execSQL("INSERT INTO WorkSpec(id,worker_class_name) VALUES('${uuid()}','com.fentanest.community_attestation.CommunityBackgroundWorker')")
        }
        assertEquals("present",w.sharedWork())
    }
    @Test fun unknownNameSharingNeutralSpecIdIsTrace()=World().use {w ->
        val id=seedWorkDb(w,"community-status-check-v3","community-task:community-status-check-v3")
        SQLiteDatabase.openOrCreateDatabase(File(w.root,"androidx.work.workdb"),null).use {db ->
            db.execSQL("INSERT INTO WorkName(name,work_spec_id) VALUES('community-upload-v1','$id')")
        }
        assertEquals("present",w.sharedWork())
    }
    @Test fun unknownTagOnNeutralSpecIsTrace()=World().use {w ->
        val id=seedWorkDb(w,"community-status-check-v3","community-task:community-status-check-v3")
        SQLiteDatabase.openOrCreateDatabase(File(w.root,"androidx.work.workdb"),null).use {db ->
            db.execSQL("INSERT INTO WorkTag(tag,work_spec_id) VALUES('community-task:community-upload-v1','$id')")
        }
        assertEquals("present",w.sharedWork())
    }
    private fun seedWorkDb(w:World,unique:String,tag:String,worker:String="com.fentanest.community_attestation.CommunityBackgroundWorker"):String {
        val id=uuid();val file=File(w.root,"androidx.work.workdb")
        SQLiteDatabase.openOrCreateDatabase(file,null).use {db ->
            db.execSQL("PRAGMA user_version=24")
            for(t in listOf("Dependency","WorkProgress","Preference"))db.execSQL("CREATE TABLE $t(x TEXT)")
            db.execSQL("CREATE TABLE WorkSpec(id TEXT PRIMARY KEY,worker_class_name TEXT)")
            db.execSQL("CREATE TABLE WorkTag(tag TEXT,work_spec_id TEXT)")
            db.execSQL("CREATE TABLE WorkName(name TEXT PRIMARY KEY,work_spec_id TEXT)")
            db.execSQL("CREATE TABLE SystemIdInfo(x TEXT)")
            db.execSQL("CREATE TABLE room_master_table(id INTEGER PRIMARY KEY,identity_hash TEXT)")
            db.execSQL("INSERT INTO room_master_table(id,identity_hash) VALUES(42,'08b926448d86528e697981ddd30459f7')")
            db.execSQL("INSERT INTO WorkSpec(id,worker_class_name) VALUES('$id','$worker')")
            db.execSQL("INSERT INTO WorkName(name,work_spec_id) VALUES('$unique','$id')")
            db.execSQL("INSERT INTO WorkTag(tag,work_spec_id) VALUES('$tag','$id')")
        }
        return id
    }
}
