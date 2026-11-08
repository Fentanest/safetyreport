package com.fentanest.community_attestation
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File

/** No new production API: also runs on the last reviewed C3 source. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28,29,33,35],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeStartupManifestRegressionTest {
    @Before fun setup(){installStorageHostIo();ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName)}
    @After fun cleanup() {
        for(name in listOf("instance","owner","failed")) {
            val field=CampaignControl::class.java.getDeclaredField(name).apply{isAccessible=true};val value=field.get(null)
            if(name=="instance")(value as? CampaignLedger)?.db?.close()
            if(name=="owner"&&value!=null) {
                try {val d=value.javaClass.getDeclaredField("descriptor").apply{isAccessible=true}.get(value) as AutoCloseable;d.close()}
                catch(legacy:NoSuchFieldException){(value.javaClass.getDeclaredField("handle").apply{isAccessible=true}.get(value) as java.io.RandomAccessFile).close()}
            }
            field.set(null,null)
        }
        clearStorageHostIo()
    }
    @Test fun blockedManifestCannotBecomeAnEmptyNewDatabase() {
        val app=RuntimeEnvironment.getApplication();val db=File(app.noBackupFilesDir,"campaign_control_v1.db")
        val manifest=File(db.path+".quarantine-11111111-1111-4111-8111-111111111111.manifest.json.new").apply{writeText("half")}
        assertThrows(ControlError::class.java){CampaignControl.get(app)}
        assertFalse(db.exists());assertEquals("half",manifest.readText())
    }
}
