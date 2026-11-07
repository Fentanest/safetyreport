package com.fentanest.app_file_storage

import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import androidx.core.content.FileProvider
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowContentResolver
import org.robolectric.shadows.ShadowEnvironment
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[30,33,35])
class LegacyAutomaticOwnershipTest {
    private lateinit var app: Application
    private lateinit var target: File
    private lateinit var source: File
    private lateinit var metadata: OwnershipProvider
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        val cache = FileProvider::class.java.getDeclaredField("sCache").apply { isAccessible=true }
        (cache.get(null) as MutableMap<*,*>).clear()
        val external = File(app.cacheDir,"external").apply { mkdirs() }
        ShadowEnvironment.setExternalStorageDirectory(external.toPath()); ShadowEnvironment.setExternalStoragePublicDirectory(external.toPath())
        val info=ProviderInfo().apply { name=FileProvider::class.java.name;authority="${app.packageName}.exports";packageName=app.packageName;exported=false;grantUriPermissions=true;metaData=Bundle().apply { putInt("android.support.FILE_PROVIDER_PATHS",R.xml.app_file_storage_paths) } }
        shadowOf(app.packageManager).addOrUpdateProvider(info)
        val folder=File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS),"mysafetyreport/sunwi").apply { mkdirs() }
        target=File(folder,"sunwi_category_all_latest.csv").apply { writeText("old version csv") }
        source=File(app.cacheDir,target.name).apply { writeText("new version csv") }
        metadata=OwnershipProvider(app.packageName,target)
        metadata.attachInfo(app,ProviderInfo().apply { authority="media";exported=true })
        ShadowContentResolver.registerProviderInternal("media",metadata)
    }
    @Test fun exactSamePackageCompletedPathCanBeAdoptedOnceAndThenReplaced() {
        repeat(3) { PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true) }
        assertEquals("new version csv",target.readText()); assertEquals(1,metadata.queries)
        assertEquals(listOf(target.name),target.parentFile!!.listFiles()!!.filter { it.isFile }.map { it.name })
    }
    @Test fun metadataAliasAboveDocumentsRootIsCanonicalizedOnBothSides() {
        val alias=File(app.cacheDir,"metadata-docs-alias")
        java.nio.file.Files.createSymbolicLink(alias.toPath(),Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS).toPath())
        metadata.aliasPath=File(alias,"mysafetyreport/sunwi/${target.name}").path
        PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true)
        assertEquals("new version csv",target.readText());assertEquals(1,metadata.queries)
    }
    @Test fun onlyConfirmedForeignOwnerIsNeverAdoptedAndOnlyQueriedOnce() {
        for (failure in listOf("owner")) {
            File(app.noBackupFilesDir,"automatic-public-ownership").deleteRecursively()
            metadata.failure=failure; val before=metadata.queries
            repeat(2) {
                try { PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true); fail(failure) }
                catch (_: PublicFiles.LocationRequired) { }
            }
            assertEquals("old version csv",target.readText()); assertEquals(before+1,metadata.queries)
        }
    }
    @Test fun inconclusiveMetadataIsPreservedButCanBeQueriedAgain() {
        for(failure in listOf("path","relative","name","pending","pending_unknown","unknown","empty","multiple")) {
            File(app.noBackupFilesDir,"automatic-public-ownership").deleteRecursively()
            target.writeText("old version csv");metadata.failure=failure
            val before=metadata.queries
            repeat(2) {
                try { PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true);fail(failure) }
                catch (_: PublicFiles.LocationRequired) {}
            }
            assertEquals(before+2,metadata.queries);assertEquals("old version csv",target.readText())
            assertFalse(File(app.noBackupFilesDir,"automatic-public-ownership").listFiles()!!.any { it.name.endsWith(".legacy-checked") })
            metadata.failure=""
            PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true)
            assertEquals("new version csv",target.readText())
        }
    }
    @Test fun oldPreQueryAttemptMarkerIsNotTreatedAsConfirmedNegative() {
        metadata.failure="owner"
        try { PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true);fail() }
        catch (_: PublicFiles.LocationRequired) {}
        val marker=File(app.noBackupFilesDir,"automatic-public-ownership").listFiles()!!.single { it.name.endsWith(".legacy-checked") }
        assertArrayEquals(byteArrayOf(2),marker.readBytes())
        marker.writeBytes(byteArrayOf(1)) // old C1 marker, possibly transient
        metadata.failure=""
        PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true)
        assertEquals("new version csv",target.readText());assertEquals(2,metadata.queries)
    }
    @Test fun transientQueryFailureCanRetryAndAdoptAfterMetadataRecovers() {
        for(failure in listOf("query_error","null_cursor")) {
            File(app.noBackupFilesDir,"automatic-public-ownership").deleteRecursively()
            target.writeText("old version csv");metadata.failure=failure
            try { PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true);fail(failure) }
            catch (_: PublicFiles.LocationRequired) {}
            assertFalse(File(app.noBackupFilesDir,"automatic-public-ownership").listFiles()!!.any { it.name.endsWith(".legacy-checked") })
            metadata.failure=""
            PublicFiles.publish(app,source,target.name,"Documents/mysafetyreport/sunwi/",true)
            assertEquals("new version csv",target.readText())
        }
    }
    @Test fun outsideDocumentsPathDoesNotEscapeOrLeavePermanentNegativeMarker() {
        val outside=File(app.cacheDir,"outside/${target.name}").apply { parentFile!!.mkdirs();writeText("keep") }
        repeat(2) {
            try { OwnedAutomaticFiles.prepare(app,outside,source);fail() }
            catch (_: PublicFiles.LocationRequired) {}
        }
        assertEquals("keep",outside.readText());assertEquals(0,metadata.queries)
        assertFalse(File(app.noBackupFilesDir,"automatic-public-ownership").listFiles()!!.any { it.name.endsWith(".legacy-checked") })
    }
    class OwnershipProvider(val owner:String,val target:File): ContentProvider() {
        var failure="";var queries=0;var aliasPath:String?=null
        override fun onCreate()=true
        override fun query(uri:Uri,columns:Array<out String>?,selection:String?,args:Array<out String>?,order:String?):Cursor? {
            queries++
            if(failure=="query_error")throw SecurityException("temporary metadata failure")
            if(failure=="null_cursor")return null
            val values=mapOf<String,Any?>("owner_package_name" to if(failure=="owner")"other.app" else if(failure=="unknown")null else owner,
                "relative_path" to if(failure=="relative")"Documents/other/" else "Documents/mysafetyreport/sunwi/",
                "_display_name" to if(failure=="name")"user.csv" else target.name,
                "_data" to if(failure=="path")"/unrelated/${target.name}" else aliasPath ?: target.canonicalPath,
                "is_pending" to if(failure=="pending")1 else if(failure=="pending_unknown")null else 0)
            return MatrixCursor(columns!!).apply {
                if(failure!="empty")addRow(columns.map { values[it] }.toTypedArray())
                if(failure=="multiple")addRow(columns.map { values[it] }.toTypedArray())
            }
        }
        override fun getType(uri:Uri)="text/csv"
        override fun insert(uri:Uri,values:ContentValues?):Uri?=throw UnsupportedOperationException()
        override fun update(uri:Uri,values:ContentValues?,selection:String?,args:Array<out String>?):Int=throw UnsupportedOperationException()
        override fun delete(uri:Uri,selection:String?,args:Array<out String>?):Int=throw UnsupportedOperationException()
    }
}
